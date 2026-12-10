# SPDX-License-Identifier: MIT

module CodeTracer
  module KernelPatches
    @@tracers = []
    STDOUT_CAPTURE_GUARD = :codetracer_stdout_capture_suppressed

    # The physical writes to the stdout receiver. Each delegates to the real
    # IO method with arguments converted exactly once, then records one Event.
    #
    # `IO#write` is what `puts`, `print`, `printf`, `putc`, `<<` and
    # `Kernel#display` reach through Ruby's own dispatch, so newline/array
    # formatting remains Ruby's own. `IO#syswrite` and `IO#write_nonblock` hand
    # their buffer to the descriptor without calling `write`
    # (https://docs.ruby-lang.org/en/3.4/IO.html#method-i-syswrite,
    # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-write_nonblock), so
    # they are intercepted in their own right.
    module StdoutWrites
      def write(*values)
        return super unless KernelPatches.capture_stdout_on?(self)

        strings = values.map { |value| KernelPatches.stdout_string(value) }
        result = super(*strings)
        KernelPatches.record_stdout(caller_locations(1, 1).first, strings.join)
        result
      end

      # Any other arity is left to the original method, which raises the
      # original ArgumentError.
      def syswrite(*values)
        return super unless values.length == 1 && KernelPatches.capture_stdout_on?(self)

        string = KernelPatches.stdout_string(values.first)
        written = super(string)
        KernelPatches.record_stdout_written(caller_locations(1, 1).first, string, written)
        written
      end

      def write_nonblock(*values, **options)
        return super unless values.length == 1 && KernelPatches.capture_stdout_on?(self)

        string = KernelPatches.stdout_string(values.first)
        written = super(string, **options)
        KernelPatches.record_stdout_written(caller_locations(1, 1).first, string, written)
        written
      end
    end

    def self.capture_stdout?
      !@@tracers.empty? && !Thread.current.thread_variable_get(STDOUT_CAPTURE_GUARD)
    end

    # Whether a physical write on +receiver+ records an Event: it is the
    # active stdout receiver, recording is on, and the write is not the
    # delegated re-entry of a write already being recorded.
    def self.capture_stdout_on?(receiver)
      receiver.equal?($stdout) && capture_stdout?
    end

    # The String an IO write method converts +value+ to (`rb_obj_as_string`:
    # `to_s`, or the default `Object#to_s` when that returns a non-String),
    # computed once so the bytes written and the bytes recorded are the same.
    def self.stdout_string(value)
      value.is_a?(String) ? value : format('%s', value)
    end

    # Record the bytes a `syswrite` / `write_nonblock` of +string+ reports
    # written: the first +written+ bytes, so a partial nonblocking write
    # records only its prefix. A call that wrote nothing (it returned 0, or
    # `:wait_writable` under `exception: false`) records no Event; one that
    # raised never reaches this point.
    def self.record_stdout_written(location, string, written)
      return unless written.is_a?(Integer) && written.positive?

      record_stdout(location, string.byteslice(0, written))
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

          define_method(:p) do |*args|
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
            loc = caller_locations(1, 1).first
            @@tracers.each do |t|
              t.record_event(loc.path, loc.lineno, args.join("\n") + "\n")
            end
            KernelPatches.without_stdout_capture { codetracer_original_puts(*args) }
          end

          define_method(:print) do |*args|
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
