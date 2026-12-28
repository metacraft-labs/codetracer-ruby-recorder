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
require 'open3'
require 'rbconfig'
require 'rubygems/package'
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

  # The recorded program must see the same `$0` / `$PROGRAM_NAME` it would
  # under `ruby <program>`: the program path as given on the command line.
  # A script that guards its entry point with `$0 == __FILE__` otherwise
  # skips `main`, and an `at_exit` handler is still part of the program.
  def test_program_sees_its_own_path_in_dollar_zero_including_at_exit
    program = File.join(@root, 'guarded.rb')
    File.write(program, <<~'RUBY')
      puts "DOLLAR0=#{$0}"
      puts "PROGRAM_NAME=#{$PROGRAM_NAME}"
      puts "FILE=#{__FILE__}"
      if $0 == __FILE__
        puts 'MAIN_RAN'
      else
        puts 'MAIN_SKIPPED'
      end
      at_exit { puts "AT_EXIT_DOLLAR0=#{$0}" }
    RUBY
    relative = 'guarded.rb'
    stdout, stderr, status = run_cli({}, '--out-dir', File.join(@root, 'dollar0'), relative)

    assert_predicate status, :success?, stderr
    assert_includes stdout, "DOLLAR0=#{relative}",
                    'the program saw the recorder path in $0 instead of its own'
    assert_includes stdout, "PROGRAM_NAME=#{relative}",
                    'the program saw the recorder path in $PROGRAM_NAME instead of its own'
    assert_includes stdout, "FILE=#{relative}"
    assert_includes stdout, 'MAIN_RAN',
                    '`$0 == __FILE__` was false, so the program skipped its entry point'
    refute_includes stdout, 'MAIN_SKIPPED'
    assert_includes stdout, "AT_EXIT_DOLLAR0=#{relative}",
                    'an at_exit handler ran after $0 had been put back to the recorder path'
  end

  # `$0` is the program as given: a relative path stays relative, matching
  # `ruby guarded.rb` from the same working directory.
  def test_disabled_mode_also_sets_dollar_zero_to_the_program
    program = File.join(@root, 'guarded.rb')
    File.write(program, <<~'RUBY')
      puts "DOLLAR0=#{$0}"
      at_exit { puts "AT_EXIT_DOLLAR0=#{$0}" }
    RUBY
    stdout, stderr, status = run_cli({ 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' },
                                     'guarded.rb')

    assert_predicate status, :success?, stderr
    assert_includes stdout, 'DOLLAR0=guarded.rb'
    assert_includes stdout, 'AT_EXIT_DOLLAR0=guarded.rb'
  end

  # The removed `--format` / `-f` flag is a recorder option. After the
  # program name those tokens belong to the program, including when they
  # follow `--` (issue #109: `--` itself still stays in ARGV).
  def test_format_flag_after_the_program_is_passed_through_as_a_program_argument
    [
      [@program, '--format', 'json'],
      [@program, '--', '--format', 'json'],
      [@program, '-f', 'binary'],
      [@program, '--format=json']
    ].each_with_index do |args, index|
      # A number, not the program path: an absolute Windows path contains
      # `C:`, and a colon is not allowed in a directory name.
      out_dir = File.join(@root, "passthrough-#{index}")
      stdout, stderr, status = run_cli({}, '--out-dir', out_dir, *args)

      assert_predicate status, :success?,
                       "#{args.inspect}: --format after the program was treated as a recorder flag\n#{stderr}"
      expected = args.drop(1)
      assert_includes stdout, "ARGS=#{expected.inspect}",
                      "#{args.inspect}: the program did not receive its arguments"
      refute_includes stderr, 'the --format / -f flag has been removed.'
    end
  end

  # A `--format` / `-f` before the program is still refused, with the same
  # message and status as today.
  def test_format_flag_before_the_program_is_still_refused_with_status_2
    [%w[--format json], %w[--format=json], %w[-f json], %w[-f=json]].each do |flag|
      _stdout, stderr, status = run_cli({}, *flag, @program)

      assert_equal 2, status.exitstatus, "`#{flag.join(' ')}` before the program must exit 2"
      assert_includes stderr, 'codetracer-ruby-recorder: error: the --format / -f flag has been removed.'
      assert_includes stderr, 'The recorder always writes CTFS.'
    end
  end

  # `--version` prints the repository version, not `unknown`.
  def test_version_prints_the_repository_version
    expected = File.read(File.join(ROOT, 'version.txt')).strip
    stdout, stderr, status = run_cli({}, '--version')

    assert_predicate status, :success?, stderr
    assert_equal "codetracer-ruby-recorder #{expected}\n", stdout
    refute_includes stdout, 'unknown'
  end

  # An installed gem has no repository `version.txt` beside it, so the gem
  # itself must ship the version the CLI prints.
  def test_built_gem_ships_the_version_the_cli_prints
    expected = File.read(File.join(ROOT, 'version.txt')).strip
    gem_dir = File.join(ROOT, 'gems/codetracer-ruby-recorder')
    gem_home = File.join(@root, 'gemhome')
    FileUtils.mkdir_p(gem_home)

    Dir.chdir(gem_dir) do
      gemspec = Dir['*.gemspec'].first
      build_out, build_status = Open3.capture2e('gem', 'build', gemspec)
      assert_predicate build_status, :success?, build_out
      gem_file = Dir[File.join(gem_dir, 'codetracer-ruby-recorder-*.gem')].max_by { |path| File.mtime(path) }
      refute_nil gem_file, "gem build produced no .gem\n#{build_out}"

      contents = Gem::Package.new(gem_file).contents
      assert_includes contents, 'version.txt',
                      "the built gem does not ship version.txt; it contains #{contents.inspect}"
      unpacked = File.join(@root, 'unpacked-native')
      Gem::Package.new(gem_file).extract_files(unpacked)
      assert_equal expected, File.read(File.join(unpacked, 'version.txt')).strip

      install_out, install_status = Open3.capture2e(
        { 'GEM_HOME' => gem_home, 'GEM_PATH' => gem_home },
        'gem', 'install', '--local', '--ignore-dependencies', gem_file
      )
      assert_predicate install_status, :success?, install_out
    end

    env = CLEAN_ENV.merge(
      'GEM_HOME' => gem_home,
      'GEM_PATH' => gem_home,
      'PATH' => "#{File.join(gem_home, 'bin')}#{File::PATH_SEPARATOR}#{ENV['PATH']}"
    )
    stdout, stderr, status = Utf8IO.capture3(env, RbConfig.ruby, '-S', 'codetracer-ruby-recorder', '--version')
    assert_predicate status, :success?, stderr
    assert_equal "codetracer-ruby-recorder #{expected}\n", stdout
    refute_includes stdout, 'unknown'
  end

  # A library caller of `trace_ruby_file` continues after it returns, so
  # `$0` / `$PROGRAM_NAME` must be the caller's again: after a normal end,
  # after an exception the program leaves uncaught, and after the program
  # calls `exit`. Leaving the program path in `$0` makes the rest of the
  # caller's process look like that program.
  def test_trace_ruby_file_restores_the_caller_program_name
    {
      'normal' => "puts 'ok'\n",
      'exception' => "raise 'boom'\n",
      'exit' => "exit 3\n"
    }.each do |ending, source|
      program = File.join(@root, "#{ending}.rb")
      File.write(program, source)
      driver = write_driver(<<~'RUBY')
        require 'codetracer_ruby_recorder'
        program, out_dir = ARGV.shift(2)
        before = $PROGRAM_NAME.dup
        begin
          status = CodeTracer::RubyRecorder.trace_ruby_file(program, out_dir)
          puts "STATUS=#{status}"
        rescue SystemExit => e
          puts "SYSTEM_EXIT=#{e.status}"
        rescue RuntimeError => e
          puts "RAISED=#{e.message}"
        end
        puts "RESTORED=#{$PROGRAM_NAME == before} AFTER=#{$PROGRAM_NAME}"
      RUBY
      stdout, stderr, status = run_ruby(driver, program, File.join(@root, "restore-#{ending}"))

      assert_predicate status, :success?, "#{ending}: the driver failed\n#{stderr}"
      assert_includes stdout, 'RESTORED=true',
                      "#{ending}: trace_ruby_file left the program path in $PROGRAM_NAME\n#{stdout}"
    end
  end

  # `load` accepts a Pathname, and `trace_ruby_file(Pathname.new(...), ...)`
  # worked before `$PROGRAM_NAME` was assigned. `$0` must be a String, so
  # the path is taken with `File.path`.
  def test_trace_ruby_file_accepts_a_pathname
    driver = write_driver(<<~'RUBY')
      require 'codetracer_ruby_recorder'
      require 'pathname'
      program, out_dir = ARGV.shift(2)
      status = CodeTracer::RubyRecorder.trace_ruby_file(Pathname.new(program), out_dir)
      puts "STATUS=#{status}"
    RUBY
    stdout, stderr, status = run_ruby(driver, @program, File.join(@root, 'pathname'))

    assert_predicate status, :success?, "Pathname argument raised\n#{stderr}"
    assert_includes stdout, 'ARGS=[]'
    assert_includes stdout, 'STATUS=0'
  end

  # `exit` in the recorded program still runs `at_exit`, and those handlers
  # are part of the program: they must see the program name, as they would
  # under `ruby <program>`.
  def test_cli_at_exit_sees_the_program_name_when_the_program_calls_exit
    program = File.join(@root, 'exiting.rb')
    File.write(program, <<~'RUBY')
      at_exit { puts "AT_EXIT_DOLLAR0=#{$0}" }
      exit 3
    RUBY
    stdout, stderr, status = run_cli({}, '--out-dir', File.join(@root, 'exit-at-exit'), 'exiting.rb')

    assert_equal 3, status.exitstatus, stderr
    assert_includes stdout, 'AT_EXIT_DOLLAR0=exiting.rb',
                    'an at_exit handler saw the recorder path after the program called exit'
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
