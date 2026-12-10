# SPDX-License-Identifier: MIT

require 'monitor'

module CodeTracer
  module KernelPatches
    @@tracers = []
    STDOUT_CAPTURE_GUARD = :codetracer_stdout_capture_suppressed

    # One reentrant lock for standard output (descriptor 1), shared by every
    # path that writes to it and records the write as an Event.
    #
    # Under the GVL a thread can be switched out between a write and the Event
    # that records it; without a lock another thread's write and Event can
    # land in between, so the recorded Event order would differ from the
    # order of the bytes on stdout. Holding this lock from each write through
    # its Event keeps the two orders equal across threads. It is reentrant
    # (a `Monitor`, https://docs.ruby-lang.org/en/master/Monitor.html) because
    # a recorder's own callbacks may write, or stop a recorder, on the thread
    # that already holds it.
    #
    # The lock is taken only while a recorder is registered. Arguments are
    # converted (which may run user code) before it is taken. Registration
    # changes take it too, so stopping a recorder waits for a write whose
    # Event is in progress, and no Event reaches that recorder afterwards.
    STDOUT_LOCK = Monitor.new

    # One entry per thread waiting in `install`/`uninstall` for STDOUT_LOCK.
    # Ruby's locks are not fair: a thread writing in a loop releases the lock
    # and takes it again before a waiting thread wakes, so without this a stop
    # made while another thread writes could wait indefinitely. A writer that
    # releases the lock while a change is pending yields once to let it in.
    # (`Array#<<` and `#pop` are single C calls, atomic under the GVL.)
    @@pending_registration_changes = []

    # Delegate to the real IO writer. Ruby puts/print pass their actual
    # converted chunks here, so newline/array formatting remains Ruby's own.
    module StdoutWrites
      def write(*values)
        return super unless equal?($stdout) && KernelPatches.capture_stdout?

        # Convert first: `to_s` is user code and must not run under the lock.
        strings = values.map { |value| value.is_a?(String) ? value : format('%s', value) }
        # Taken here, outside the lock's block, so the frame is the caller's.
        location = caller_locations(1, 1).first
        KernelPatches.synchronize_stdout do |tracers|
          result = super(*strings)
          KernelPatches.record_stdout(tracers, location, strings.join)
          result
        end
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

    # Record +content+ as one stdout Event in each of +tracers+. The
    # per-thread guard keeps a recorder's own output from being captured.
    def self.record_stdout(tracers, location, content)
      return if tracers.empty?

      without_stdout_capture do
        tracers.each { |tracer| tracer.record_event(location.path, location.lineno, content) }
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

          # Each patch computes its Event content first, then records the
          # Event and calls the original method under STDOUT_LOCK, so no other
          # thread's stdout write lands between the two. The original method
          # still converts +args+ itself, a second time.
          define_method(:p) do |*args|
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
            loc = caller_locations(1, 1).first
            content = args.join("\n") + "\n"
            KernelPatches.synchronize_stdout do |tracers|
              KernelPatches.record_stdout(tracers, loc, content)
              KernelPatches.without_stdout_capture { codetracer_original_puts(*args) }
            end
          end

          define_method(:print) do |*args|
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
