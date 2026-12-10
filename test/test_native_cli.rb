# frozen_string_literal: true

# The production recorder's command line and library entry points, as the
# README ("Usage", "ENV variables") and the API comments in
# `gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder.rb` describe
# them.
#
# Every test runs the real CLI, or the real library in a separate Ruby
# process, and looks only at what a user of the recorder can observe: the
# exit status, the program's output, where the `.ct` container lands, and
# what the container holds as decoded by the shipped `ct-print`.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

require_relative 'ct_print_support'
require_relative 'utf8_io'

class NativeCliTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder')
  GEM_LIB = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib')

  # A traced program that reports the arguments it was given.
  ARGS_PROGRAM = <<~'RUBY'
    puts "ARGS=#{ARGV.inspect}"
  RUBY

  # The recorder's environment variables are cleared for every run, so a
  # value in the caller's shell cannot decide a test; each test sets exactly
  # the ones it is about.
  CLEAN_ENV = {
    'CODETRACER_RUBY_RECORDER_OUT_DIR' => nil,
    'CODETRACER_RUBY_RECORDER_DISABLED' => nil
  }.freeze

  def setup
    @root = Dir.mktmpdir('codetracer-native-cli-')
    @program = File.join(@root, 'args.rb')
    File.write(@program, ARGS_PROGRAM)
  end

  def teardown
    FileUtils.remove_entry(@root) if File.directory?(@root)
  end

  # README: "`CODETRACER_RUBY_RECORDER_DISABLED` -- set to `1` or `true` to
  # skip recording entirely; the target script still runs", and
  # `RubyRecorder.disabled_via_env?` accepts the words case-insensitively.
  # "Still runs" means runs as it would have been run under the recorder:
  # with the arguments given after it, and with the CLI reporting success.
  def test_disabled_runs_the_program_with_its_arguments_and_records_nothing
    %w[true TRUE].each do |setting|
      out_dir = File.join(@root, "disabled-#{setting}")
      stdout, stderr, status = run_cli({ 'CODETRACER_RUBY_RECORDER_DISABLED' => setting },
                                       '--out-dir', out_dir, @program, 'alpha', 'beta')

      assert_predicate status, :success?, "DISABLED=#{setting}: the CLI failed\n#{stderr}"
      assert_includes stdout, 'ARGS=["alpha", "beta"]',
                      "DISABLED=#{setting}: the program did not receive its arguments"
      assert_empty Dir.glob(File.join(out_dir, '**', '*.ct')),
                   "DISABLED=#{setting} must skip recording, but a container was written"
    end
  end

  # README: "`CODETRACER_RUBY_RECORDER_OUT_DIR` -- fallback for `--out-dir`.
  # CLI flags always take precedence."
  def test_out_dir_flag_takes_precedence_over_the_environment
    env_dir = File.join(@root, 'from-env')
    flag_dir = File.join(@root, 'from-flag')
    _stdout, stderr, status = run_cli({ 'CODETRACER_RUBY_RECORDER_OUT_DIR' => env_dir },
                                      '--out-dir', flag_dir, @program)

    assert_predicate status, :success?, stderr
    assert_equal 1, Dir.glob(File.join(flag_dir, '*.ct')).length,
                 'the recording did not land in the --out-dir directory'
    assert_empty Dir.glob(File.join(env_dir, '**', '*.ct')),
                 'the environment variable won over an explicit --out-dir'
  end

  # README usage: the recorder "writes a `*.ct` CTFS bundle into DIR
  # (defaults to ./, or $CODETRACER_RUBY_RECORDER_OUT_DIR when set)".
  def test_recording_lands_in_the_working_directory_by_default
    workdir = File.join(@root, 'workdir')
    FileUtils.mkdir_p(workdir)
    _stdout, stderr, status = run_cli({}, @program, chdir: workdir)

    assert_predicate status, :success?, stderr
    assert_equal 1, Dir.glob(File.join(workdir, '*.ct')).length,
                 "no .ct container in the working directory; it holds #{Dir.children(workdir).inspect}"
  end

  # README: "There is no `--format` flag ... Use `ct print` to convert the
  # recorded `*.ct` trace". Every spelling of the removed flag is refused,
  # nothing is recorded, and the refusal names the tool that does convert.
  def test_every_spelling_of_the_removed_format_flag_is_refused_with_a_pointer_to_ct_print
    [%w[--format json], %w[--format=json], %w[-f json], %w[-f=json]].each do |flag|
      out_dir = File.join(@root, "format#{flag.join.tr('=', '_')}")
      _stdout, stderr, status = run_cli({}, *flag, '--out-dir', out_dir, @program)

      refute_predicate status, :success?, "`#{flag.join(' ')}` was accepted"
      assert_includes stderr, 'ct print', "`#{flag.join(' ')}`: the refusal does not point to `ct print`"
      assert_empty Dir.glob(File.join(out_dir, '**', '*.ct')), "`#{flag.join(' ')}` still recorded"
    end
  end

  # `RubyRecorder.trace_ruby_file` is a library entry point as well as the
  # CLI's: it gives the traced program its arguments through ARGV, and hands
  # the caller its own ARGV back afterwards ("Restore original ARGV").
  def test_trace_ruby_file_gives_the_caller_its_argv_back
    driver = write_driver(<<~'RUBY')
      require 'codetracer_ruby_recorder'
      program, out_dir = ARGV.shift(2)
      ARGV.replace(%w[caller-argument])
      status = CodeTracer::RubyRecorder.trace_ruby_file(program, out_dir, %w[alpha beta])
      puts "STATUS=#{status} CALLER_ARGV=#{ARGV.inspect}"
    RUBY
    out_dir = File.join(@root, 'library')
    stdout, stderr, status = run_ruby(driver, @program, out_dir)

    assert_predicate status, :success?, stderr
    assert_includes stdout, 'ARGS=["alpha", "beta"]', 'the traced program did not receive its arguments'
    assert_includes stdout, 'STATUS=0 CALLER_ARGV=["caller-argument"]',
                    'trace_ruby_file did not give the caller its ARGV back'
  end

  # `RubyRecorder#stop` disarms the recorder: code that runs after it is not
  # recorded, even though the recording is flushed only later.
  def test_code_after_stop_is_not_recorded
    driver = write_driver(<<~'RUBY')
      require 'codetracer_ruby_recorder'
      recorder = CodeTracer::RubyRecorder.new(ARGV.fetch(0))
      recorder.start
      recorded_line = __LINE__
      recorder.stop
      unrecorded_line = __LINE__
      recorder.flush_trace
      puts "LINES=#{recorded_line},#{unrecorded_line}"
    RUBY
    out_dir = File.join(@root, 'stop')
    stdout, stderr, status = run_ruby(driver, out_dir)
    assert_predicate status, :success?, stderr
    recorded_line, unrecorded_line = stdout[/LINES=(\d+,\d+)/, 1].split(',').map(&:to_i)

    lines = step_lines(container_in(out_dir), driver)
    assert_includes lines, recorded_line, 'the control line before stop was not recorded'
    refute_includes lines, unrecorded_line, 'a line executed after RubyRecorder#stop was recorded'
  end

  # `RubyRecorder#flush_trace` unbinds the span entry points before the
  # writer closes: a middleware still finishing a request afterwards gets the
  # "not recording" answer (`register_span` -> false, `next_step_index` ->
  # nil) instead of an error from a closed writer.
  def test_span_entry_points_report_not_recording_after_flush_trace
    driver = write_driver(<<~'RUBY')
      require 'codetracer_ruby_recorder'
      recorder = CodeTracer::RubyRecorder.new(ARGV.fetch(0))
      recorder.start
      during = CodeTracer::Native.active?
      recorder.stop
      recorder.flush_trace
      registered = begin
        CodeTracer::Native.register_span(span_id: CodeTracer::Native.allocate_span_id,
                                         span_type: 'web-request', label: 'GET /late')
      rescue StandardError => e
        "#{e.class}: #{e.message}"
      end
      puts "DURING=#{during} AFTER=#{CodeTracer::Native.active?} " \
           "REGISTERED=#{registered.inspect} STEP=#{CodeTracer::Native.next_step_index.inspect}"
    RUBY
    stdout, stderr, status = run_ruby(driver, File.join(@root, 'flushed'))

    assert_predicate status, :success?, stderr
    assert_includes stdout, 'DURING=true', 'the span entry points were not bound while recording'
    assert_includes stdout, 'AFTER=false REGISTERED=false STEP=nil',
                    'after flush_trace the span entry points must report "not recording"'
  end

  # `trace_ruby_file` checks that the run left a `.ct` container in the
  # output directory ("Verify trace files were actually produced") and
  # reports a run that did not as a failure: the CLI warns and exits
  # non-zero instead of reporting success for a recording that does not
  # exist. Here the traced program removes its own container while it is
  # being written.
  def test_a_run_that_leaves_no_recording_behind_is_reported_as_a_failure
    out_dir = File.join(@root, 'vanishing')
    program = File.join(@root, 'vanishing.rb')
    File.write(program, <<~'RUBY')
      removed = Dir.glob(File.join(ARGV.fetch(0), '*.ct')).count do |container|
        File.delete(container)
        true
      rescue SystemCallError
        false
      end
      puts "REMOVED=#{removed}"
    RUBY
    stdout, stderr, status = run_cli({}, '--out-dir', out_dir, program, out_dir)
    removed = stdout[/REMOVED=(\d+)/, 1]
    refute_nil removed, "the traced program did not run\n#{stderr}"

    if Gem.win_platform? && removed == '0'
      # Windows refuses to delete a file another handle holds open, so the
      # container survives and the run is a success.
      assert_predicate status, :success?, stderr
      assert_equal 1, Dir.glob(File.join(out_dir, '*.ct')).length
      return
    end

    assert_equal '1', removed, "the traced program found no container to remove\n#{stderr}"
    assert_empty Dir.glob(File.join(out_dir, '*.ct'))
    refute_predicate status, :success?, 'a run that left no .ct container was reported as a success'
    assert_includes stderr, 'no .ct trace file produced', 'the CLI did not say why the run failed'
  end

  # The counterpart of the test above: a run that DOES leave its container in
  # the output directory is a successful recording, and exits 0 (the recorder
  # CLI convention: "0 only when the recording completed"). That holds for a
  # relative `--out-dir` too, which names a directory under the working
  # directory the CLI was started in (the README example records with
  # `--out-dir traces` and reads `traces/*.ct` back from the same place), even
  # when the traced program changes its own working directory: the recording
  # does not follow it, and neither may the check that looks for it.
  #
  # The CLI starts in a directory whose name holds glob metacharacters, as a
  # project directory's name may: the relative `--out-dir` is resolved
  # against it, and the result must not be read as a glob pattern.
  def test_a_relative_out_dir_recording_succeeds_when_the_program_changes_directory
    start = File.join(@root, 'project [1] {a}')
    elsewhere = File.join(@root, 'elsewhere')
    FileUtils.mkdir_p([start, elsewhere])
    program = File.join(@root, 'chdir.rb')
    File.write(program, <<~'RUBY')
      Dir.chdir(ARGV.fetch(0))
      puts "CWD=#{Dir.pwd}"
    RUBY
    stdout, stderr, status = run_cli({}, '--out-dir', 'traces', program, elsewhere, chdir: start)
    cwd = stdout[/CWD=(.+)/, 1]
    refute_nil cwd, "the traced program did not run\n#{stderr}"
    assert_equal File.realpath(elsewhere), File.realpath(cwd.strip), 'the traced program did not change directory'

    assert_predicate status, :success?,
                     "a recording left in the relative --out-dir was reported as a failure\n#{stderr}"
    refute_includes stderr, 'no .ct trace file produced'
    # `base:` is taken literally, so the brackets and braces in `start` match
    # themselves (`container_in` would read them as a pattern).
    out_dir = File.join(start, 'traces')
    containers = Dir.glob('*.ct', base: out_dir)
    assert_equal 1, containers.length, "expected one .ct container in #{out_dir}"
    assert_empty Dir.glob('**/*.ct', base: elsewhere),
                 'the recording followed the program into the directory it changed to'
    assert_includes step_lines(File.join(out_dir, containers.first), program), 2,
                    'the line after the directory change was not recorded'
  end

  private

  def run_cli(env, *args, chdir: @root)
    Utf8IO.capture3(CLEAN_ENV.merge(env), RbConfig.ruby, RECORDER, *args, chdir: chdir)
  end

  def run_ruby(script, *args)
    Utf8IO.capture3(CLEAN_ENV, RbConfig.ruby, '-I', GEM_LIB, script, *args, chdir: @root)
  end

  def write_driver(source)
    path = File.join(@root, 'driver.rb')
    File.write(path, source)
    path
  end

  def container_in(out_dir)
    containers = Dir.glob(File.join(out_dir, '*.ct'))
    assert_equal 1, containers.length, "expected one .ct container in #{out_dir}"
    containers.first
  end

  # The lines of `source_path` that have a step in `container`.
  def step_lines(container, source_path)
    events = ct_print_events(container)
    path_ids = events.select { |e| e['type'] == 'path' && File.basename(e['name'].to_s) == File.basename(source_path) }
                     .map { |e| e['path_id'] }
    refute_empty path_ids, "#{source_path} was never recorded"
    events.select { |e| e['type'] == 'step' && path_ids.include?(e['path_id']) }.map { |e| e['line'] }
  end
end
