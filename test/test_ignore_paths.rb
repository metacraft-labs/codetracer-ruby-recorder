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
    stdlib_set = File.join(RbConfig::CONFIG.fetch('rubylibdir'), 'set.rb')
    recorder_rb = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer_ruby_recorder.rb')
    kernel_patches = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib/codetracer/kernel_patches.rb')
    pure_recorder = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib/codetracer_pure_ruby_recorder.rb')

    [
      { path: write_calc('calc.rb'), ignore: false, kind: :program },
      { path: write_calc('my_recorder.rb'), ignore: false, kind: :program },
      { path: write_calc(File.join('lib', 'ruby_scripts', 'app.rb')), ignore: false, kind: :program },
      { path: write_calc(File.join('gems', 'myapp', 'calc.rb')), ignore: false, kind: :program },
      { path: stdlib_set, ignore: true, kind: :stdlib },
      { path: '<internal:kernel>', ignore: true, kind: :internal },
      { path: recorder_rb, ignore: true, kind: :recorder },
      { path: kernel_patches, ignore: true, kind: :recorder },
      { path: pure_recorder, ignore: true, kind: :recorder }
    ]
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
      File.write(driver, "require 'set'\n#{CALC_SOURCE}")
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
      FileUtils.ln_sf(target, link)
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
end
