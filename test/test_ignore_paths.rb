# frozen_string_literal: true

# Both recorders decide which files belong in a recording. The decision
# used to be a substring match (`recorder.rb`, `lib/ruby`, `gems/`, ...),
# so a user's own program disappeared from the recording whenever its
# path happened to contain one of those strings: `my_recorder.rb`,
# `lib/ruby_scripts/app.rb`, or any file below a folder named `gems/`.
# Its methods and most of its steps were not recorded, and nothing said so.
#
# Left out of a recording: the recorder's own files, this Ruby's standard
# library, installed gems, gemspecs, and `<internal:` code. The user's
# program is recorded, whatever its path is.
#
# Every case runs both recorder CLIs on a real Ruby program and reads the
# traces they write. The same table of paths is applied to both.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'
require 'rubygems'

require_relative 'ct_print_support'
require_relative 'utf8_io'
require_relative 'ignore_path_cases'

class IgnorePathsTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  NATIVE_RECORDER = File.join(ROOT, 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder')
  PURE_RECORDER = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder')
  RECORDERS = {
    'pure' => PURE_RECORDER,
    'native' => NATIVE_RECORDER
  }.freeze

  CALC_SOURCE = <<~RUBY
    def add(a, b)
      a + b
    end

    puts add(1, 2)
  RUBY

  CLEAN_ENV = {
    'CODETRACER_RUBY_RECORDER_OUT_DIR' => nil,
    'CODETRACER_RUBY_RECORDER_DISABLED' => nil,
    'CODETRACER_RUBY_RECORDER_DEBUG' => nil
  }.freeze

  def setup
    @root = Dir.mktmpdir('ct-ignore-paths-')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write_calc(relative)
    path = File.join(@root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, CALC_SOURCE)
    path
  end

  def record(recorder_bin, program, out_dir, env: {}, chdir: @root)
    FileUtils.mkdir_p(out_dir)
    stdout, stderr, status = Utf8IO.capture3(
      CLEAN_ENV.merge(env),
      RbConfig.ruby, recorder_bin, '--out-dir', out_dir, program,
      chdir: chdir
    )
    assert status.success?, "#{recorder_bin} failed for #{program}: #{stderr}"
    assert_equal "3\n", stdout.lines.last.to_s, "#{recorder_bin} did not run #{program}"
    read_any_trace(out_dir)
  end

  def read_any_trace(out_dir)
    json = File.join(out_dir, 'trace.json')
    return JSON.parse(Utf8IO.read(json)) if File.exist?(json)

    ct_files = Dir.glob(File.join(out_dir, '*.ct'))
    refute_empty ct_files, "no trace written in #{out_dir}"
    ct_print_events(ct_files.first)
  end

  def function_names(trace)
    names = []
    trace.each do |event|
      if event.key?('Function')
        names << event['Function']['name']
      elsif event['type'] == 'function'
        names << event['name']
      end
    end
    names.compact.uniq
  end

  def event_path(event, paths)
    if event.key?('Step')
      paths[event['Step']['path_id']]
    elsif event['type'] == 'step'
      event['path'] || paths[event['path_id']]
    end
  end

  def step_lines_for(trace, program)
    paths = []
    lines = []
    wanted = expand_both(program)
    trace.each do |event|
      if event.key?('Path')
        paths << event['Path']
      elsif event['type'] == 'path'
        paths << (event['name'] || event['path'])
      elsif event.key?('Step') || event['type'] == 'step'
        next if event['kind'] == 'sekThreadSwitch'

        path = event_path(event, paths)
        line = event.key?('Step') ? event['Step']['line'] : event['line']
        next unless path && line

        candidates = [path.to_s]
        begin
          candidates << File.expand_path(path.to_s)
          candidates << File.expand_path(path.to_s, @root)
        rescue StandardError
          # Keep the raw TracePoint path when it is not a filesystem path.
        end
        lines << line if candidates.any? { |candidate| wanted.include?(candidate) }
      end
    end
    lines
  end

  def expand_both(path)
    expanded = File.expand_path(path)
    real = begin
      File.realpath(path)
    rescue StandardError
      expanded
    end
    [expanded, real]
  end

  def recorded_paths(trace)
    paths = []
    trace.each do |event|
      paths << event['Path'] if event.key?('Path')
      paths << (event['name'] || event['path']) if event['type'] == 'path'
      paths << event['path'] if event['type'] == 'step' && event['path']
    end
    paths.compact.uniq
  end

  def methods_and_steps(trace, program)
    [function_names(trace).sort, step_lines_for(trace, program)]
  end

  # The same small program, recorded from calc.rb, is the reference for
  # every relocated copy: same methods, same step lines.
  def reference_methods_and_steps(recorder_name, recorder_bin)
    calc = write_calc('calc.rb')
    out_dir = File.join(@root, "ref-#{recorder_name}")
    trace = record(recorder_bin, calc, out_dir)
    methods, steps = methods_and_steps(trace, calc)
    assert_includes methods, 'add', "#{recorder_name} reference recording of calc.rb is missing add: #{methods.inspect}"
    refute_empty steps, "#{recorder_name} reference recording of calc.rb has no steps"
    [methods, steps]
  end

  def test_both_gems_ship_the_same_ignore_path_rule
    native = File.read(File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer/ignore_path.rb'))
    pure = File.read(File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer/ignore_path.rb'))
    assert_equal native, pure, 'the two recorders must decide with the same ignore-path rule'
  end

  def test_user_program_is_recorded_when_its_path_contains_an_old_ignore_substring
    RECORDERS.each do |recorder_name, recorder_bin|
      expected_methods, expected_steps = reference_methods_and_steps(recorder_name, recorder_bin)

      {
        'my_recorder.rb' => 'my_recorder.rb',
        'lib/ruby_scripts/app.rb' => File.join('lib', 'ruby_scripts', 'app.rb'),
        'gems/myapp/calc.rb' => File.join('gems', 'myapp', 'calc.rb')
      }.each do |label, relative|
        program = write_calc(relative)
        out_dir = File.join(@root, "relocated-#{recorder_name}-#{label.tr('/', '-')}")
        trace = record(recorder_bin, program, out_dir)
        methods, steps = methods_and_steps(trace, program)
        assert_equal expected_methods, methods,
                     "#{recorder_name} methods for #{label} differ from calc.rb: #{methods.inspect}"
        assert_equal expected_steps, steps,
                     "#{recorder_name} steps for #{label} differ from calc.rb: #{steps.inspect}"
      end
    end
  end

  # Shared table: each row names a path and whether a recording must leave
  # that path out. User programs use the relocated calc copies; library
  # paths are observed by recording a driver that loads them.
  def ignore_path_table
    stdlib_digest = unloaded_stdlib_path('digest')
    recorder_rb = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder.rb')
    kernel_patches = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer/kernel_patches.rb')
    pure_recorder = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer_pure_ruby_recorder.rb')

    [
      { path: write_calc('calc.rb'), ignore: false, kind: :program },
      { path: write_calc('my_recorder.rb'), ignore: false, kind: :program },
      { path: write_calc(File.join('lib', 'ruby_scripts', 'app.rb')), ignore: false, kind: :program },
      { path: write_calc(File.join('gems', 'myapp', 'calc.rb')), ignore: false, kind: :program },
      { path: stdlib_digest, ignore: true, kind: :stdlib, library: 'digest' },
      { path: '<internal:kernel>', ignore: true, kind: :internal },
      { path: recorder_rb, ignore: true, kind: :recorder },
      { path: kernel_patches, ignore: true, kind: :recorder },
      { path: pure_recorder, ignore: true, kind: :recorder }
    ]
  end

  # A stdlib file neither recorder has loaded before the program starts.
  # `set` is already in `$LOADED_FEATURES` of the pure recorder
  # (`recorder.rb` requires it), so a recording that never ran `set.rb`
  # would still look as if the path had been left out.
  def unloaded_stdlib_path(library)
    feature = "#{library}.rb"
    pure_lib = File.expand_path('../lib/codetracer_pure_ruby_recorder', File.dirname(PURE_RECORDER))
    stdout, stderr, status = Utf8IO.capture3(
      RbConfig.ruby, '-e',
      "require #{pure_lib.inspect}; " \
      "print($LOADED_FEATURES.any? { |f| f.end_with?(#{feature.inspect}) } ? 'loaded' : 'unloaded')"
    )
    assert status.success?, stderr
    assert_equal 'unloaded', stdout, "#{library} is already loaded with the pure recorder"

    native_lib = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib')
    stdout, stderr, status = Utf8IO.capture3(
      RbConfig.ruby, '-e',
      "$LOAD_PATH.unshift #{native_lib.inspect}; " \
      "require 'codetracer_ruby_recorder'; " \
      "print($LOADED_FEATURES.any? { |f| f.end_with?(#{feature.inspect}) } ? 'loaded' : 'unloaded')"
    )
    assert status.success?, stderr
    assert_equal 'unloaded', stdout, "#{library} is already loaded with the native recorder"

    path = File.join(RbConfig::CONFIG.fetch('rubylibdir'), feature)
    assert File.file?(path), "stdlib #{feature} not found at #{path}"
    path
  end

  def test_both_recorders_decide_alike_on_the_same_path_table
    table = ignore_path_table
    decisions = RECORDERS.to_h do |recorder_name, recorder_bin|
      [recorder_name, table.map { |row| [row[:path], path_ignored_by?(recorder_bin, row)] }]
    end

    table.each do |row|
      RECORDERS.each_key do |recorder_name|
        ignored = decisions.fetch(recorder_name).assoc(row[:path]).last
        assert_equal row[:ignore], ignored,
                     "#{recorder_name} ignore=#{ignored} for #{row[:path]} (#{row[:kind]}), expected ignore=#{row[:ignore]}"
      end
    end

    assert_equal decisions.fetch('pure'), decisions.fetch('native'),
                 "pure and native disagree on the path table:\npure=#{decisions.fetch('pure').inspect}\nnative=#{decisions.fetch('native').inspect}"
  end

  def path_ignored_by?(recorder_bin, row)
    case row[:kind]
    when :program
      out_dir = File.join(@root, "table-#{File.basename(recorder_bin)}-#{row[:path].hash.abs}")
      trace = record(recorder_bin, row[:path], out_dir)
      methods, steps = methods_and_steps(trace, row[:path])
      !(methods.include?('add') && steps.length >= 4)
    when :stdlib
      driver = File.join(@root, "driver-stdlib-#{File.basename(recorder_bin)}.rb")
      library = row.fetch(:library)
      File.write(driver, <<~RUBY)
        abort #{library.inspect} + ' was already loaded' if $LOADED_FEATURES.any? { |f| f.end_with?(#{(library + '.rb').inspect}) }
        require #{library.inspect}
        #{CALC_SOURCE}
      RUBY
      out_dir = File.join(@root, "table-stdlib-#{File.basename(recorder_bin)}")
      trace = record(recorder_bin, driver, out_dir)
      recorded_paths(trace).none? { |path| File.expand_path(path.to_s) == File.expand_path(row[:path]) } &&
        step_lines_for(trace, row[:path]).empty?
    when :internal
      driver = File.join(@root, "driver-internal-#{File.basename(recorder_bin)}.rb")
      File.write(driver, CALC_SOURCE)
      out_dir = File.join(@root, "table-internal-#{File.basename(recorder_bin)}")
      trace = record(recorder_bin, driver, out_dir)
      recorded_paths(trace).none? { |path| path.to_s.start_with?('<internal:') }
    when :recorder
      driver = write_calc("driver-recorder-#{File.basename(recorder_bin)}.rb")
      out_dir = File.join(@root, "table-recorder-#{File.basename(recorder_bin)}-#{row[:path].hash.abs}")
      trace = record(recorder_bin, driver, out_dir)
      recorded_paths(trace).none? { |path| File.expand_path(path.to_s) == File.expand_path(row[:path]) }
    else
      flunk "unknown table kind #{row[:kind]}"
    end
  end

  def test_relative_program_path_and_symlink_are_recorded
    RECORDERS.each do |recorder_name, recorder_bin|
      expected_methods, expected_steps = reference_methods_and_steps(recorder_name, recorder_bin)

      relative = 'my_recorder.rb'
      write_calc(relative)
      out_dir = File.join(@root, "relative-#{recorder_name}")
      trace = record(recorder_bin, relative, out_dir, chdir: @root)
      methods, steps = methods_and_steps(trace, File.join(@root, relative))
      assert_equal expected_methods, methods, "#{recorder_name} relative path methods: #{methods.inspect}"
      assert_equal expected_steps, steps, "#{recorder_name} relative path steps: #{steps.inspect}"

      target = write_calc(File.join('real', 'calc.rb'))
      link = File.join(@root, 'link_recorder.rb')
      unless symlink_available?(target, link)
        skip 'creating a symlink needs a privilege this process does not have'
      end
      out_dir = File.join(@root, "symlink-#{recorder_name}")
      trace = record(recorder_bin, link, out_dir)
      # TracePoint reports the path the program was loaded as, or its real
      # location; either way the methods and steps of calc.rb must be there.
      methods = function_names(trace)
      steps = step_lines_for(trace, link) + step_lines_for(trace, target)
      assert_includes methods, 'add', "#{recorder_name} symlink recording missed add: #{methods.inspect}"
      refute_empty steps, "#{recorder_name} symlink recording has no steps"
      assert_equal expected_steps, step_lines_for(trace, target).empty? ? step_lines_for(trace, link) : step_lines_for(trace, target)
    end
  end

  def test_program_inside_a_gem_folder_is_still_recorded
    RECORDERS.each do |recorder_name, recorder_bin|
      expected_methods, expected_steps = reference_methods_and_steps(recorder_name, recorder_bin)

      gem_home = File.join(@root, "gem-home-#{recorder_name}")
      program = File.join(gem_home, 'gems', 'demo-1.0', 'lib', 'demo.rb')
      FileUtils.mkdir_p(File.dirname(program))
      File.write(program, CALC_SOURCE)

      out_dir = File.join(@root, "inside-gem-#{recorder_name}")
      env = { 'GEM_HOME' => gem_home, 'GEM_PATH' => gem_home }
      trace = record(recorder_bin, program, out_dir, env: env)
      methods, steps = methods_and_steps(trace, program)
      assert_equal expected_methods, methods,
                   "#{recorder_name} program inside a gem folder lost methods: #{methods.inspect}"
      assert_equal expected_steps, steps,
                   "#{recorder_name} program inside a gem folder lost steps: #{steps.inspect}"
    end
  end

  def symlink_available?(target, link)
    FileUtils.rm_f(link)
    File.symlink(target, link)
    true
  rescue NotImplementedError, Errno::EPERM, Errno::EACCES
    false
  end

  def test_ruby_rule_matches_the_shared_decision_table
    unless defined?(CodeTracer::IgnorePath)
      require File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer/ignore_path')
    end
    table = IgnorePathCases.load
    table[:cases].each do |row|
      ignored = CodeTracer::IgnorePath.ignore?(
        row[:path], roots: table[:roots], keep: table[:keep]
      )
      assert_equal row[:ignore], ignored,
                   "Ruby ignore?=#{ignored} for #{row[:path]}, expected ignore=#{row[:ignore]}"
    end
  end

  # The entry file of a gem is not the whole program: `bin/demo.rb` loads
  # `lib/demo.rb`. Keeping only the entry path leaves the library out,
  # because `Gem.path` / `Gem.dir` still ignore the parent gem home.
  def test_gem_program_records_library_files_beside_the_entry
    RECORDERS.each do |recorder_name, recorder_bin|
      gem_home = File.join(@root, "gem-home-lib-#{recorder_name}")
      gem_root = File.join(gem_home, 'gems', 'demo-1.0')
      lib = File.join(gem_root, 'lib', 'demo.rb')
      bin = File.join(gem_root, 'bin', 'demo.rb')
      FileUtils.mkdir_p(File.dirname(lib))
      FileUtils.mkdir_p(File.dirname(bin))
      File.write(lib, <<~RUBY)
        def helper(n)
          n + 1
        end
      RUBY
      File.write(bin, <<~RUBY)
        require #{lib.inspect}
        puts helper(2)
      RUBY

      out_dir = File.join(@root, "gem-lib-#{recorder_name}")
      FileUtils.mkdir_p(out_dir)
      stdout, stderr, status = Utf8IO.capture3(
        CLEAN_ENV.merge('GEM_HOME' => gem_home, 'GEM_PATH' => gem_home),
        RbConfig.ruby, recorder_bin, '--out-dir', out_dir, bin,
        chdir: @root
      )
      assert status.success?, "#{recorder_name} failed for gem program: #{stderr}"
      assert_equal "3\n", stdout.lines.last.to_s
      trace = read_any_trace(out_dir)
      methods = function_names(trace)
      lib_steps = step_lines_for(trace, lib)
      assert_includes methods, 'helper',
                      "#{recorder_name} recorded only the gem entry file; methods=#{methods.inspect}"
      refute_empty lib_steps,
                   "#{recorder_name} recorded no steps in #{lib}"
    end
  end

  # `require 'bundler'` succeeds without a Gemfile; the next
  # `Bundler.bundle_path` call does not. Ignore roots are refreshed when
  # recording starts, so a process that already loaded Bundler must still
  # record.
  def test_requiring_bundler_without_a_gemfile_still_records
    empty = File.join(@root, 'no-gemfile')
    FileUtils.mkdir_p(empty)
    program = File.join(empty, 'calc.rb')
    File.write(program, CALC_SOURCE)

    pure_lib = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer_pure_ruby_recorder')
    pure_out = File.join(@root, 'bundler-pure-out')
    FileUtils.mkdir_p(pure_out)
    pure_driver = File.join(empty, 'pure_driver.rb')
    File.write(pure_driver, <<~RUBY)
      require 'bundler'
      require #{pure_lib.inspect}
      recorder = CodeTracer::PureRubyRecorder.new(#{pure_out.inspect})
      recorder.trace_block { load #{program.inspect} }
      recorder.flush_trace
    RUBY
    stdout, stderr, status = Utf8IO.capture3(CLEAN_ENV, RbConfig.ruby, pure_driver, chdir: empty)
    assert status.success?, "pure recorder raised after require 'bundler' without a Gemfile: #{stderr}"
    assert_equal "3\n", stdout.lines.last.to_s
    trace = read_any_trace(pure_out)
    methods, steps = methods_and_steps(trace, program)
    assert_includes methods, 'add', "pure recorded nothing after Bundler::GemfileNotFound: #{methods.inspect}"
    refute_empty steps, 'pure wrote a trace with no steps'

    native_lib = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib')
    native_out = File.join(@root, 'bundler-native-out')
    FileUtils.mkdir_p(native_out)
    native_driver = File.join(empty, 'native_driver.rb')
    File.write(native_driver, <<~RUBY)
      require 'bundler'
      $LOAD_PATH.unshift #{native_lib.inspect}
      require 'codetracer_ruby_recorder'
      recorder = CodeTracer::RubyRecorder.new(#{native_out.inspect})
      recorder.start
      load #{program.inspect}
      recorder.stop
      recorder.instance_variable_get(:@recorder)&.flush_trace
    RUBY
    stdout, stderr, status = Utf8IO.capture3(CLEAN_ENV, RbConfig.ruby, native_driver, chdir: empty)
    assert status.success?, "native recorder raised after require 'bundler' without a Gemfile: #{stderr}"
    assert_equal "3\n", stdout.lines.last.to_s
    trace = read_any_trace(native_out)
    methods, steps = methods_and_steps(trace, program)
    assert_includes methods, 'add', "native recorded nothing after Bundler::GemfileNotFound: #{methods.inspect}"
    refute_empty steps, 'native wrote a trace with no steps'
  end

  def test_ignore_folder_skips_everything_below_it
    helpers = File.join(@root, 'helpers')
    FileUtils.mkdir_p(helpers)
    helper = File.join(helpers, 'util.rb')
    File.write(helper, <<~RUBY)
      def ignored_helper
        41
      end
    RUBY
    program = File.join(@root, 'uses_helpers.rb')
    File.write(program, <<~RUBY)
      require #{helper.inspect}
      puts ignored_helper + 1
    RUBY

    lib = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer_pure_ruby_recorder')
    out_dir = File.join(@root, 'ignore-folder-out')
    script = File.join(@root, 'ignore_folder_driver.rb')
    File.write(script, <<~RUBY)
      require #{lib.inspect}
      recorder = CodeTracer::PureRubyRecorder.new(#{out_dir.inspect})
      recorder.ignore('helpers/')
      recorder.trace_block do
        load #{program.inspect}
      end
      recorder.flush_trace
    RUBY
    stdout, stderr, status = Utf8IO.capture3(
      CLEAN_ENV, RbConfig.ruby, script, chdir: @root
    )
    assert status.success?, "ignore('helpers/') driver failed: #{stderr}"
    assert_equal "42\n", stdout.lines.last.to_s
    trace = read_any_trace(out_dir)
    helper_steps = step_lines_for(trace, helper)
    helper_paths = recorded_paths(trace).select { |path| path.to_s.include?('helpers/') }
    assert_empty helper_steps,
                 "ignore('helpers/') still recorded steps in #{helper}: #{helper_steps.inspect}"
    assert_empty helper_paths,
                 "ignore('helpers/') still recorded helper paths: #{helper_paths.inspect}"
    methods = function_names(trace)
    refute_includes methods, 'ignored_helper',
                    "ignore('helpers/') still recorded ignored_helper: #{methods.inspect}"
  end
end

