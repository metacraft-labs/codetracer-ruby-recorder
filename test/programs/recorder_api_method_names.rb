# frozen_string_literal: true
# The program's own methods may share their names with the recorder's API:
# CodeTracer::RubyRecorder#start / #stop / #record_event / #flush_trace and
# CodeTracerNativeRecorder#enable_tracing / #disable_tracing. They are still
# the program's calls: each one is recorded, and each body runs in its own
# frame, not in the caller's.
#
# Recorded by test_native_records_user_methods_named_like_the_recorder_api in
# test/test_tracer.rb. It has no trace fixture: its `Engine` receiver is
# recorded with an address that differs from run to run.

class Engine
  def start
    state = 'running'
    state
  end

  def enable_tracing
    enabled = true
    enabled
  end

  def record_event(name)
    entry = "event #{name}"
    entry
  end

  def flush_trace
    flushed = 2
    flushed
  end

  def disable_tracing
    enabled = false
    enabled
  end

  def stop
    state = 'stopped'
    state
  end
end

engine = Engine.new
puts engine.start
puts engine.enable_tracing
puts engine.record_event('tick')
puts engine.flush_trace
puts engine.disable_tracing
puts engine.stop
