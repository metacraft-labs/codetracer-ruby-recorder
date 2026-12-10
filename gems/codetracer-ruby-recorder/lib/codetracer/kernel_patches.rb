# SPDX-License-Identifier: MIT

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

    # Delegate to the real IO writer. Ruby puts/print pass their actual
    # converted chunks here, so newline/array formatting remains Ruby's own.
    # The capture check comes first so an unrecorded process pays nothing
    # more than before for a write.
    module StdoutWrites
      def write(*values)
        return super unless KernelPatches.capture_stdout? && KernelPatches.stdout_receiver?(self)

        strings = values.map { |value| value.is_a?(String) ? value : format('%s', value) }
        result = super(*strings)
        location = caller_locations(1, 1).first
        KernelPatches.record_stdout(location, strings.join)
        result
      end
    end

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
      # Snapshot registration before callbacks; no mutable iteration and no
      # lock held while recording. The guard is per-thread and exception-safe.
      tracers = @@tracers.dup
      without_stdout_capture do
        tracers.each { |tracer| tracer.record_event(location.path, location.lineno, content) }
      end
    end

    def self.install(tracer)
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
          define_method(:p) do |*args|
            return codetracer_original_p(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            content = if args.length == 1 && args.first.is_a?(Array)
              args.first.map(&:inspect).join("\n") + "\n"
            else
              args.map(&:inspect).join("\n") + "\n"
            end
            @@tracers.each do |t|
              t.record_event(loc.path, loc.lineno, content)
            end
            KernelPatches.without_stdout_capture { codetracer_original_p(*args) }
          end

          define_method(:puts) do |*args|
            return codetracer_original_puts(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            @@tracers.each do |t|
              t.record_event(loc.path, loc.lineno, args.join("\n") + "\n")
            end
            KernelPatches.without_stdout_capture { codetracer_original_puts(*args) }
          end

          define_method(:print) do |*args|
            return codetracer_original_print(*args) unless KernelPatches.stdout_receiver?($stdout)

            loc = caller_locations(1, 1).first
            @@tracers.each do |t|
              t.record_event(loc.path, loc.lineno, args.join)
            end
            KernelPatches.without_stdout_capture { codetracer_original_print(*args) }
          end
        end
      end
    end

    def self.uninstall(tracer)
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
      @@tracers.dup.each do |tracer|
        uninstall(tracer)
      end
    end
  end
end
