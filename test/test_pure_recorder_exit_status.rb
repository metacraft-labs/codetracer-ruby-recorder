# frozen_string_literal: true

# The pure recorder's exit status follows the recorder CLI convention every
# CodeTracer recorder shares:
# 0 only when the recording completed, the target program's own status
# passed through, and exit 1 for a recorder error. Each case runs a real
# Ruby subprocess under the real recorder CLI and, where the outcome
# belongs to the program, compares it with the same program run by plain
# `ruby`. Nothing is mocked.
#
# The failure this guards against: the recorder used to `rescue Exception`
# around `Kernel.load(program)` and discard what it caught, so an uncaught
# exception, an `exit N`, and an error inside the recorder's own TracePoint
# handlers all ended in exit 0 with a truncated trace and nothing on
# stderr. The recorder is a test oracle, and an oracle that hides an error
# that way compares as a shorter but valid reference.
require 'minitest/autorun'
require 'open3'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'

class PureRecorderExitStatusTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'bin', 'codetracer-pure-ruby-recorder')

  def setup
    @root = Dir.mktmpdir('ct-pure-exit-')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write_program(name, source)
    path = File.join(@root, name)
    File.write(path, source)
    path
  end

  def run_plain(program)
    Open3.capture3(RbConfig.ruby, program)
  end

  def run_recorded(program, out_dir = File.join(@root, 'out'))
    Open3.capture3(RbConfig.ruby, RECORDER, '--out-dir', out_dir, program)
  end

  def trace_events(out_dir = File.join(@root, 'out'))
    JSON.parse(File.read(File.join(out_dir, 'trace.json')))
  end

  def io_contents(events)
    events.filter_map { |e| e['Event'] && e['Event']['kind'].zero? ? e['Event']['content'] : nil }
  end

  def test_uncaught_exception_propagates_as_without_the_recorder
    program = write_program('raise.rb', <<~RUBY)
      puts 'before'
      raise ArgumentError, 'traced-program-boom'
    RUBY
    plain_out, plain_err, plain_status = run_plain(program)
    out, err, status = run_recorded(program)

    assert_equal 1, plain_status.exitstatus, 'control: plain ruby exits 1 on an uncaught exception'
    assert_equal plain_status.exitstatus, status.exitstatus, "recorder stderr:\n#{err}"
    assert_equal plain_out, out
    assert_includes plain_err, 'traced-program-boom (ArgumentError)'
    assert_includes err, 'traced-program-boom (ArgumentError)'
    # The trace recorded up to the exception is still written.
    assert_equal ["before\n"], io_contents(trace_events)
  end

  def test_exit_status_passes_through
    program = write_program('exit3.rb', <<~RUBY)
      puts 'leaving'
      exit 3
    RUBY
    plain_out, _plain_err, plain_status = run_plain(program)
    out, err, status = run_recorded(program)

    assert_equal 3, plain_status.exitstatus
    assert_equal 3, status.exitstatus, "recorder stderr:\n#{err}"
    assert_equal plain_out, out
    assert_equal '', err
    assert_equal ["leaving\n"], io_contents(trace_events)
  end

  def test_explicit_exit_zero_and_normal_completion_exit_zero
    explicit = write_program('exit0.rb', "puts 'a'\nexit\nputs 'unreached'\n")
    normal = write_program('normal.rb', "puts 'b'\n")

    [[explicit, "a\n"], [normal, "b\n"]].each do |program, expected|
      out_dir = File.join(@root, "out-#{File.basename(program, '.rb')}")
      out, err, status = run_recorded(program, out_dir)
      assert_equal 0, status.exitstatus, "#{program}: recorder stderr:\n#{err}"
      assert_equal expected, out
      assert_equal [expected], io_contents(trace_events(out_dir))
    end
  end

  # A program's own class names never fail the recording. The recorder names
  # the n-th Struct type it registers for class `Point` "Point (#n)", and
  # records a method's receiver as a Raw value whose type is named after the
  # receiver's class. `Module#set_temporary_name` (Ruby 3.3+,
  # https://docs.ruby-lang.org/en/3.4/Module.html#method-i-set_temporary_name)
  # accepts any name that is not a constant path, so an anonymous class can
  # be called "Point (#0)": calling its method registers that type name
  # before the first Point struct is recorded. The program must still end as
  # under plain `ruby`, and the struct must still get a Struct type of its
  # own -- one type per name, so no value is read with another's type.
  def test_class_temporarily_named_like_a_struct_type_runs_as_without_the_recorder
    program = write_program('temporary_name.rb', <<~RUBY)
      Point = Struct.new(:x, :y)
      tagged = Class.new do
        def touch
          :touched
        end
      end
      tagged.set_temporary_name('Point (#0)')
      tagged.new.touch
      point = Point.new(1, 2)
      puts point.x + point.y
    RUBY
    plain_out, plain_err, plain_status = run_plain(program)
    assert_equal [0, "3\n", ''], [plain_status.exitstatus, plain_out, plain_err], 'control: the program alone'

    out, err, status = run_recorded(program)
    assert_equal plain_status.exitstatus, status.exitstatus, "recorder stderr:\n#{err}"
    assert_equal plain_out, out
    assert_equal plain_err, err
    events = trace_events
    assert_equal [plain_out], io_contents(events)

    types = events.filter_map { |e| e['Type'] }
    names = events.filter_map { |e| e['VariableName'] }
    functions = events.filter_map { |e| e.dig('Function', 'name') }
    lang_types = types.map { |type| type['lang_type'] }
    assert_equal lang_types.uniq, lang_types, 'each type name is registered once'

    touch = events.find { |e| e.key?('Call') && functions.fetch(e['Call']['function_id']) == 'Point (#0)#touch' }
    refute_nil touch, 'the call to `touch` is recorded'
    receiver = touch['Call']['args'].find { |arg| names.fetch(arg['variable_id']) == 'self' }.fetch('value')
    assert_equal ['Raw', 'Point (#0)'], [receiver['kind'], types.fetch(receiver['type_id'])['lang_type']],
                 'the receiver takes the name first'

    point = events.reverse_each.find { |e| e.key?('Value') && names.fetch(e['Value']['variable_id']) == 'point' }
    refute_nil point, 'a value is recorded for `point`'
    value = point.dig('Value', 'value')
    point_type = types.fetch(value['type_id'])
    assert_equal ['Struct', 'Struct'], [value['kind'], point_type.dig('specific_info', 'kind')], point_type.inspect
    assert_equal(%w[x y], point_type.dig('specific_info', 'fields').map { |field| field['name'] })
    assert_equal([1, 2], value['field_values'].map { |field| field['i'] })
  end

  # An error raised inside the recorder's own TracePoint handler. The
  # program replaces `String#end_with?`, which it never calls itself; the
  # recorder's `tracks_call?` calls it on the next line event and raises
  # from the recorder's frames. That must surface as a non-zero exit with
  # the error and a recorder frame on stderr.
  def test_internal_recorder_error_exits_non_zero_with_the_error_on_stderr
    program = write_program('poison.rb', <<~RUBY)
      puts 'before'
      class String
        def end_with?(*)
          raise 'recorder-internal-control'
        end
      end
      puts 'after'
    RUBY
    _plain_out, _plain_err, plain_status = run_plain(program)
    assert_equal 0, plain_status.exitstatus, 'control: the program succeeds without the recorder'

    _out, err, status = run_recorded(program)
    assert_equal 1, status.exitstatus, 'an internal recorder error is exit 1, never 0'
    assert_includes err, 'recorder-internal-control'
    assert_match(/codetracer_pure_ruby_recorder\.rb:\d+:in .*tracks_call\?/, err)
  end

  # Writing the trace is the recorder's job; when it fails the recorder
  # exits 1 whatever the program's status was ("regardless of the
  # target program's exit code", as the convention puts it).
  def test_trace_write_failure_exits_one_even_when_the_program_exits_non_zero
    program = write_program('exit3.rb', "exit 3\n")
    blocker = File.join(@root, 'not-a-directory')
    File.write(blocker, '')

    _out, err, status = run_recorded(program, File.join(blocker, 'out'))
    assert_equal 1, status.exitstatus, "recorder stderr:\n#{err}"
    assert_match(/Errno::EEXIST|Errno::ENOTDIR/, err)
  end
end
