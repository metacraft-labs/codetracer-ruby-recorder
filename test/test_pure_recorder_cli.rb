# frozen_string_literal: true

# The pure recorder's command line, as its `--help` and README describe it and
# as the recorder CLI convention every CodeTracer recorder shares has it:
#
# * `CODETRACER_RUBY_RECORDER_DISABLED` set to `1` or `true` (any case, any
#   surrounding whitespace -- the native recorder parses it the same way)
#   skips recording while the program still runs with its arguments;
# * the output directory is `--out-dir`, else
#   `$CODETRACER_RUBY_RECORDER_OUT_DIR`, else the directory the recorder was
#   started in;
# * `--format` / `-f` in every spelling is refused with an explanation, and a
#   missing program is a usage error;
# * `trace_metadata.json` names the program, its arguments and the working
#   directory, and `trace_paths.json` lists the recorded paths.
#
# Every case runs the real recorder CLI on a real Ruby program in a
# subprocess and reads back the files it writes. Nothing is mocked.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'rubygems/package'
require 'tmpdir'
require_relative 'utf8_io'

class PureRecorderCliTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'bin', 'codetracer-pure-ruby-recorder')

  # The recorder's own environment variables, unset so a value exported by
  # whoever runs the suite cannot change a case's outcome.
  CLEAN_ENV = {
    'CODETRACER_RUBY_RECORDER_OUT_DIR' => nil,
    'CODETRACER_RUBY_RECORDER_DISABLED' => nil,
    'CODETRACER_RUBY_RECORDER_DEBUG' => nil
  }.freeze

  def setup
    @root = Dir.mktmpdir('ct-pure-cli-')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write_program(name, source)
    path = File.join(@root, name)
    File.write(path, source)
    path
  end

  # Run the recorder CLI with +args+ from +chdir+ (default: the scratch
  # directory) and return [stdout, stderr, status].
  def record(*args, env: {}, chdir: @root)
    Utf8IO.capture3(CLEAN_ENV.merge(env), RbConfig.ruby, RECORDER, *args, chdir: chdir)
  end

  def trace_in(dir)
    JSON.parse(Utf8IO.read(File.join(dir, 'trace.json')))
  end

  def run_ruby(script, *args)
    lib = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'lib')
    Utf8IO.capture3(CLEAN_ENV, RbConfig.ruby, '-I', lib, script, *args, chdir: @root)
  end

  def write_driver(source)
    path = File.join(@root, 'driver.rb')
    File.write(path, source)
    path
  end

  def written_output(trace)
    trace.filter_map { |event| event.dig('Event', 'content') if event.dig('Event', 'kind')&.zero? }
  end

  def test_disabled_accepts_one_or_true_in_any_case_with_surrounding_whitespace
    program = write_program('hello.rb', "puts 'hello'\n")
    ['1', 'true', 'TRUE', 'True', ' 1 ', "true\n"].each_with_index do |value, index|
      out_dir = File.join(@root, "disabled-#{index}")
      stdout, stderr, status = record('--out-dir', out_dir, program,
                                      env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => value })
      assert status.success?, "DISABLED=#{value.inspect}: #{stderr}"
      assert_equal "hello\n", stdout, "DISABLED=#{value.inspect}: the program still runs"
      refute File.exist?(File.join(out_dir, 'trace.json')), "DISABLED=#{value.inspect} must skip recording"
    end
  end

  def test_other_disabled_values_still_record
    program = write_program('hello.rb', "puts 'hello'\n")
    ['0', 'false', 'yes', ''].each_with_index do |value, index|
      out_dir = File.join(@root, "enabled-#{index}")
      stdout, stderr, status = record('--out-dir', out_dir, program,
                                      env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => value })
      assert status.success?, "DISABLED=#{value.inspect}: #{stderr}"
      assert_equal "hello\n", stdout
      assert_equal ["hello\n"], written_output(trace_in(out_dir)), "DISABLED=#{value.inspect} must record"
    end
  end

  # "The target program still runs (so callers get the same stdout / exit
  # behaviour)": that includes the arguments it is given.
  def test_disabled_mode_passes_the_program_its_arguments
    program = write_program('args.rb', "puts ARGV.inspect\n")
    plain_out, _plain_err, plain_status = Utf8IO.capture3(RbConfig.ruby, program, 'a', 'b c')
    assert plain_status.success?

    stdout, stderr, status = record('--out-dir', File.join(@root, 'out'), program, 'a', 'b c',
                                    env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' })
    assert status.success?, stderr
    assert_equal plain_out, stdout
    assert_equal %(["a", "b c"]\n), stdout
  end

  def test_out_dir_flag_overrides_the_environment_variable
    program = write_program('hello.rb', "puts 'hello'\n")
    flag_dir = File.join(@root, 'from-flag')
    env_dir = File.join(@root, 'from-env')

    _stdout, stderr, status = record('--out-dir', flag_dir, program,
                                     env: { 'CODETRACER_RUBY_RECORDER_OUT_DIR' => env_dir })
    assert status.success?, stderr
    assert File.exist?(File.join(flag_dir, 'trace.json')), '--out-dir must win over the environment variable'
    refute File.exist?(File.join(env_dir, 'trace.json')), 'nothing is written to the environment directory'
  end

  # With neither `--out-dir` nor the variable the trace goes to the directory
  # the recorder was started in, even when the program changes directory
  # while it runs.
  def test_default_out_dir_is_the_launch_directory_even_if_the_program_changes_directory
    elsewhere = File.join(@root, 'elsewhere')
    FileUtils.mkdir_p(elsewhere)
    program = write_program('chdir.rb', "Dir.chdir(#{elsewhere.inspect})\nputs Dir.pwd\n")

    stdout, stderr, status = record(program)
    assert status.success?, stderr
    assert_equal File.realpath(elsewhere), File.realpath(stdout.chomp), 'control: the program did change directory'
    assert File.exist?(File.join(@root, 'trace.json')), 'the trace belongs in the launch directory'
    refute File.exist?(File.join(elsewhere, 'trace.json')), "the program's new working directory is not the default"
  end

  # Every spelling of the format selector is refused with the explanation,
  # not with OptionParser's generic "invalid option".
  def test_every_format_flag_spelling_is_refused_with_an_explanation
    program = write_program('hello.rb', "puts 'hello'\n")
    [['--format', 'json'], ['--format=json'], ['-f', 'binary'], ['-f=binary']].each do |flag|
      out_dir = File.join(@root, 'format')
      stdout, stderr, status = record('--out-dir', out_dir, *flag, program)
      refute status.success?, "#{flag.inspect} must be refused"
      assert_includes stderr, 'the --format / -f flag is not accepted', "#{flag.inspect}: #{stderr}"
      assert_includes stderr, 'ct print', "#{flag.inspect}: the refusal names the conversion tool"
      assert_equal '', stdout, "#{flag.inspect}: the program must not run"
      refute File.exist?(File.join(out_dir, 'trace.json'))
    end
  end

  # The recorded program must see the same `$0` / `$PROGRAM_NAME` it would
  # under `ruby <program>`: the program path as given on the command line.
  # A script that guards its entry point with `$0 == __FILE__` otherwise
  # skips `main`, and an `at_exit` handler is still part of the program.
  def test_program_sees_its_own_path_in_dollar_zero_including_at_exit
    write_program('guarded.rb', <<~'RUBY')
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
    stdout, stderr, status = record('--out-dir', File.join(@root, 'dollar0'), relative)

    assert status.success?, stderr
    assert_equal relative, stdout[/DOLLAR0=(.+)/, 1],
                 'the program saw the recorder path in $0 instead of its own'
    assert_equal relative, stdout[/PROGRAM_NAME=(.+)/, 1],
                 'the program saw the recorder path in $PROGRAM_NAME instead of its own'
    assert_equal relative, stdout[/FILE=(.+)/, 1]
    assert_includes stdout, 'MAIN_RAN',
                    '`$0 == __FILE__` was false, so the program skipped its entry point'
    refute_includes stdout, 'MAIN_SKIPPED'
    assert_equal relative, stdout[/AT_EXIT_DOLLAR0=(.+)/, 1],
                 'an at_exit handler ran after $0 had been put back to the recorder path'
  end

  def test_disabled_mode_also_sets_dollar_zero_to_the_program
    write_program('guarded.rb', <<~'RUBY')
      puts "DOLLAR0=#{$0}"
      at_exit { puts "AT_EXIT_DOLLAR0=#{$0}" }
    RUBY
    stdout, stderr, status = record('guarded.rb',
                                    env: { 'CODETRACER_RUBY_RECORDER_DISABLED' => '1' })
    assert status.success?, stderr
    assert_equal "DOLLAR0=guarded.rb\nAT_EXIT_DOLLAR0=guarded.rb\n", stdout
  end

  # The refused `--format` / `-f` flag is a recorder option. After the
  # program name those tokens belong to the program, including when they
  # follow `--` (issue #109: `--` itself still stays in ARGV).
  def test_format_flag_after_the_program_is_passed_through_as_a_program_argument
    program = write_program('args.rb', "puts ARGV.inspect\n")
    [
      [program, '--format', 'json'],
      [program, '--', '--format', 'json'],
      [program, '-f', 'binary'],
      [program, '--format=json']
    ].each do |args|
      out_dir = File.join(@root, 'passthrough')
      FileUtils.rm_rf(out_dir)
      stdout, stderr, status = record('--out-dir', out_dir, *args)
      assert status.success?,
             "#{args.inspect}: --format after the program was treated as a recorder flag\n#{stderr}"
      expected = args.drop(1)
      assert_equal "#{expected.inspect}\n", stdout,
                   "#{args.inspect}: the program did not receive its arguments"
      refute_includes stderr, 'the --format / -f flag is not accepted.'
    end
  end

  def test_format_flag_before_the_program_is_still_refused_with_status_2
    program = write_program('hello.rb', "puts 'hello'\n")
    [['--format', 'json'], ['--format=json'], ['-f', 'binary'], ['-f=binary']].each do |flag|
      stdout, stderr, status = record(*flag, program)
      assert_equal 2, status.exitstatus, "#{flag.inspect} before the program must exit 2"
      assert_includes stderr, 'codetracer-pure-ruby-recorder: error: the --format / -f flag is not accepted.'
      assert_equal '', stdout, "#{flag.inspect}: the program must not run"
    end
  end

  def test_version_prints_the_repository_version
    expected = File.read(File.join(ROOT, 'version.txt')).strip
    stdout, stderr, status = record('--version')
    assert status.success?, stderr
    assert_equal "codetracer-pure-ruby-recorder #{expected}\n", stdout
    refute_includes stdout, 'unknown'
  end

  # An installed gem has no repository `version.txt` beside it, so the gem
  # itself must ship the version the CLI prints.
  def test_built_gem_ships_the_version_the_cli_prints
    expected = File.read(File.join(ROOT, 'version.txt')).strip
    gem_dir = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder')
    gem_home = File.join(@root, 'gemhome')
    FileUtils.mkdir_p(gem_home)

    Dir.chdir(gem_dir) do
      gemspec = Dir['*.gemspec'].first
      build_out, build_status = Open3.capture2e('gem', 'build', gemspec)
      assert build_status.success?, build_out
      gem_file = Dir[File.join(gem_dir, 'codetracer-pure-ruby-recorder-*.gem')].max_by { |path| File.mtime(path) }
      refute_nil gem_file, "gem build produced no .gem\n#{build_out}"

      contents = Gem::Package.new(gem_file).contents
      assert_includes contents, 'version.txt',
                      "the built gem does not ship version.txt; it contains #{contents.inspect}"
      unpacked = File.join(@root, 'unpacked-pure')
      Gem::Package.new(gem_file).extract_files(unpacked)
      assert_equal expected, File.read(File.join(unpacked, 'version.txt')).strip

      install_out, install_status = Open3.capture2e(
        { 'GEM_HOME' => gem_home, 'GEM_PATH' => gem_home },
        'gem', 'install', '--local', '--ignore-dependencies', gem_file
      )
      assert install_status.success?, install_out
    end

    env = CLEAN_ENV.merge(
      'GEM_HOME' => gem_home,
      'GEM_PATH' => gem_home,
      'PATH' => "#{File.join(gem_home, 'bin')}#{File::PATH_SEPARATOR}#{ENV['PATH']}"
    )
    stdout, stderr, status = Utf8IO.capture3(env, RbConfig.ruby, '-S',
                                             'codetracer-pure-ruby-recorder', '--version')
    assert status.success?, stderr
    assert_equal "codetracer-pure-ruby-recorder #{expected}\n", stdout
    refute_includes stdout, 'unknown'
  end

  def test_missing_program_is_a_usage_error
    [[], ['--out-dir', File.join(@root, 'out')]].each do |args|
      stdout, stderr, status = record(*args)
      refute status.success?, "#{args.inspect}: a missing program must not succeed"
      assert_match(/\Ausage: codetracer-pure-ruby-recorder /, stderr, "#{args.inspect}: usage goes to stderr")
      assert_equal '', stdout
    end
  end

  def test_metadata_names_the_program_its_arguments_and_the_working_directory
    write_program('args.rb', "puts ARGV.join(',')\n")
    out_dir = File.join(@root, 'out')

    stdout, stderr, status = record('--out-dir', out_dir, 'args.rb', '1', 'two', '3 4')
    assert status.success?, stderr
    assert_equal "1,two,3 4\n", stdout

    metadata = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace_metadata.json')))
    assert_equal 'args.rb', metadata.fetch('program')
    assert_equal ['1', 'two', '3 4'], metadata.fetch('args')
    assert_equal File.realpath(@root), File.realpath(metadata.fetch('workdir'))
  end

  # The metadata records the arguments the program was started with, not
  # what is left of ARGV after the program consumed it.
  def test_metadata_arguments_survive_a_program_that_consumes_argv
    program = write_program('consume.rb', "first = ARGV.shift\nARGV.clear\nputs first\n")
    out_dir = File.join(@root, 'out')

    stdout, stderr, status = record('--out-dir', out_dir, program, 'x', 'y')
    assert status.success?, stderr
    assert_equal "x\n", stdout
    metadata = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace_metadata.json')))
    assert_equal ['x', 'y'], metadata.fetch('args')
  end

  # An installed gem is library code, not the program: like the production
  # recorder, the pure recorder records nothing from a file under a `gems/`
  # directory, so a call into it adds no steps, paths or functions.
  def test_code_under_a_gems_directory_is_not_recorded
    lib_dir = File.join(@root, 'vendor', 'gems', 'demo-1.0', 'lib')
    FileUtils.mkdir_p(lib_dir)
    File.write(File.join(lib_dir, 'demo.rb'), "module Demo\n  def self.double(value)\n    value * 2\n  end\nend\n")
    program = write_program('uses_gem.rb', "require #{File.join(lib_dir, 'demo').inspect}\nputs Demo.double(21)\n")
    out_dir = File.join(@root, 'out')

    stdout, stderr, status = record('--out-dir', out_dir, program)
    assert status.success?, stderr
    assert_equal "42\n", stdout

    trace = trace_in(out_dir)
    paths = trace.filter_map { |event| event['Path'] }
    assert_includes paths.map { |path| File.basename(path) }, 'uses_gem.rb', 'control: the program is recorded'
    refute(paths.any? { |path| path.include?('/gems/') }, "gem code was recorded: #{paths.inspect}")
    functions = trace.filter_map { |event| event.dig('Function', 'name') }
    refute(functions.any? { |name| name.include?('double') }, "a gem method was recorded: #{functions.inspect}")
    assert_equal ["42\n"], written_output(trace)
  end

  # A library caller of `trace_ruby_file` continues after it returns, so
  # `$0` / `$PROGRAM_NAME` must be the caller's again: after a normal end,
  # after an exception the program leaves uncaught, and after the program
  # calls `exit`.
  def test_trace_ruby_file_restores_the_caller_program_name
    {
      'normal' => "puts 'ok'\n",
      'exception' => "raise 'boom'\n",
      'exit' => "exit 3\n"
    }.each do |ending, source|
      program = write_program("#{ending}.rb", source)
      driver = write_driver(<<~'RUBY')
        require 'codetracer_pure_ruby_recorder'
        program, out_dir = ARGV.shift(2)
        before = $PROGRAM_NAME.dup
        begin
          status = CodeTracer::PureRubyRecorder.trace_ruby_file(program, out_dir)
          puts "STATUS=#{status}"
        rescue SystemExit => e
          puts "SYSTEM_EXIT=#{e.status}"
        rescue RuntimeError => e
          puts "RAISED=#{e.message}"
        end
        puts "RESTORED=#{$PROGRAM_NAME == before} AFTER=#{$PROGRAM_NAME}"
      RUBY
      stdout, stderr, status = run_ruby(driver, program, File.join(@root, "restore-#{ending}"))

      assert status.success?, "#{ending}: the driver failed\n#{stderr}"
      assert_includes stdout, 'RESTORED=true',
                      "#{ending}: trace_ruby_file left the program path in $PROGRAM_NAME\n#{stdout}"
    end
  end

  # `load` accepts a Pathname, and `trace_ruby_file(Pathname.new(...), ...)`
  # worked before `$PROGRAM_NAME` was assigned. `$0` must be a String, so
  # the path is taken with `File.path`.
  def test_trace_ruby_file_accepts_a_pathname
    program = write_program('hello.rb', "puts 'hello'\n")
    driver = write_driver(<<~'RUBY')
      require 'codetracer_pure_ruby_recorder'
      require 'pathname'
      program, out_dir = ARGV.shift(2)
      status = CodeTracer::PureRubyRecorder.trace_ruby_file(Pathname.new(program), out_dir)
      puts "STATUS=#{status}"
    RUBY
    stdout, stderr, status = run_ruby(driver, program, File.join(@root, 'pathname'))

    assert status.success?, "Pathname argument raised\n#{stderr}"
    assert_equal "hello\nSTATUS=0\n", stdout
  end

  # `exit` in the recorded program still runs `at_exit`, and those handlers
  # are part of the program: they must see the program name.
  def test_cli_at_exit_sees_the_program_name_when_the_program_calls_exit
    write_program('exiting.rb', <<~'RUBY')
      at_exit { puts "AT_EXIT_DOLLAR0=#{$0}" }
      exit 3
    RUBY
    stdout, stderr, status = record('--out-dir', File.join(@root, 'exit-at-exit'), 'exiting.rb')

    assert_equal 3, status.exitstatus, stderr
    assert_equal 'exiting.rb', stdout[/AT_EXIT_DOLLAR0=(.+)/, 1],
                 'an at_exit handler saw the recorder path after the program called exit'
  end

  def test_trace_paths_lists_every_recorded_path_in_path_event_order
    write_program('helper.rb', "def helper(value)\n  value * 2\nend\n")
    program = write_program('main.rb', "require_relative 'helper'\nputs helper(21)\n")
    out_dir = File.join(@root, 'out')

    stdout, stderr, status = record('--out-dir', out_dir, program)
    assert status.success?, stderr
    assert_equal "42\n", stdout

    path_events = trace_in(out_dir).filter_map { |event| event['Path'] }
    paths = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace_paths.json')))
    assert_equal path_events, paths
    assert_includes paths.map { |path| File.basename(path) }, 'main.rb'
    assert_includes paths.map { |path| File.basename(path) }, 'helper.rb'
  end
end
