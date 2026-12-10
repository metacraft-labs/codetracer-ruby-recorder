# frozen_string_literal: true

# The command-line contract of the production recorder
# (`gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder`, implemented by
# `CodeTracer::RubyRecorder.parse_argv_and_trace_ruby_file`), as the README's
# "Usage" and "ENV variables" sections state it:
#
# * `--out-dir DIR` picks the output directory; `CODETRACER_RUBY_RECORDER_OUT_DIR`
#   is the fallback, and the CLI flag always takes precedence.
# * `CODETRACER_RUBY_RECORDER_DISABLED=1` or `true` skips recording entirely
#   while the target script still runs.
# * Arguments after the program name reach the traced program. A `--` right
#   after the program name only separates them from it
#   (`<path to ruby file> [-- <program args>]`).
# * There is no `--format` flag: asking for one is a clear error.
#
# Every case runs the real CLI in a real subprocess with the real native
# extension; a recording is checked by the `.ct` it leaves behind. Nothing is
# mocked.

require 'minitest/autorun'
require 'fileutils'
require 'rbconfig'
require 'tmpdir'
require_relative 'utf8_io'
require_relative '../gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder'

class RecorderCliTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder')

  # Printed by the traced program: what it saw, and proof that it ran.
  PROGRAM = <<~RUBY
    puts "ARGV=\#{ARGV.inspect}"
    puts "OUT_DIR=\#{ENV['CODETRACER_RUBY_RECORDER_OUT_DIR'].inspect}"
    # Runs after the recorder's own teardown, when the CLI exits.
    at_exit { puts "SPANS_BOUND_AFTER_RECORDING=\#{CodeTracer::Native.active?}" }
    puts 'PROGRAM-RAN'
  RUBY

  def setup
    @dir = Dir.mktmpdir('codetracer-cli-')
    @program = File.join(@dir, 'prog.rb')
    File.write(@program, PROGRAM)
  end

  def teardown
    FileUtils.remove_entry(@dir) if File.directory?(@dir)
  end

  # Run the CLI with +args+ from inside the temporary directory. The disabled
  # and out-dir variables are removed unless +env+ sets them, so the caller's
  # environment cannot decide a case.
  def run_cli(*args, env: {})
    clean = { 'CODETRACER_RUBY_RECORDER_DISABLED' => nil, 'CODETRACER_RUBY_RECORDER_OUT_DIR' => nil }
    Utf8IO.capture3(clean.merge(env), RbConfig.ruby, RECORDER, *args, chdir: @dir)
  end

  def containers_in(dir)
    Dir.glob(File.join(dir, '*.ct'))
  end

  def assert_recorded_into(dir, output)
    refute_empty containers_in(dir), "no .ct container in #{dir}\n#{output}"
  end

  def test_out_dir_flag_outranks_the_environment_variable
    flag_dir = File.join(@dir, 'from-flag')
    env_dir = File.join(@dir, 'from-env')
    stdout, stderr, status = run_cli('--out-dir', flag_dir, @program,
                                     env: { 'CODETRACER_RUBY_RECORDER_OUT_DIR' => env_dir })

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_recorded_into(flag_dir, stdout + stderr)
    assert_empty containers_in(env_dir), 'the environment variable won over --out-dir'
  end

  def test_environment_variable_is_the_out_dir_fallback
    env_dir = File.join(@dir, 'from-env')
    stdout, stderr, status = run_cli(@program, env: { 'CODETRACER_RUBY_RECORDER_OUT_DIR' => env_dir })

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_recorded_into(env_dir, stdout + stderr)
    assert_empty containers_in(@dir), 'the recording went to the working directory instead'
  end

  # The traced program, and any process it starts, sees the directory the
  # recording is written to.
  def test_traced_program_sees_the_effective_out_dir
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, @program)

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, "OUT_DIR=#{out_dir.inspect}"
  end

  def test_program_arguments_reach_the_traced_program
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, @program, 'alpha', 'beta')

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'ARGV=["alpha", "beta"]'
    assert_recorded_into(out_dir, stdout + stderr)
  end

  # The README's Usage grammar is `<path to ruby file> [-- <program args>]`,
  # and its example records `examples/runtime_code_execution.rb -- 2`: the `--`
  # right after the program path separates the program from its own
  # arguments, so the program sees ["2"], not ["--", "2"]. A disabled recorder
  # runs the program with the same arguments.
  def test_double_dash_after_the_program_separates_its_arguments
    stdout, stderr, status = run_cli('--out-dir', 'traces', @program, '--', '2')

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'ARGV=["2"]'
    assert_recorded_into(File.join(@dir, 'traces'), stdout + stderr)

    stdout, stderr, status = run_cli(@program, '--', '2', env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' })

    assert_predicate status, :success?, "disabled:\n#{stdout}\n#{stderr}"
    assert_includes stdout, 'ARGV=["2"]', 'a disabled recorder passed the separator to the program'
  end

  # Only the `--` right after the program path is the separator: what follows
  # it reaches the program as given, a further `--` included, and a `--` after
  # a program argument is itself a program argument.
  def test_only_the_double_dash_right_after_the_program_is_consumed
    { %w[-- -- x] => 'ARGV=["--", "x"]', %w[a -- b] => 'ARGV=["a", "--", "b"]' }.each_with_index do |(args, seen), index|
      stdout, stderr, status = run_cli('--out-dir', "traces-#{index}", @program, *args)

      assert_predicate status, :success?, "<program> #{args.join(' ')}:\n#{stdout}\n#{stderr}"
      assert_includes stdout, seen, "<program> #{args.join(' ')}"
    end
  end

  # The recording writes the program's source next to the container, so the
  # trace can be replayed on a machine without the original file.
  def test_recording_bundles_the_program_source
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, 'prog.rb')

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    bundled = File.join(out_dir, 'meta_dat', 'sources', 'prog.rb')
    assert File.file?(bundled), "#{bundled} was not written"
    assert_equal PROGRAM, File.read(bundled)
  end

  # `load` also finds a program on the load path. Such a program has no file
  # at the given path to bundle, and is recorded all the same.
  def test_program_found_on_the_load_path_is_recorded
    lib_dir = File.join(@dir, 'lib')
    FileUtils.mkdir_p(lib_dir)
    FileUtils.mv(@program, File.join(lib_dir, 'prog.rb'))
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, 'prog.rb', env: { 'RUBYLIB' => lib_dir })

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'PROGRAM-RAN'
    assert_recorded_into(out_dir, stdout + stderr)
  end

  # Once the recording is flushed, the span and marker entry points report
  # "not recording" again, so code still running at exit (a server finishing a
  # request, an at_exit hook) is not handed a closed writer.
  def test_span_entry_points_are_unbound_when_the_recording_ends
    stdout, stderr, status = run_cli('--out-dir', File.join(@dir, 'trace'), @program)

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'SPANS_BOUND_AFTER_RECORDING=false'
  end

  # The exit status reports whether a trace was left behind: a run whose
  # container is gone by the end (here the program deletes it) fails with a
  # warning instead of claiming success.
  def test_run_that_leaves_no_container_fails_with_a_warning
    File.write(@program, <<~RUBY)
      Dir.glob(File.join(ENV.fetch('CODETRACER_RUBY_RECORDER_OUT_DIR'), '*.ct')).each { |ct| File.delete(ct) }
      puts 'PROGRAM-RAN'
    RUBY
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, @program)

    assert_includes stdout, 'PROGRAM-RAN'
    assert_equal 1, status.exitstatus, "#{stdout}\n#{stderr}"
    assert_includes stderr, "no .ct trace file produced in #{out_dir}"
  end

  # Used as a library, `trace_ruby_file` returns only once the container is
  # complete: it can be decoded before the calling process exits.
  def test_trace_ruby_file_returns_with_the_container_complete
    out_dir = File.join(@dir, 'trace')
    script = <<~RUBY
      require #{File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder').inspect}
      require #{File.join(__dir__, 'ct_print_support').inspect}
      include CtPrintSupport
      status = CodeTracer::RubyRecorder.trace_ruby_file(#{@program.inspect}, #{out_dir.inspect})
      events = ct_print_events(Dir.glob(File.join(#{out_dir.inspect}, '*.ct')).fetch(0))
      writes = events.select { |event| event['type'] == 'io' }.map { |event| event['data'] || event['content'] }
      puts "STATUS=\#{status} STEPS=\#{events.count { |event| event['type'] == 'step' }} WRITES=\#{writes.inspect}"
    RUBY
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, '-rjson', '-e', script, chdir: @dir)

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    summary = stdout.lines.grep(/\ASTATUS=/).fetch(0)
    assert_match(/\ASTATUS=0 STEPS=[1-9]/, summary)
    assert_includes summary, '"PROGRAM-RAN\n"'
  end

  def test_missing_program_prints_usage_and_fails
    stdout, stderr, status = run_cli

    assert_equal 1, status.exitstatus, "#{stdout}\n#{stderr}"
    assert_includes stderr, 'usage: codetracer-ruby-recorder'
  end

  # Every spelling of the removed flag gets the explanatory error, not an
  # OptionParser backtrace and not a recording.
  def test_every_spelling_of_the_format_flag_is_rejected_with_an_explanation
    [%w[--format json], %w[--format=json], %w[-f binary], %w[-f=binary]].each do |flag|
      out_dir = File.join(@dir, "trace-#{flag.join}")
      stdout, stderr, status = run_cli('--out-dir', out_dir, *flag, @program)

      refute_predicate status, :success?, "#{flag.inspect} was accepted"
      assert_includes stderr, 'the --format / -f flag has been removed', "#{flag.inspect}:\n#{stderr}"
      refute_includes stdout, 'PROGRAM-RAN', "#{flag.inspect} still ran the program"
    end
  end

  def test_disabled_recording_still_runs_the_program_with_its_arguments
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, @program, 'alpha',
                                     env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' })

    assert_equal 0, status.exitstatus, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'PROGRAM-RAN'
    assert_includes stdout, 'ARGV=["alpha"]'
    assert_empty containers_in(out_dir), 'a disabled recorder wrote a trace'
  end

  # `1` and `true` disable recording, case-insensitively and ignoring
  # surrounding blanks; any other value, or none, leaves it enabled.
  def test_disabled_variable_accepts_one_and_true_only
    { '1' => true, 'true' => true, 'TRUE' => true, ' True ' => true, " 1\n" => true,
      nil => false, '' => false, '0' => false, 'false' => false, 'yes' => false }.each do |value, disabled|
      with_env('CODETRACER_RUBY_RECORDER_DISABLED' => value) do
        assert_equal disabled, CodeTracer::RubyRecorder.disabled_via_env?,
                     "CODETRACER_RUBY_RECORDER_DISABLED=#{value.inspect}"
      end
    end
  end

  def test_disabled_variable_is_honoured_by_the_cli_in_any_case
    out_dir = File.join(@dir, 'trace')
    stdout, stderr, status = run_cli('--out-dir', out_dir, @program,
                                     env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => ' TRUE ' })

    assert_equal 0, status.exitstatus, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'PROGRAM-RAN'
    assert_empty containers_in(out_dir), 'a disabled recorder wrote a trace'
  end

  # Used as a library, the disabled path leaves the caller's ARGV as it was.
  def test_disabled_run_restores_the_callers_argv
    script = <<~RUBY
      require #{File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder').inspect}
      ARGV.replace(%w[caller args])
      status = CodeTracer::RubyRecorder.parse_argv_and_trace_ruby_file([#{@program.inspect}, 'inner'])
      puts "STATUS=\#{status} AFTER=\#{ARGV.inspect}"
    RUBY
    stdout, stderr, status = Utf8IO.capture3({ 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' },
                                             RbConfig.ruby, '-e', script, chdir: @dir)

    assert_predicate status, :success?, "#{stdout}\n#{stderr}"
    assert_includes stdout, 'ARGV=["inner"]'
    assert_includes stdout, 'STATUS=0 AFTER=["caller", "args"]'
  end

  private

  def with_env(vars)
    saved = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| ENV[key] = value }
  end
end
