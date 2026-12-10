# frozen_string_literal: true

# How the pure recorder -- the canonical specification of the recorded shape
# (see gems/codetracer-pure-ruby-recorder/README.md) -- encodes values at the
# edges the fixtures in test/fixtures do not reach:
#
# * an Array, Hash or Set of up to MAX_COUNT (5000) elements is expanded; a
#   larger one is recorded as the `not supported` Error value;
# * a value is expanded at most ten levels deep, the eleventh is None;
# * a self-referencing Array, Struct or object is therefore recorded to that
#   depth instead of recursing without end;
# * an argument a binding cannot read -- Ruby names anonymous parameters
#   `*`, `**` and `&` -- is recorded as None and the call is still recorded.
#
# Each case records a real program with the real recorder CLI in a
# subprocess and decodes the values from the `trace.json` it writes.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'timeout'
require 'tmpdir'
require_relative 'utf8_io'

class PureRecorderValuesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems', 'codetracer-pure-ruby-recorder', 'bin', 'codetracer-pure-ruby-recorder')
  MAX_COUNT = 5000
  MAX_DEPTH = 10

  # Generous for a few hundred thousand recorded values.
  DEADLINE_SECONDS = 120

  def setup
    @root = Dir.mktmpdir('ct-pure-values-')
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  # Record +source+ and return [stdout, trace].
  def record(source)
    program = File.join(@root, 'program.rb')
    File.write(program, source)
    out_dir = File.join(@root, 'out')
    out_path = File.join(@root, 'stdout.txt')
    err_path = File.join(@root, 'stderr.txt')
    pid = Process.spawn({ 'CODETRACER_RUBY_RECORDER_DISABLED' => nil }, RbConfig.ruby, RECORDER,
                        '--out-dir', out_dir, program, out: out_path, err: err_path)
    begin
      Timeout.timeout(DEADLINE_SECONDS) { Process.wait(pid) }
    rescue Timeout::Error
      Process.kill('KILL', pid)
      Process.wait(pid)
      flunk "recording did not finish within #{DEADLINE_SECONDS}s"
    end
    assert $?.success?, "recording failed: #{Utf8IO.read(err_path)}"
    [Utf8IO.read(out_path), JSON.parse(Utf8IO.read(File.join(out_dir, 'trace.json')))]
  end

  # The last value recorded for the local +name+, with the type it names.
  def last_value(trace, name)
    names = []
    types = []
    found = nil
    trace.each do |event|
      names << event['VariableName'] if event.key?('VariableName')
      types << event['Type'] if event.key?('Type')
      if event.key?('Value') && names[event['Value']['variable_id']] == name
        found = event['Value']['value']
      end
    end
    refute_nil found, "no value recorded for #{name}"
    [found, types]
  end

  # The kinds met walking +value+ through its first element / field.
  def nesting(value)
    kinds = []
    while value
      kinds << value['kind']
      value = (value['elements'] || value['field_values'] || []).first
    end
    kinds
  end

  def test_collections_up_to_max_count_are_expanded_and_larger_ones_are_not
    # Each pair lives in its own method so the large values are recorded on
    # a couple of lines only; no Ruby block runs while they are live.
    stdout, trace = record(<<~RUBY)
      def arrays
        array_at_limit = Array.new(#{MAX_COUNT}, 1)
        array_over_limit = Array.new(#{MAX_COUNT + 1}, 1)
        [array_at_limit.size, array_over_limit.size]
      end

      def hashes
        hash_at_limit = (1..#{MAX_COUNT}).zip(1..#{MAX_COUNT}).to_h
        hash_over_limit = (1..#{MAX_COUNT + 1}).zip(1..#{MAX_COUNT + 1}).to_h
        [hash_at_limit.size, hash_over_limit.size]
      end

      def sets
        set_at_limit = Set.new(1..#{MAX_COUNT})
        set_over_limit = Set.new(1..#{MAX_COUNT + 1})
        [set_at_limit.size, set_over_limit.size]
      end

      p arrays + hashes + sets
    RUBY
    assert_equal "#{[MAX_COUNT, MAX_COUNT + 1] * 3}\n", stdout

    { 'array' => 'Array', 'hash' => 'Hash', 'set' => 'Set' }.each do |prefix, lang_type|
      at_limit, types = last_value(trace, "#{prefix}_at_limit")
      assert_equal 'Sequence', at_limit['kind'], "#{prefix}: #{MAX_COUNT} elements are expanded"
      assert_equal MAX_COUNT, at_limit['elements'].length
      assert_equal lang_type, types.fetch(at_limit['type_id'])['lang_type']

      over_limit, = last_value(trace, "#{prefix}_over_limit")
      assert_equal 'Error', over_limit['kind'], "#{prefix}: #{MAX_COUNT + 1} elements are not expanded"
      assert_equal 'not supported', over_limit['msg']
    end
  end

  def test_values_nested_deeper_than_the_limit_are_cut_off
    nested = "#{'[' * (MAX_DEPTH + 2)}1#{']' * (MAX_DEPTH + 2)}"
    stdout, trace = record("deep = #{nested}\nputs deep.flatten.first\n")
    assert_equal "1\n", stdout

    deep, = last_value(trace, 'deep')
    assert_equal ['Sequence'] * MAX_DEPTH + ['None'], nesting(deep)
  end

  def test_self_referencing_values_are_recorded_to_the_depth_limit
    stdout, trace = record(<<~RUBY)
      Node = Struct.new(:next_node)
      class Link
        attr_accessor :to
      end
      cycle = []
      cycle << cycle
      node = Node.new
      node.next_node = node
      link = Link.new
      link.to = link
      p [cycle.equal?(cycle.first), node.equal?(node.next_node), link.equal?(link.to)]
    RUBY
    assert_equal "[true, true, true]\n", stdout

    { 'cycle' => 'Sequence', 'node' => 'Struct', 'link' => 'Struct' }.each do |name, kind|
      value, = last_value(trace, name)
      assert_equal [kind] * MAX_DEPTH + ['None'], nesting(value), "#{name} is cut off at the depth limit"
    end
  end

  # An object is recorded as a Struct whose fields are its instance
  # variables, named without the `@` sigil. (The fixtures' objects all run a
  # Ruby `initialize`, which records the class as a Raw receiver first, so
  # they never reach the field names.)
  def test_object_fields_are_named_after_their_instance_variables
    stdout, trace = record(<<~RUBY)
      class Duo
        attr_accessor :left, :right
      end
      duo = Duo.new
      duo.left = 1
      duo.right = 'two'
      p [duo.left, duo.right]
    RUBY
    assert_equal %([1, "two"]\n), stdout

    duo, types = last_value(trace, 'duo')
    assert_equal 'Struct', duo['kind']
    fields = types.fetch(duo['type_id'])['specific_info']['fields']
    assert_equal(%w[left right], fields.map { |field| field['name'] })
    assert_equal([1, 'two'], duo['field_values'].map { |field| field['i'] || field['text'] })
  end

  # A Time is recorded as its epoch seconds and nanoseconds and a Regexp as
  # its source and option bits; the fixtures only hold `Time.at(0)` and an
  # option-less `/ab/`, where a dropped field reads the same.
  def test_time_and_regexp_values_keep_every_field
    stdout, trace = record(<<~RUBY)
      moment = Time.at(1, 500, :nsec)
      pattern = /ab/ix
      p [moment.to_i, moment.nsec, pattern.source, pattern.options]
    RUBY
    assert_equal %([1, 500, "ab", 3]\n), stdout

    moment, = last_value(trace, 'moment')
    assert_equal([1, 500], moment['field_values'].map { |field| field['i'] })
    pattern, = last_value(trace, 'pattern')
    source, options = pattern['field_values']
    assert_equal ['ab', Regexp::IGNORECASE | Regexp::EXTENDED], [source['text'], options['i']]
  end

  def test_anonymous_parameters_are_recorded_as_none
    stdout, trace = record(<<~RUBY)
      def forward(*, **, &)
        :forwarded
      end
      p forward(1, key: 2) { 3 }
    RUBY
    assert_equal ":forwarded\n", stdout

    names = trace.filter_map { |event| event['VariableName'] }
    functions = trace.filter_map { |event| event.dig('Function', 'name') }
    call = trace.find { |event| event.key?('Call') && functions.fetch(event['Call']['function_id']) == 'forward' }
    refute_nil call, 'the call to `forward` is recorded'
    arguments = call['Call']['args'].to_h { |arg| [names.fetch(arg['variable_id']), arg['value']['kind']] }
    assert_equal({ 'self' => 'Raw', '*' => 'None', '**' => 'None', '&' => 'None' }, arguments)
  end
end
