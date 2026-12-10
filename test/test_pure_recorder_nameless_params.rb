# frozen_string_literal: true

# A method parameter without a name of its own -- the destructuring
# parameter of `def swap((a, b))` -- must leave the traced program as plain
# `ruby` runs it, and the pure recorder leaves it out of the call record, as
# the production recorder does.
#
# `Method#parameters`, and `TracePoint#parameters` on a `:call` event,
# report such a parameter by its kind alone, `[:req]`
# (https://docs.ruby-lang.org/en/3.3/Method.html#method-i-parameters).
# The names it destructures into (`a`, `b`) are ordinary locals of the
# method, recorded with the variables of its first line like any other
# local. The production recorder skips a parameter that has no name when it
# builds a call record (`collect_and_register_params_streaming` in
# `gems/codetracer-ruby-recorder/ext/native_tracer/src/lib.rs`), and the
# recorder CLI convention passes the program's own exit status through
# (`test/test_pure_recorder_exit_status.rb`).
#
# The failure this guards against: the recorder called `to_sym` on the
# missing name while it recorded the call, so the first call of such a
# method raised NoMethodError from the recorder's TracePoint handler. The
# program printed nothing more and exited 1, where plain `ruby` printed its
# result and exited 0.
#
# Each case runs the real recorder CLI over a real program in a subprocess
# and compares the outcome with the same program run by plain `ruby`.
# Nothing is mocked.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'
require_relative 'utf8_io'

class PureRecorderNamelessParamsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'bin', 'codetracer-pure-ruby-recorder')

  # The recorder's own switches, cleared so the caller's environment cannot
  # change the outcome: `..._DISABLED` would skip recording, and the crash
  # with it, and `..._DEBUG` writes the recorder's log to stdout.
  RECORDER_ENV = { 'CODETRACER_RUBY_RECORDER_DISABLED' => nil, 'CODETRACER_RUBY_RECORDER_DEBUG' => nil }.freeze

  # A nameless parameter between two named ones.
  PLACE = <<~'RUBY'
    def place(label, (x, y), scale)
      "#{label}: #{x * scale},#{y * scale}"
    end

    puts place('p', [1, 2], 10)
  RUBY

  # The ways a method's parameter list holds a nameless entry. The first is
  # the program the bug was found with.
  PROGRAMS = {
    'swap' => <<~'RUBY',
      def swap((a, b))
        [b, a]
      end

      puts swap([1, 2]).inspect
    RUBY
    'place' => PLACE,
    'after_splat' => <<~'RUBY',
      def tail(*rest, (a, b))
        [rest, a, b]
      end

      puts tail(0, [1, 2]).inspect
    RUBY
    'define_method' => <<~'RUBY'
      define_method(:swap) { |(a, b)| [b, a] }

      puts swap([1, 2]).inspect
    RUBY
  }.freeze

  def setup
    @root = Dir.mktmpdir('ct-pure-nameless-')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write_program(name, source)
    path = File.join(@root, "#{name}.rb")
    File.write(path, source)
    path
  end

  def run_plain(program)
    Utf8IO.capture3(RbConfig.ruby, program)
  end

  def run_recorded(program, out_dir)
    Utf8IO.capture3(RECORDER_ENV, RbConfig.ruby, RECORDER, '--out-dir', out_dir, program)
  end

  # A recorded value without its `type_id`, which only says in which order
  # the trace met its types.
  def plain_value(value)
    value.except('type_id')
  end

  def test_a_nameless_parameter_leaves_the_program_as_plain_ruby_runs_it
    PROGRAMS.each do |name, source|
      program = write_program(name, source)
      plain_out, plain_err, plain_status = run_plain(program)
      out, err, status = run_recorded(program, File.join(@root, "out-#{name}"))

      assert_equal 0, plain_status.exitstatus, "#{name}: control: plain ruby succeeds\n#{plain_err}"
      assert_equal plain_status.exitstatus, status.exitstatus, "#{name}: recorder stderr:\n#{err}"
      assert_equal plain_out, out, "#{name}: stdout"
      assert_equal '', err, "#{name}: recorder stderr"
    end
  end

  def test_the_call_record_skips_the_nameless_parameter_and_keeps_the_named_ones
    program = write_program('place', PLACE)
    out_dir = File.join(@root, 'out')
    _out, err, status = run_recorded(program, out_dir)
    assert status.success?, "recorder stderr:\n#{err}"

    trace = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace.json')))
    names = trace.filter_map { |event| event['VariableName'] }
    functions = trace.filter_map { |event| event['Function'] }
    calls = trace.filter_map { |event| event['Call'] }
                 .select { |call| functions.fetch(call['function_id'])['name'] == 'place' }
    assert_equal 1, calls.length, 'one call of place is recorded'

    args = calls.first['args'].map { |arg| [names.fetch(arg['variable_id']), plain_value(arg['value'])] }
    assert_equal %w[self label scale], args.map(&:first)
    assert_equal [{ 'kind' => 'String', 'text' => 'p' }, { 'kind' => 'Int', 'i' => 10 }],
                 args.drop(1).map(&:last)

    # What the nameless parameter destructures into is still recorded, as
    # locals of the method.
    values = trace.filter_map do |event|
      value = event['Value']
      [names.fetch(value['variable_id']), plain_value(value['value'])] if value
    end
    assert_includes values, ['x', { 'kind' => 'Int', 'i' => 1 }]
    assert_includes values, ['y', { 'kind' => 'Int', 'i' => 2 }]
  end
end
