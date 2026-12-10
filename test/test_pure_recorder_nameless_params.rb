# frozen_string_literal: true

# A method parameter without a name -- the destructuring parameter of
# `def swap((a, b))`, or the `**nil` of `def m(a, **nil)` -- must leave the
# traced program as plain `ruby` runs it, and the pure recorder leaves it
# out of the call record, as the production recorder does.
#
# `Method#parameters`, and `TracePoint#parameters` on a `:call` event,
# report such a parameter by its kind alone: `[:req]` for a destructuring
# parameter, `[:nokey]` for `**nil`. CRuby adds a name to an entry only
# when the parameter has one (`rb_iseq_parameters`,
# https://github.com/ruby/ruby/blob/v3_3_6/iseq.c#L3314-L3415). The names a
# destructuring parameter binds (`a`, `b`) are ordinary locals of the
# method, recorded at the first line of its body like any other local. The
# production recorder skips a parameter that has no name when it builds a
# call record (`collect_and_register_params_streaming` in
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

  # Programs that each call one method whose parameter list holds a nameless
  # entry, with the name of that method and the argument names its call
  # record holds: `self`, then the named parameters. The first is the
  # program the bug was found with.
  PROGRAMS = {
    'swap' => [<<~'RUBY', 'swap', %w[self]],
      def swap((a, b))
        [b, a]
      end

      puts swap([1, 2]).inspect
    RUBY
    'place' => [PLACE, 'place', %w[self label scale]],
    'after_splat' => [<<~'RUBY', 'tail', %w[self rest]],
      def tail(*rest, (a, b))
        [rest, a, b]
      end

      puts tail(0, [1, 2]).inspect
    RUBY
    'define_method' => [<<~'RUBY', 'swap', %w[self]],
      define_method(:swap) { |(a, b)| [b, a] }

      puts swap([1, 2]).inspect
    RUBY
    'no_keywords' => [<<~'RUBY', 'only_positional', %w[self a]]
      def only_positional(a, **nil)
        a
      end

      puts only_positional(1)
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

  def read_trace(out_dir)
    JSON.parse(Utf8IO.read(File.join(out_dir, 'trace.json')))
  end

  # Variable names by `variable_id`: the order of the VariableName events.
  def variable_names(trace)
    trace.filter_map { |event| event['VariableName'] }
  end

  # A recorded value without its `type_id`, which only says in which order
  # the trace met its types.
  def plain_value(value)
    value.except('type_id')
  end

  # [name, value] for each argument of the one recorded call of +function+.
  def call_args(trace, function)
    names = variable_names(trace)
    functions = trace.filter_map { |event| event['Function'] }
    calls = trace.filter_map { |event| event['Call'] }
                 .select { |call| functions.fetch(call['function_id'])['name'] == function }
    assert_equal 1, calls.length, "one call of #{function} is recorded"
    calls.first['args'].map { |arg| [names.fetch(arg['variable_id']), plain_value(arg['value'])] }
  end

  def test_a_nameless_parameter_leaves_the_program_as_plain_ruby_runs_it
    PROGRAMS.each do |name, (source, function, arg_names)|
      program = write_program(name, source)
      plain_out, plain_err, plain_status = run_plain(program)
      out_dir = File.join(@root, "out-#{name}")
      out, err, status = run_recorded(program, out_dir)

      assert_equal 0, plain_status.exitstatus, "#{name}: control: plain ruby succeeds\n#{plain_err}"
      assert_equal plain_status.exitstatus, status.exitstatus, "#{name}: recorder stderr:\n#{err}"
      assert_equal plain_out, out, "#{name}: stdout"
      assert_equal '', err, "#{name}: recorder stderr"
      # The call is in the trace, so the recorder did meet the nameless
      # parameter, and its record holds the named parameters only.
      assert_equal arg_names, call_args(read_trace(out_dir), function).map(&:first), "#{name}: call record"
    end
  end

  def test_the_named_parameters_keep_their_values_and_the_destructured_locals_are_recorded
    program = write_program('place', PLACE)
    out_dir = File.join(@root, 'out')
    _out, err, status = run_recorded(program, out_dir)
    assert status.success?, "recorder stderr:\n#{err}"

    trace = read_trace(out_dir)
    assert_equal [['label', { 'kind' => 'String', 'text' => 'p' }], ['scale', { 'kind' => 'Int', 'i' => 10 }]],
                 call_args(trace, 'place').drop(1)

    # What the nameless parameter destructures into is still recorded, as
    # locals of the method.
    names = variable_names(trace)
    values = trace.filter_map do |event|
      value = event['Value']
      [names.fetch(value['variable_id']), plain_value(value['value'])] if value
    end
    assert_includes values, ['x', { 'kind' => 'Int', 'i' => 1 }]
    assert_includes values, ['y', { 'kind' => 'Int', 'i' => 2 }]
  end
end
