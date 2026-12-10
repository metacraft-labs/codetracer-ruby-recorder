# SPDX-License-Identifier: MIT

require 'monitor'

module CodeTracer
  # Records what the traced program writes to standard output as output
  # Events.
  #
  # Standard output is the stream on file descriptor 1, whichever Ruby
  # reference reaches it (`STDOUT`, `$stdout`, `IO.new(1)` or any alias): a
  # recorded Write Event is a write to an IO object whose descriptor is 1 when
  # the write is made. The `$stdout` global is not the test. After
  # `$stdout = File.open(...)` (or a socket, or a `StringIO`) Kernel and
  # `$stdout` writes go elsewhere and record nothing, while a `STDOUT` write
  # made meanwhile still reaches descriptor 1 and records an Event.
  # `IO#reopen` keeps an object's descriptor (it is `dup2`), so `STDOUT`
  # reopened onto a file stays standard output, as under a shell redirection.
  # See https://docs.ruby-lang.org/en/3.4/IO.html#method-i-fileno and
  # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-reopen.
  #
  # Two kinds of patch cooperate:
  #
  # * `Kernel#puts`, `Kernel#print` and `Kernel#p` are wrapped so that one
  #   call records one Event at the call site, whatever number of `write`
  #   calls Ruby would make for it.
  # * `IO#write`, `IO#syswrite` and `IO#write_nonblock` are prepended
  #   (`StdoutWrites`) so that other writes to descriptor 1 (`$stdout.puts`,
  #   `STDOUT << x`, `printf`, `syswrite`, ...) record one Event per call
  #   holding exactly the bytes that call wrote.
  #
  # The invariants both kinds keep:
  #
  # 1. Each argument is converted exactly once, by the same rule Ruby uses
  #    (`to_s` via `rb_obj_as_string`, `to_ary` for `puts`, `inspect` for
  #    `p`), and the converted strings are what gets written. A conversion
  #    with side effects (a `to_s` that itself prints) therefore runs once,
  #    as it does without the recorder.
  # 2. A write and its Event happen while holding `STDOUT_LOCK`, one
  #    `Monitor` for descriptor 1 shared by every IO object on it (`STDOUT`
  #    and a separate `IO.new(1)` are distinct objects writing to the same
  #    stream), so threads writing concurrently produce Events in the order
  #    their bytes reached the stream, whichever objects they write through.
  #    No user code runs under the lock: arguments are converted before it
  #    is taken, only IO's own (C) write runs inside it, and a `$stdout`
  #    whose `write` or `puts` is the program's own Ruby code is called
  #    outside it, with the original arguments. Starting and stopping a
  #    recorder take the same lock, so no Event reaches a recorder after
  #    its `uninstall` returns.
  # 3. The Events concatenate to exactly the bytes written, in order. A
  #    Kernel call keeps its converted-but-unwritten arguments in a pending
  #    frame; if converting a later argument writes output of its own (in
  #    this thread, another thread or a fiber), the pending part is written
  #    (and recorded) first, which is the order Ruby itself writes in:
  #    `puts`, `print` and `p` write each argument right after converting it.
  #
  # Ruby's own implementations, which the conversions below reproduce:
  # https://github.com/ruby/ruby/blob/v3_4_0/io.c (`rb_io_puts`,
  # `io_puts_ary`, `rb_io_print`, `rb_f_p`, `rb_io_syswrite`,
  # `io_write_nonblock`) and https://github.com/ruby/ruby/blob/v3_4_0/object.c
  # (`rb_obj_as_string`, `rb_inspect`).
  module KernelPatches
    # Both gems ship this file and a process may load both copies (the test
    # suite does), so the second load must neither warn about the constants
    # nor reset the state the first one holds.
    @@tracers = [] unless class_variable_defined?(:@@tracers)
    STDOUT_CAPTURE_GUARD = :codetracer_stdout_capture_suppressed unless const_defined?(:STDOUT_CAPTURE_GUARD, false)
    STDOUT_FILENO = 1 unless const_defined?(:STDOUT_FILENO, false)
    # What `puts` prints for an array that contains itself.
    RECURSIVE_ARRAY = '[...]'.freeze unless const_defined?(:RECURSIVE_ARRAY, false)
    # Fiber-local set of arrays `puts` is currently expanding, like the
    # recursion guard of Ruby's `io_puts_ary` (also per execution context).
    PUTS_RECURSION = :codetracer_puts_recursion unless const_defined?(:PUTS_RECURSION, false)

    # Bound once at load time, so a user class that overrides `fileno`,
    # `method`, `write` or `flush` on its IO subclass, or on the object it
    # assigns to `$stdout`, neither decides an answer nor runs inside the
    # recorder. `IO_WRITE` may be the `StdoutWrites` hook when a second copy
    # of this file loads after the first prepended it; it is only ever called
    # with capture suppressed, where the hook passes straight to IO's own.
    IO_FILENO = IO.instance_method(:fileno) unless const_defined?(:IO_FILENO, false)
    IO_WRITE = IO.instance_method(:write) unless const_defined?(:IO_WRITE, false)
    IO_FLUSH = IO.instance_method(:flush) unless const_defined?(:IO_FLUSH, false)
    OBJECT_METHOD = Kernel.instance_method(:method) unless const_defined?(:OBJECT_METHOD, false)

    # The lock held from each recorded write to descriptor 1 through its
    # Event (invariant 2). One for the descriptor, not one per IO object: with
    # a lock per object, a thread writing through `STDOUT` and another writing
    # and recording through `IO.new(1)` could record their Events in the
    # opposite order to their bytes. Reentrant (a `Monitor`,
    # https://docs.ruby-lang.org/en/3.4/Monitor.html), because a recorder's
    # own callback may write or stop recording on the thread that holds it.
    # It is taken only while a recorder is registered.
    STDOUT_LOCK = Monitor.new unless const_defined?(:STDOUT_LOCK, false)

    # One entry per thread waiting in `install`, `uninstall` or `reset` for
    # STDOUT_LOCK. Ruby's locks are not fair: a thread writing in a loop
    # releases the lock and takes it again before a waiting thread wakes, so
    # a stop made while another thread writes could otherwise wait
    # indefinitely. A writer that releases the lock while a change waits
    # yields once to let it in. Only single-call Array operations (`<<`,
    # `pop`, `empty?`) touch it, which Ruby's global VM lock keeps whole.
    @@pending_registration_changes = [] unless class_variable_defined?(:@@pending_registration_changes)

    # The Kernel output calls of every thread and fiber whose arguments are
    # being converted, oldest first. Shared by all of them: a `to_s` that
    # writes from another thread, or from an Enumerator's fiber, must still
    # see (and write first) what the calling thread converted before it.
    # Only single-call Array operations (`<<`, `delete`, `dup`, `shift`)
    # touch it, which Ruby's global VM lock keeps whole.
    @@pending_outputs = [] unless class_variable_defined?(:@@pending_outputs)

    # A Kernel output call (`puts`, `print` or `p`) whose arguments are being
    # converted. `items` holds converted arguments not yet written; `emitted`
    # says whether part of the call has already been written (because an
    # earlier write flushed it). A plain class, so that frames compare by
    # identity when removed from `@@pending_outputs`.
    class PendingOutput
      attr_reader :kind, :io, :location, :items
      attr_accessor :emitted

      def initialize(kind, io, location)
        @kind = kind
        @io = io
        @location = location
        @items = []
        @emitted = false
      end
    end

    # Prepended to IO. Only writes to descriptor 1 are recorded; every other
    # IO is passed straight through, after writing out the converted
    # arguments of Kernel calls that a conversion interrupted.
    #
    # `IO#write` is what `puts`, `print`, `printf`, `putc`, `<<` and
    # `Kernel#display` reach through Ruby's own dispatch. `IO#syswrite` and
    # `IO#write_nonblock` hand their buffer to the descriptor without calling
    # `write` (https://docs.ruby-lang.org/en/3.4/IO.html#method-i-syswrite,
    # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-write_nonblock), so
    # they are intercepted in their own right. The capture check comes first
    # so an unrecorded process pays nothing more than before for a write.
    module StdoutWrites
      def write(*values)
        return super unless KernelPatches.capture_stdout?

        KernelPatches.flush_pending_outputs
        return super unless KernelPatches.stdout_receiver?(self)

        # Converted once, here, before the monitor is taken (a `to_s` may
        # write too); Ruby converts all arguments before writing any.
        strings = values.map { |value| KernelPatches.stdout_string(value) }
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_output do
          result = super(*strings)
          KernelPatches.record_stdout(location, KernelPatches.concat_output(strings))
          result
        end
      end

      # Any other arity is left to the original method, which raises the
      # original ArgumentError.
      def syswrite(*values)
        return super unless values.length == 1 && KernelPatches.capture_stdout?

        KernelPatches.flush_pending_outputs
        return super unless KernelPatches.stdout_receiver?(self)

        string = KernelPatches.stdout_string(values.first)
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_output do
          written = super(string)
          KernelPatches.record_stdout_written(location, string, written)
          written
        end
      end

      def write_nonblock(*values, **options)
        return super unless values.length == 1 && KernelPatches.capture_stdout?

        KernelPatches.flush_pending_outputs
        return super unless KernelPatches.stdout_receiver?(self)

        string = KernelPatches.stdout_string(values.first)
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_output do
          written = super(string, **options)
          KernelPatches.record_stdout_written(location, string, written)
          written
        end
      end
    end

    # True when +receiver+ is an IO object on descriptor 1 right now.
    # `Module#===` asks the receiver's class chain without dispatching on
    # the receiver, so any object (a `StringIO`, a user wrapper, even a
    # `BasicObject`) can be asked. A closed IO has no descriptor
    # (`fileno` raises `IOError`) and is not standard output; the write that
    # follows raises Ruby's own error for it.
    def self.stdout_receiver?(receiver)
      return false unless IO === receiver

      IO_FILENO.bind_call(receiver) == STDOUT_FILENO
    rescue IOError
      false
    end

    # Whether the Kernel method +kind+ can write to +io+ itself: +io+ is on
    # descriptor 1 and the methods Ruby would call on it (`write`, and
    # `puts` for `Kernel#puts`) are IO's own. A `$stdout` with a `write` or
    # `puts` of the program's own is left to call it, outside the recorder's
    # lock: that is user code, which may wait for another thread's output.
    def self.direct_stdout?(io, kind)
      return false unless stdout_receiver?(io)

      own_io_method?(io, :write) && (kind != :puts || own_io_method?(io, :puts))
    end

    def self.own_io_method?(io, name)
      owner = OBJECT_METHOD.bind_call(io, name).owner
      owner.equal?(IO) || owner.equal?(StdoutWrites)
    rescue NameError
      false
    end

    # Whether a write may record an Event: a recorder is registered and the
    # write is not the delegated re-entry of a write already being recorded
    # (or a recorder's own output). Callers also require the receiver to be
    # on descriptor 1 (`stdout_receiver?`).
    def self.capture_stdout?
      !@@tracers.empty? && !Thread.current.thread_variable_get(STDOUT_CAPTURE_GUARD)
    end

    def self.without_stdout_capture
      previous = Thread.current.thread_variable_get(STDOUT_CAPTURE_GUARD)
      Thread.current.thread_variable_set(STDOUT_CAPTURE_GUARD, true)
      yield
    ensure
      Thread.current.thread_variable_set(STDOUT_CAPTURE_GUARD, previous)
    end

    def self.record_stdout(location, content)
      # Snapshot registration before callbacks; no mutable iteration. Taken
      # under STDOUT_LOCK, which `install`/`uninstall` also take, so a
      # recorder stopped before this write's lock was taken receives nothing.
      # The guard is per-thread and exception-safe.
      tracers = @@tracers.dup
      without_stdout_capture do
        tracers.each { |tracer| tracer.record_event(location.path, location.lineno, content) }
      end
    end

    # Record the bytes a `syswrite` / `write_nonblock` of +string+ reports
    # written: the first +written+ bytes, so a partial nonblocking write
    # records only its prefix. A call that wrote nothing (it returned 0, or
    # `:wait_writable` under `exception: false`) records no Event; one that
    # raised never reaches this point.
    def self.record_stdout_written(location, string, written)
      return unless Integer === written && written.positive?

      record_stdout(location, string.byteslice(0, written))
    end

    # Runs the block holding STDOUT_LOCK, so that a write and its Event are
    # not interleaved with another thread's, and a registration change waits
    # for both.
    #
    # `Monitor#synchronize` takes the lock and protects its release in one C
    # call, with no point between them where an asynchronous exception
    # (`Thread#raise`, `Timeout`) could arrive and leave the lock held.
    #
    # A signal handler cannot take a lock (`Mutex#lock` raises ThreadError
    # "can't be called from trap context"); there the block runs without
    # the lock, as Ruby's own buffered writes do. A ThreadError raised by
    # the block itself is not mistaken for that.
    def self.synchronize_output
      entered = false
      result = nil
      STDOUT_LOCK.synchronize do
        entered = true
        result = yield
      end
      # Let a waiting `install`/`uninstall` take the lock before this thread
      # takes it again (see @@pending_registration_changes).
      Thread.pass unless @@pending_registration_changes.empty? || STDOUT_LOCK.mon_owned?
      result
    rescue ThreadError
      raise if entered

      yield
    end

    # Runs a change to the registered recorders holding STDOUT_LOCK, after
    # any write whose Event is in progress on another thread.
    def self.change_registration(&block)
      @@pending_registration_changes << true
      synchronize_output(&block)
    ensure
      @@pending_registration_changes.pop
    end

    # The String an IO write converts +value+ to (`rb_obj_as_string`): a
    # String as is, anything else through `to_s` (`format('%s')` calls exactly
    # that, falling back to the default `#<Class:0x...>` form when `to_s`
    # does not return a String). Computed once, so the bytes written and the
    # bytes recorded are the same.
    def self.stdout_string(value)
      String === value ? value : format('%s', value)
    end

    # Concatenates written chunks for an Event. Chunks in incompatible
    # encodings are written to the stream all the same, so the Event falls
    # back to their bytes rather than failing the write. An explicit
    # separator: `Array#join` would otherwise insert `$,`.
    def self.concat_output(chunks)
      chunks.join('')
    rescue Encoding::CompatibilityError
      chunks.map(&:b).join('')
    end

    # Converts one argument of the Kernel method `frame.kind` the way Ruby
    # does and appends the result to the frame's items. Each item is added
    # only after its conversion returned, so that whatever the conversion
    # wrote (and flushed) comes before it.
    def self.add_kernel_argument(frame, value, index)
      case frame.kind
      when :puts
        add_puts_argument(frame, value)
      when :print
        # `rb_io_print` writes `$,` before it converts the next argument.
        separator = $,
        frame.items << separator if index.positive? && separator
        item = stdout_string(value)
        frame.items << item
      when :p
        # `%p` is `rb_inspect`: `inspect`, plus the escaping Ruby applies
        # when the result's encoding does not match the default one.
        item = format('%p', value)
        frame.items << item
      else
        raise ArgumentError, "unknown Kernel output method #{frame.kind.inspect}"
      end
    end

    # What `puts` makes of one argument (`rb_io_puts`): a String is a line;
    # an array, or anything `to_ary` converts, contributes its elements one
    # by one as `io_puts_ary` does (an empty one nothing, one that contains
    # itself the line "[...]"); anything else is converted with
    # `rb_obj_as_string`.
    def self.add_puts_argument(frame, value)
      return frame.items << value if String === value

      array = Array.try_convert(value)
      unless array
        item = stdout_string(value)
        return frame.items << item
      end

      expanding = (Thread.current[PUTS_RECURSION] ||= {}.compare_by_identity)
      return frame.items << RECURSIVE_ARRAY if expanding.key?(array)

      expanding[array] = true
      begin
        # Reads the length on every step, as `io_puts_ary` does, so an
        # array a conversion changes is written as it then is.
        array.each { |element| add_puts_argument(frame, element) }
      ensure
        expanding.delete(array)
      end
    end

    # The chunks `puts` writes for +items+: each line followed by a newline
    # unless it already ends with one.
    def self.puts_chunks(items)
      items.flat_map { |item| ends_with_newline?(item) ? [item] : [item, "\n"] }
    end

    # `rb_str_end_with_asciichar(line, '\n')`, also for encodings that are
    # not ASCII-compatible (UTF-16 and the like).
    def self.ends_with_newline?(line)
      return false if line.empty?
      return line.getbyte(-1) == 10 if line.encoding.ascii_compatible?

      line.end_with?("\n".encode(line.encoding))
    rescue EncodingError
      false
    end

    # Entry point of the Kernel wrappers. When `$stdout` is an IO on
    # descriptor 1 with IO's own write, converts +args+ for the Kernel method
    # +kind+ (:puts, :print or :p) one at a time, writes the converted bytes
    # and records the Event at +location+. Otherwise calls +original+ (the
    # original Kernel method) with the original arguments, outside any lock:
    # what it writes to descriptor 1 is recorded by `StdoutWrites`.
    def self.kernel_output(kind, location, args, &original)
      io = $stdout
      return original.call(args) unless capture_stdout? && direct_stdout?(io, kind)

      if kind == :print && args.length > 1 && $,
        # What `rb_io_print` warns, at the caller's line (frames: this
        # method, the Kernel wrapper, the caller).
        warn('$, is set to non-nil value', uplevel: 2, category: :deprecated)
      end

      frame = PendingOutput.new(kind, io, location)
      # `puts` with no arguments writes an empty line, as `puts ''` does.
      frame.items << '' if kind == :puts && args.empty?
      @@pending_outputs << frame
      converted = false
      begin
        args.each_with_index { |arg, index| add_kernel_argument(frame, arg, index) }
        converted = true
      ensure
        # Like Ruby, a conversion that raises leaves the arguments before it
        # written, and nothing of the call's ending (`print`'s `$\`).
        flush_pending_outputs(before: frame)
        @@pending_outputs.delete(frame)
        emit_pending(frame, last: converted) if converted || !frame.items.empty?
      end
    end

    # Writes out the converted arguments of the pending Kernel calls, oldest
    # first, before another write goes out: all of them, or with +before+
    # those that started before that frame.
    def self.flush_pending_outputs(before: nil)
      return if @@pending_outputs.empty?

      @@pending_outputs.dup.each do |frame|
        break if before.equal?(frame)

        emit_pending(frame, last: false)
      end
    end

    # Writes the items pending in +frame+ and records them as one Event.
    # The items are taken inside the lock, so that two threads emitting
    # parts of one frame write them in the order they were converted.
    # +last+ says whether this ends the call (only then does `print` append
    # `$\`).
    def self.emit_pending(frame, last:)
      synchronize_output do
        items = frame.items.shift(frame.items.length)
        chunks = kernel_output_chunks(frame, items, !frame.emitted, last)
        next if chunks.nil?

        without_stdout_capture do
          IO_WRITE.bind_call(frame.io, *chunks) unless chunks.empty?
          # `rb_p_result` flushes a File `$stdout` after `p`.
          IO_FLUSH.bind_call(frame.io) if frame.kind == :p
        end
        frame.emitted = true
        record_stdout(frame.location, concat_output(chunks))
      end
    end

    # The chunks that one Kernel call writes for converted +items+, or nil
    # when this part of the call writes and records nothing. A whole `print`
    # (+first+ and +last+) records its Event even when it writes no byte,
    # so that every Kernel output call has one.
    def self.kernel_output_chunks(frame, items, first, last)
      case frame.kind
      when :puts
        items.empty? ? nil : puts_chunks(items)
      when :p
        items.empty? ? nil : items.flat_map { |text| [text, "\n"] }
      when :print
        terminator = $\
        chunks = items.dup
        chunks << terminator if last && terminator
        chunks.empty? && !(first && last) ? nil : chunks
      end
    end

    # The registration changes under STDOUT_LOCK; the Kernel methods are
    # redefined after it is released, since that can run the program's own
    # hooks (`method_added` and the like).
    def self.install(tracer)
      first = change_registration do
        next nil if @@tracers.include?(tracer)

        @@tracers << tracer
        @@tracers.length == 1
      end
      return if first.nil?

      IO.prepend(StdoutWrites) unless IO.ancestors.include?(StdoutWrites)

      if first
        Kernel.module_eval do
          alias_method :codetracer_original_p, :p unless method_defined?(:codetracer_original_p)
          alias_method :codetracer_original_puts, :puts unless method_defined?(:codetracer_original_puts)
          alias_method :codetracer_original_print, :print unless method_defined?(:codetracer_original_print)

          define_method(:p) do |*args|
            KernelPatches.kernel_output(:p, caller_locations(1, 1).first, args) do |values|
              codetracer_original_p(*values)
            end
            # `rb_p_result`: the argument, the arguments, or nil.
            args.length <= 1 ? args.first : args
          end

          define_method(:puts) do |*args|
            KernelPatches.kernel_output(:puts, caller_locations(1, 1).first, args) do |values|
              codetracer_original_puts(*values)
            end
            nil
          end

          define_method(:print) do |*args|
            KernelPatches.kernel_output(:print, caller_locations(1, 1).first, args) do |values|
              codetracer_original_print(*values)
            end
            nil
          end
        end
      end
    end

    # Takes STDOUT_LOCK before it removes +tracer+, so a write whose Event
    # is in progress on another thread completes first, and no Event reaches
    # +tracer+ after this returns.
    def self.uninstall(tracer)
      last = change_registration do
        @@tracers.delete(tracer)
        @@tracers.empty?
      end
      restore_kernel_methods if last
    end

    # Uninstall all active tracers and restore the original Kernel methods.
    def self.reset
      change_registration { @@tracers.clear }
      restore_kernel_methods
    end

    def self.restore_kernel_methods
      return unless Kernel.private_method_defined?(:codetracer_original_p)

      Kernel.module_eval do
        alias_method :p, :codetracer_original_p
        alias_method :puts, :codetracer_original_puts
        alias_method :print, :codetracer_original_print
      end
    end
  end
end
