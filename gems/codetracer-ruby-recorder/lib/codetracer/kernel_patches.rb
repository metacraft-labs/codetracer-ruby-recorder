# SPDX-License-Identifier: MIT

require 'monitor'

module CodeTracer
  module KernelPatches
    @@tracers = []
    STDOUT_CAPTURE_GUARD = :codetracer_stdout_capture_suppressed

    # Standard output is the stream on file descriptor 1, whichever Ruby
    # reference reaches it (`STDOUT`, `$stdout`, `IO.new(1)` or any alias):
    # a recorded Write Event is a write to an IO object whose descriptor is 1
    # when the write is made. The `$stdout` global is not the test. After
    # `$stdout = File.open(...)` (or a socket, or a `StringIO`) Kernel and
    # `$stdout` writes go elsewhere and record nothing, while a `STDOUT`
    # write made meanwhile still reaches descriptor 1 and records an Event.
    # `IO#reopen` keeps an object's descriptor (it is `dup2`), so `STDOUT`
    # reopened onto a file stays standard output, as under a shell
    # redirection. See https://docs.ruby-lang.org/en/3.4/IO.html#method-i-fileno
    # and https://docs.ruby-lang.org/en/3.4/IO.html#method-i-reopen.
    # Both gems ship this file and a process can load both copies; the
    # guards keep the second load from redefining (and warning about) them.
    STDOUT_FILENO = 1 unless const_defined?(:STDOUT_FILENO, false)

    # Bound once at load time, so a user class that overrides `fileno` (or
    # `is_a?`) on its IO subclass, or on the object it assigns to `$stdout`,
    # neither decides the answer nor runs inside the recorder's check.
    IO_FILENO = IO.instance_method(:fileno) unless const_defined?(:IO_FILENO, false)

    # One reentrant lock for standard output (descriptor 1), shared by every
    # path that writes to it and records the write as an Event, whichever IO
    # object reaches the descriptor.
    #
    # Under the GVL a thread can be switched out between a write and the Event
    # that records it; without a lock another thread's write and Event can
    # land in between, so the recorded Event order would differ from the
    # order of the bytes on stdout. Holding this lock from each write through
    # its Event keeps the two orders equal across threads. It is reentrant
    # (a `Monitor`, https://docs.ruby-lang.org/en/3.4/Monitor.html) because
    # a recorder's own callbacks may write, or stop a recorder, on the thread
    # that already holds it.
    #
    # The lock is taken only while a recorder is registered. Arguments are
    # converted (which may run user code) before it is taken. Registration
    # changes take it too, so stopping a recorder waits for a write whose
    # Event is in progress, and no Event reaches that recorder afterwards.
    STDOUT_LOCK = Monitor.new unless const_defined?(:STDOUT_LOCK, false)

    # One entry per thread waiting in `install`/`uninstall` for STDOUT_LOCK.
    # Ruby's locks are not fair: a thread writing in a loop releases the lock
    # and takes it again before a waiting thread wakes, so without this a stop
    # made while another thread writes could wait indefinitely. A writer that
    # releases the lock while a change is pending yields once to let it in.
    # (`Array#<<` and `#pop` are single C calls, atomic under the GVL.)
    @@pending_registration_changes = [] unless class_variable_defined?(:@@pending_registration_changes)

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

    # The physical writes to the stdout receiver. Each delegates to the real
    # IO method with arguments converted exactly once, then records one Event.
    #
    # `IO#write` is what `puts`, `print`, `printf`, `putc`, `<<` and
    # `Kernel#display` reach through Ruby's own dispatch, so newline/array
    # formatting remains Ruby's own. `IO#syswrite` and `IO#write_nonblock` hand
    # their buffer to the descriptor without calling `write`
    # (https://docs.ruby-lang.org/en/3.4/IO.html#method-i-syswrite,
    # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-write_nonblock), so
    # they are intercepted in their own right. The capture check comes first
    # so an unrecorded process pays nothing more than before for a write.
    module StdoutWrites
      def write(*values)
        return super unless KernelPatches.capture_stdout? && KernelPatches.stdout_receiver?(self)

        strings = values.map { |value| KernelPatches.stdout_string(value) }
        # Taken outside the lock's block, so the frame is the caller's.
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_stdout do |tracers|
          result = super(*strings)
          KernelPatches.record_stdout(tracers, location, strings.join)
          result
        end
      end

      # Any other arity is left to the original method, which raises the
      # original ArgumentError.
      def syswrite(*values)
        return super unless values.length == 1 && KernelPatches.capture_stdout_on?(self)

        string = KernelPatches.stdout_string(values.first)
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_stdout do |tracers|
          written = super(string)
          KernelPatches.record_stdout_written(tracers, location, string, written)
          written
        end
      end

      def write_nonblock(*values, **options)
        return super unless values.length == 1 && KernelPatches.capture_stdout_on?(self)

        string = KernelPatches.stdout_string(values.first)
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_stdout do |tracers|
          written = super(string, **options)
          KernelPatches.record_stdout_written(tracers, location, string, written)
          written
        end
      end
    end

    def self.capture_stdout?
      !@@tracers.empty? && !Thread.current.thread_variable_get(STDOUT_CAPTURE_GUARD)
    end

    # Whether a physical write on +receiver+ records an Event: recording is
    # on, the write is not the delegated re-entry of a write already being
    # recorded, and +receiver+ is on descriptor 1 (`stdout_receiver?`), the
    # same test `write` makes.
    def self.capture_stdout_on?(receiver)
      capture_stdout? && stdout_receiver?(receiver)
    end

    # The String an IO write method converts +value+ to (`rb_obj_as_string`:
    # `to_s`, or the default `Object#to_s` when that returns a non-String),
    # computed once so the bytes written and the bytes recorded are the same.
    def self.stdout_string(value)
      value.is_a?(String) ? value : format('%s', value)
    end

    # Record, in each of +tracers+, the bytes a `syswrite` / `write_nonblock`
    # of +string+ reports written: the first +written+ bytes, so a partial
    # nonblocking write records only its prefix. A call that wrote nothing (it
    # returned 0, or `:wait_writable` under `exception: false`) records no
    # Event; one that raised never reaches this point.
    def self.record_stdout_written(tracers, location, string, written)
      return unless written.is_a?(Integer) && written.positive?

      record_stdout(tracers, location, string.byteslice(0, written))
    end

    def self.without_stdout_capture
      previous = Thread.current.thread_variable_get(STDOUT_CAPTURE_GUARD)
      Thread.current.thread_variable_set(STDOUT_CAPTURE_GUARD, true)
      yield
    ensure
      Thread.current.thread_variable_set(STDOUT_CAPTURE_GUARD, previous)
    end

    # Run a stdout write and the recording of its Event under STDOUT_LOCK.
    #
    # Yields the recorders registered when the lock was taken: a snapshot, so
    # callbacks never iterate a list that `install`/`uninstall` mutate, and a
    # recorder stopped before the lock was taken receives nothing. With no
    # recorder registered the block runs without the lock (an empty snapshot).
    def self.synchronize_stdout
      return yield([]) if @@tracers.empty?

      with_stdout_lock { yield @@tracers.dup }
    end

    # Record +content+ as one stdout Event in each of +tracers+. The
    # per-thread guard keeps a recorder's own output from being captured.
    def self.record_stdout(tracers, location, content)
      return if tracers.empty?

      without_stdout_capture do
        tracers.each { |tracer| tracer.record_event(location.path, location.lineno, content) }
      end
    end

    # Run a change to the registered recorders under STDOUT_LOCK, after any
    # write whose Event is in progress on another thread.
    def self.change_registration(&block)
      @@pending_registration_changes << true
      begin
        with_stdout_lock(&block)
      ensure
        @@pending_registration_changes.pop
      end
    end

    # Hold STDOUT_LOCK around the block. Ruby refuses to lock a Mutex or a
    # Monitor in a signal handler (ThreadError "can't be called from trap
    # context"), and a `trap` block may print or stop recording; there the
    # block runs without the lock, as it did before the lock existed, rather
    # than raising into the program's handler.
    def self.with_stdout_lock
      locked = begin
        STDOUT_LOCK.mon_enter
        true
      rescue ThreadError
        false
      end
      begin
        yield
      ensure
        if locked
          STDOUT_LOCK.mon_exit
          Thread.pass unless @@pending_registration_changes.empty? || STDOUT_LOCK.mon_owned?
        end
      end
    end

    def self.install(tracer)
      change_registration { install_locked(tracer) }
    end

    def self.install_locked(tracer)
      return if @@tracers.include?(tracer)
      @@tracers << tracer
      IO.prepend(StdoutWrites) unless IO.ancestors.include?(StdoutWrites)

      if @@tracers.length == 1
        Kernel.module_eval do
          alias_method :codetracer_original_p, :p unless method_defined?(:codetracer_original_p)
          alias_method :codetracer_original_puts, :puts unless method_defined?(:codetracer_original_puts)
          alias_method :codetracer_original_print, :print unless method_defined?(:codetracer_original_print)

          # Kernel#p, #puts and #print write to `$stdout`. When that is not on
          # descriptor 1 their output is not standard output: each delegates
          # unrecorded and unguarded, so a `$stdout` object that itself writes
          # to descriptor 1 still records that write through StdoutWrites.
          #
          # Otherwise each computes its Event content first, then records the
          # Event and calls the original method under STDOUT_LOCK, so no other
          # thread's stdout write lands between the two. The original method
          # still converts +args+ itself, a second time.
          define_method(:p) do |*args|
            return codetracer_original_p(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            content = if args.length == 1 && args.first.is_a?(Array)
              args.first.map(&:inspect).join("\n") + "\n"
            else
              args.map(&:inspect).join("\n") + "\n"
            end
            KernelPatches.synchronize_stdout do |tracers|
              KernelPatches.record_stdout(tracers, loc, content)
              KernelPatches.without_stdout_capture { codetracer_original_p(*args) }
            end
          end

          define_method(:puts) do |*args|
            return codetracer_original_puts(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            content = args.join("\n") + "\n"
            KernelPatches.synchronize_stdout do |tracers|
              KernelPatches.record_stdout(tracers, loc, content)
              KernelPatches.without_stdout_capture { codetracer_original_puts(*args) }
            end
          end

          define_method(:print) do |*args|
            return codetracer_original_print(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            content = args.join
            KernelPatches.synchronize_stdout do |tracers|
              KernelPatches.record_stdout(tracers, loc, content)
              KernelPatches.without_stdout_capture { codetracer_original_print(*args) }
            end
          end
        end
      end
    end

    # Takes STDOUT_LOCK first, so a write whose Event is in progress on
    # another thread completes before +tracer+ is removed, and none reaches
    # +tracer+ after this returns.
    def self.uninstall(tracer)
      change_registration { uninstall_locked(tracer) }
    end

    def self.uninstall_locked(tracer)
      @@tracers.delete(tracer)

      if @@tracers.empty? && Kernel.private_method_defined?(:codetracer_original_p)
        Kernel.module_eval do
          alias_method :p, :codetracer_original_p
          alias_method :puts, :codetracer_original_puts
          alias_method :print, :codetracer_original_print
        end
      end
    end

    # Uninstall all active tracers and restore the original Kernel methods.
    def self.reset
      change_registration do
        @@tracers.dup.each { |tracer| uninstall_locked(tracer) }
      end
    end

    private_class_method :install_locked, :uninstall_locked, :change_registration, :with_stdout_lock
  end
end
