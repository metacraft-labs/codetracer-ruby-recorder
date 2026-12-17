# frozen_string_literal: true

# The pure recorder used as a library: `PureRubyRecorder.new(out_dir)`,
# `start` / `stop`, `trace_block`, `record_event` and `flush_trace`.
#
# * `trace_block` needs a block, reports `tracing` while the block runs and
#   records the program's output only while it runs; once the block
#   returns, `tracing` is false and nothing more is recorded;
# * `stop` ends recording until the next `start`, as
#   examples/selective_tracing_pure.rb shows: no call or line that runs in
#   between is recorded, and `tracing` is false;
# * `record_event` attributes output to the location it is given -- a
#   caller string `path:line ...` (a Windows `D:/...` path included) or an
#   explicit path and line -- and refuses any other arity;
# * every Return the trace holds belongs to a Call it also holds, even when
#   recording starts inside a method that then returns;
# * the recorder itself, kept in a local, is never recorded as a program
#   value;
# * `flush_trace` with no output directory falls back to
#   `$CODETRACER_RUBY_RECORDER_OUT_DIR`, then the working directory.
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
    script = script_path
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

  # The script `run_script` writes and runs.
  def script_path
    File.join(@root, 'script.rb')
  end

  # 1-based numbers of the lines of the script that end with +marker+ (a
  # trailing comment).
  def marked_lines(marker)
    Utf8IO.readlines(script_path).each_with_index.filter_map do |line, index|
      index + 1 if line.chomp.end_with?(marker)
    end
  end

  def trace_in(dir)
    JSON.parse(Utf8IO.read(File.join(dir, 'trace.json')))
  end

  # Names of the functions the trace's Calls enter, in order.
  def call_names(trace)
    functions = trace.filter_map { |event| event.dig('Function', 'name') }
    trace.filter_map { |event| functions.fetch(event['Call']['function_id']) if event.key?('Call') }
  end

  # Lines of the Steps the trace holds in the script, in order.
  def script_step_lines(trace)
    paths = trace.filter_map { |event| event['Path'] }
    trace.filter_map do |event|
      step = event['Step']
      step['line'] if step && paths.fetch(step['path_id']) == script_path
    end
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

  # Once the block returns, `trace_block` has stopped recording. A line
  # marked `# on` runs inside the block; one marked `# off` runs after it.
  def test_trace_block_ends_recording_when_the_block_returns
    stdout, stderr, status = run_script(<<~RUBY)
      def inside_the_block; end
      def after_the_block; end

      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      recorder.trace_block do
        inside_the_block # on
      end
      after = recorder.tracing # off
      after_the_block # off
      puts after.inspect # off
      recorder.flush_trace # off
    RUBY
    assert status.success?, stderr

    trace = trace_in(@trace_dir)
    # The block given to `trace_block` is itself a recorded frame (a block
    # runs in a frame of its own): it encloses the one call made inside it.
    assert_equal ['block in <main>', 'inside_the_block'], call_names(trace),
                 'only the block and the call made inside it are recorded'
    steps = script_step_lines(trace)
    assert_empty steps & marked_lines('# off'), 'no line after the block is recorded'
    assert_empty marked_lines('# on') - steps, "control: the block's lines are recorded"
    assert_equal "false\n", stdout, '`tracing` once the block has returned'
  end

  # As examples/selective_tracing_pure.rb shows: what runs after `stop` is
  # not recorded, what runs after the next `start` is, and `tracing` tells
  # which. A line marked `# on` runs while recording is on, one marked
  # `# off` after a `stop`.
  def test_stop_ends_recording_until_the_next_start
    stdout, stderr, status = run_script(<<~RUBY)
      def first_window; end
      def while_stopped; end
      def second_window; end
      def after_the_last_stop; end

      recorder = CodeTracer::PureRubyRecorder.new(#{@trace_dir.inspect})
      states = []
      recorder.start
      first_window # on
      recorder.stop
      states << recorder.tracing # off
      while_stopped # off
      recorder.start
      states << recorder.tracing # on
      second_window # on
      recorder.stop
      states << recorder.tracing # off
      after_the_last_stop # off
      puts states.inspect # off
      recorder.flush_trace # off
    RUBY
    assert status.success?, stderr

    trace = trace_in(@trace_dir)
    assert_equal %w[first_window second_window], call_names(trace),
                 'calls are recorded from each start to the next stop, and only then'
    steps = script_step_lines(trace)
    assert_empty steps & marked_lines('# off'), 'no line after a stop is recorded'
    assert_empty marked_lines('# on') - steps, 'control: the lines after each start are recorded'
    assert_equal "[false, true, false]\n", stdout, '`tracing` after stop, start and stop again'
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
    calls = call_names(trace)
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
end
