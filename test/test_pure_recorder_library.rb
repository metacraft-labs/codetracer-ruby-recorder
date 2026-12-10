# frozen_string_literal: true

# The pure recorder used as a library: `PureRubyRecorder.new(out_dir)`,
# `start` / `stop`, `trace_block`, `record_event` and `flush_trace`.
#
# * `trace_block` needs a block, reports `tracing` while the block runs and
#   records the program's output only while it runs;
# * `record_event` attributes output to the location it is given -- a
#   caller string `path:line ...` (a Windows `D:/...` path included) or an
#   explicit path and line -- and refuses any other arity;
# * every Return the trace holds belongs to a Call it also holds, even when
#   recording starts inside a method that then returns;
# * the recorder itself, kept in a local, is never recorded as a program
#   value;
# * `flush_trace` with no output directory falls back to
#   `$CODETRACER_RUBY_RECORDER_OUT_DIR`, then the working directory;
# * the `workdir` `flush_trace` writes to `trace_metadata.json` is the
#   directory the program was launched in, even after it changed directory.
#
# Each case runs a real Ruby script that loads the real library in a
# subprocess, under a deadline, and reads the `trace.json` it writes.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'timeout'
require 'tmpdir'
require_relative 'utf8_io'

class PureRecorderLibraryTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  LIB = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'lib', 'codetracer_pure_ruby_recorder')

  # Generous for a handful of traced lines.
  DEADLINE_SECONDS = 60

  def setup
    @root = Dir.mktmpdir('ct-pure-library-')
    @trace_dir = File.join(@root, 'trace')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  # Run +body+ as a script that has loaded the recorder library, from
  # +chdir+, and return [stdout, stderr, status].
  def run_script(body, env: {}, chdir: @root)
    script = File.join(@root, 'script.rb')
    File.write(script, "require #{LIB.inspect}\n#{body}")
    out_path = File.join(@root, 'stdout.txt')
    err_path = File.join(@root, 'stderr.txt')
    clean = { 'CODETRACER_RUBY_RECORDER_OUT_DIR' => nil, 'CODETRACER_RUBY_RECORDER_DEBUG' => nil }
    pid = Process.spawn(clean.merge(env), RbConfig.ruby, script, out: out_path, err: err_path, chdir: chdir)
    begin
      Timeout.timeout(DEADLINE_SECONDS) { Process.wait(pid) }
    rescue Timeout::Error
      Process.kill('KILL', pid)
      Process.wait(pid)
      flunk "script did not finish within #{DEADLINE_SECONDS}s"
    end
    [Utf8IO.read(out_path), Utf8IO.read(err_path), $?]
  end

  def trace_in(dir)
    JSON.parse(Utf8IO.read(File.join(dir, 'trace.json')))
  end

  # [path, line, content] for every output Event, located by the Step that
  # precedes it.
  def located_writes(trace)
    paths = []
    step = nil
    trace.each_with_object([]) do |event, writes|
      if event.key?('Path')
        paths << event['Path']
      elsif event.key?('Step')
        step = [paths.fetch(event['Step']['path_id']), event['Step']['line']]
      elsif event.key?('Event') && event['Event']['kind'].zero?
        writes << [*step, event['Event']['content']]
      end
    end
  end

  def variable_names(trace)
    trace.filter_map { |event| event['VariableName'] }
  end

  def test_trace_block_requires_a_block
    stdout, stderr, status = run_script(<<~RUBY)
      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      begin
        recorder.trace_block
      rescue ArgumentError
        puts 'ArgumentError'
      end
      puts recorder.tracing.inspect
    RUBY
    assert status.success?, stderr
    assert_equal "ArgumentError\nfalse\n", stdout
  end

  def test_trace_block_records_output_only_while_the_block_runs
    stdout, stderr, status = run_script(<<~RUBY)
      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      during = nil
      recorder.trace_block do
        during = recorder.tracing
        puts 'inside'
      end
      puts 'outside'
      recorder.flush_trace
      $stderr.puts during.inspect
    RUBY
    assert status.success?, stderr
    assert_equal "inside\noutside\n", stdout
    assert_equal 'true', stderr.strip, 'tracing is on while the block runs'
    assert_equal ["inside\n"], located_writes(trace_in(@trace_dir)).map(&:last)
  end

  def test_record_event_places_output_at_the_location_it_is_given
    stdout, stderr, status = run_script(<<~'RUBY'.sub('TRACE_DIR', @trace_dir.inspect))
      recorder = CodeTracer::PureRubyRecorder.new(TRACE_DIR)
      recorder.record_event(["/src/app.rb:12:in 'm'"], "a\n")
      recorder.record_event(["D:/src/win.rb:34:in 'm'"], "b\n")
      recorder.record_event(['no-location'], "c\n")
      recorder.record_event('/src/direct.rb', 5, "d\n")
      begin
        recorder.record_event('content only')
      rescue ArgumentError
        puts 'arity refused'
      end
      recorder.flush_trace
    RUBY
    assert status.success?, stderr
    assert_equal "arity refused\n", stdout
    assert_equal [['/src/app.rb', 12, "a\n"], ['D:/src/win.rb', 34, "b\n"], ['no-location', 0, "c\n"],
                  ['/src/direct.rb', 5, "d\n"]],
                 located_writes(trace_in(@trace_dir))
  end

  # The method that starts recording returns while recording is on; its
  # Call was never recorded, so neither is its Return.
  def test_returns_stay_paired_with_calls_when_recording_starts_inside_a_method
    stdout, stderr, status = run_script(<<~RUBY)
      def begin_recording(recorder)
        recorder.start
      end

      def increment(value)
        value + 1
      end

      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      begin_recording(recorder)
      result = increment(1)
      puts result
      recorder.stop
      recorder.flush_trace
    RUBY
    assert status.success?, stderr
    assert_equal "2\n", stdout

    trace = trace_in(@trace_dir)
    functions = trace.filter_map { |event| event.dig('Function', 'name') }
    calls = trace.filter_map { |event| functions.fetch(event['Call']['function_id']) if event.key?('Call') }
    returns = trace.count { |event| event.key?('Return') }
    assert_equal ['increment'], calls
    assert_equal calls.length, returns, 'every Return pairs with a recorded Call'
  end

  def test_a_recorder_kept_in_a_local_is_not_recorded_as_a_program_value
    stdout, stderr, status = run_script(<<~RUBY)
      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      recorder.start
      total = 1 + 1
      puts total
      recorder.stop
      recorder.flush_trace
    RUBY
    assert status.success?, stderr
    assert_equal "2\n", stdout

    names = variable_names(trace_in(@trace_dir))
    assert_includes names, 'total', 'control: the program locals are recorded'
    refute_includes names, 'recorder', 'the recorder itself is not a program value'
  end

  # Without an output directory the trace follows the CLI's fallback:
  # `$CODETRACER_RUBY_RECORDER_OUT_DIR`, then the working directory.
  def test_flush_trace_without_an_out_dir_uses_the_environment_then_the_working_directory
    body = lambda do |out_dir|
      <<~RUBY
        recorder = CodeTracer::PureRubyRecorder.new(#{out_dir.inspect})
        recorder.start
        puts 'recorded'
        recorder.stop
        recorder.flush_trace
      RUBY
    end
    env_dir = File.join(@root, 'from-env')
    work_dir = File.join(@root, 'work')
    FileUtils.mkdir_p(work_dir)

    _stdout, stderr, status = run_script(body.call(''), env: { 'CODETRACER_RUBY_RECORDER_OUT_DIR' => env_dir },
                                                        chdir: work_dir)
    assert status.success?, stderr
    assert_equal ["recorded\n"], located_writes(trace_in(env_dir)).map(&:last)
    refute File.exist?(File.join(work_dir, 'trace.json'))

    _stdout, stderr, status = run_script(body.call(nil), chdir: work_dir)
    assert status.success?, stderr
    assert_equal ["recorded\n"], located_writes(trace_in(work_dir)).map(&:last)
  end

  # `flush_trace` writes the same `workdir` as the CLI: the directory the
  # program was launched in (the recorder is created there), not the one it
  # changed to before the trace was flushed. The launch directory holds
  # neither the script nor the directory it moves to, so neither the
  # script's directory nor the parent of its new working directory can pass
  # for it.
  def test_flush_trace_records_the_launch_directory_as_workdir_after_a_directory_change
    launch = File.join(@root, 'launch')
    elsewhere = File.join(@root, 'elsewhere')
    FileUtils.mkdir_p([launch, elsewhere])

    stdout, stderr, status = run_script(<<~RUBY, chdir: launch)
      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      recorder.start
      Dir.chdir(#{elsewhere.inspect})
      puts Dir.pwd
      recorder.stop
      recorder.flush_trace
    RUBY
    assert status.success?, stderr
    assert_equal File.realpath(elsewhere), File.realpath(stdout.chomp), 'control: the program did change directory'

    metadata = JSON.parse(Utf8IO.read(File.join(@trace_dir, 'trace_metadata.json')))
    assert_equal File.realpath(launch), File.realpath(metadata.fetch('workdir')),
                 "workdir names the launch directory, not the program's new working directory"
  end
end
