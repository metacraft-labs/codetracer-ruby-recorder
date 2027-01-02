# frozen_string_literal: true

# Value encoding parity between the production recorder and the test oracle.
#
# `test_tracer.rb` already records every sample program with both recorders
# and compares the traces, but it compares a compound value only in a
# simplified form ("[...]" for a Sequence, "{...}" for a Struct). A native
# encoder that reversed an Array, swapped a Hash pair or a Range's bounds,
# dropped a Struct member, or named a type after the wrong class still passes
# there. This suite records ONE program holding a local of each kind of value
# the recorder encodes and compares the WHOLE value tree of every local --
# kinds, payloads, element and field order, and type names -- between the
# pure recorder's `trace.json` and the native `.ct` decoded by the shipped
# `ct-print --full`.
#
# That is the testing protocol AGENTS.md lays down (same program through both
# recorders, `ct print`, compare), carried down to the leaves. Nothing is
# stubbed: both recorders run as real subprocesses through their CLIs.
#
# A second test pins what the production recorder does when inspecting a
# value raises: the slot stays in the trace as an explicit error value. The
# oracle has no counterpart for that path, so it is asserted directly.

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'rbconfig'
require 'tmpdir'

require_relative 'ct_print_support'
require_relative 'utf8_io'

class NativeValueEncodingTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  NATIVE_RECORDER = File.join(ROOT, 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder')
  PURE_RECORDER = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder')

  # Printed by the program as its last statement: proof it ran to completion,
  # independently of what either recorder wrote.
  COMPLETION_MARKER = 'VALUES-ENCODED'

  # One top-level local per kind of value, each holding contents that make an
  # ordering or field mix-up visible: no Array, Set or Struct here is a
  # palindrome, no Range or Time has equal halves, and the Regexp's options
  # are a non-zero Integer while its source is a String.
  #
  # `ostruct` falls back to a stand-in when the running Ruby no longer ships
  # it, the way `test/programs/more_types.rb` does; both recorders see the
  # same stand-in, so the comparison stays meaningful.
  VALUES_PROGRAM = <<~RUBY
    require 'set'
    begin
      require 'ostruct'
    rescue LoadError
      OpenStruct = Struct.new(:color, :size, keyword_init: true)
    end

    Coordinates = Struct.new(:x, :y)

    class Holder
      def initialize(count, label)
        @count = count
        @label = label
      end
    end

    int_value = 42
    negative_value = -7
    float_value = 2.5
    string_value = 'hello'
    char_value = 'x'
    symbol_value = :status
    true_value = true
    false_value = false
    nil_value = nil
    array_value = [1, 'two', :three, [4, 5]]
    hash_value = { 'name' => 'widget', count: 2 }
    range_value = (2..9)
    set_value = Set[3, 1, 2]
    time_value = Time.at(1_700_000_000, 123_456_789, :nsec).utc
    regexp_value = /ab+c/ix
    struct_value = Coordinates.new(10, 20)
    open_struct_value = OpenStruct.new(color: 'red', size: 4)
    object_value = Holder.new(3, 'held')
    proc_value = proc { 1 }
    deep_value = (1..12).reduce([0]) { |inner, level| [level, inner] }
    puts '#{COMPLETION_MARKER}'
  RUBY

  # Every local of VALUES_PROGRAM, i.e. every value kind under comparison.
  VALUE_LOCALS = %w[
    int_value negative_value float_value string_value char_value symbol_value
    true_value false_value nil_value array_value hash_value range_value
    set_value time_value regexp_value struct_value open_struct_value
    object_value proc_value deep_value
  ].freeze

  def setup
    @tmp_dirs = []
  end

  def teardown
    @tmp_dirs.each { |dir| FileUtils.remove_entry(dir) if File.directory?(dir) }
  end

  # The native recorder encodes every local exactly as the oracle does.
  def test_every_value_kind_matches_the_pure_recorder
    oracle = oracle_locals(record(PURE_RECORDER, VALUES_PROGRAM, 'pure'))
    native = native_locals(native_bundle(record(NATIVE_RECORDER, VALUES_PROGRAM, 'native')))

    # Guard against a vacuous pass: both sides must have recorded every local.
    assert_empty VALUE_LOCALS - oracle.keys, 'the oracle did not record every local'
    assert_empty VALUE_LOCALS - native.keys, 'the native recorder did not record every local'

    mismatches = VALUE_LOCALS.reject { |name| oracle.fetch(name) == native.fetch(name) }
    assert_empty mismatches, mismatches.map { |name|
      "#{name}:\n  oracle: #{oracle.fetch(name).inspect}\n  native: #{native.fetch(name).inspect}"
    }.join("\n")

    # A few anchors stated outright, so that a change which made BOTH
    # recorders lose information could not keep the comparison above green.
    assert_equal ['Composite', 'Range', [%w[Int Integer] + [2], %w[Int Integer] + [9]]],
                 native.fetch('range_value')
    assert_equal ['Composite', 'Coordinates', [%w[Int Integer] + [10], %w[Int Integer] + [20]]],
                 native.fetch('struct_value')
    assert_equal ['String', 'Symbol', 'status'], native.fetch('symbol_value')
  end

  # Inspecting a value can run arbitrary user code, and that code can raise.
  # The variable must stay in the trace as an explicit error value saying why
  # it has no value -- a dropped or half-written slot reads as a variable that
  # never existed, or as a corrupt container -- and the program and the rest
  # of the step must be unaffected.
  def test_a_value_whose_inspection_raises_is_recorded_as_an_error
    program = <<~RUBY
      class Unreadable
        def initialize
          @secret = 1
        end

        def instance_variables
          raise 'not inspectable'
        end
      end

      unreadable_value = Unreadable.new
      nested_unreadable_value = [7, Unreadable.new]
      plain_value = 5
      puts '#{COMPLETION_MARKER}'
    RUBY
    bundle = native_bundle(record(NATIVE_RECORDER, program, 'unreadable'))
    raw = last_native_values(bundle)

    %w[unreadable_value nested_unreadable_value].each do |name|
      value = raw.fetch(name) { flunk "#{name} was dropped from the trace" }
      assert_equal 'Error', value.fetch('kind'), "#{name}: #{value.inspect}"
      assert_match(/raised/, value.fetch('msg').to_s,
                   "#{name}: the error value must say why the variable has no value")
    end
    assert_equal ['Int', 'Integer', 5], canonical(raw.fetch('plain_value'), bundle.fetch('types')),
                 'a value recorded after an unreadable one in the same step was damaged'
  end

  # A method called on a named class or module records its receiver -- the
  # `self` argument of the call -- by the constant's name, as the oracle
  # does, so a reader sees `Ledger.open` called on `Ledger` rather than on an
  # address that differs from run to run.
  def test_a_named_class_or_module_receiver_is_recorded_by_its_name
    program = <<~RUBY
      class Ledger
        def self.open(name)
          name
        end
      end

      module Units
        def self.scale(value)
          value * 2
        end
      end

      Ledger.open('cash')
      Units.scale(3)
      puts '#{COMPLETION_MARKER}'
    RUBY
    methods = %w[open scale]
    oracle = oracle_receivers(record(PURE_RECORDER, program, 'receivers-pure'), methods)
    native = native_receivers(native_bundle(record(NATIVE_RECORDER, program, 'receivers-native')), methods)

    assert_equal [%w[Raw Class Ledger], %w[Raw Module Units]], oracle.values_at(*methods),
                 'the oracle no longer records a class receiver by name; revisit this test'
    assert_equal oracle, native, 'the native recorder records a class or module receiver differently'
  end

  private

  # Record `source` with `recorder_bin` and return the output directory.
  def record(recorder_bin, source, name)
    dir = Dir.mktmpdir("codetracer-values-#{name}-")
    @tmp_dirs << dir
    program = File.join(dir, 'values.rb')
    File.write(program, source)
    out_dir = File.join(dir, 'trace')
    FileUtils.mkdir_p(out_dir)

    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, recorder_bin, '--out-dir', out_dir, program)
    assert_predicate status, :success?, "#{File.basename(recorder_bin)} failed:\n#{stdout}\n#{stderr}"
    assert_includes stdout, COMPLETION_MARKER, "the traced program did not run to completion\n#{stderr}"
    out_dir
  end

  # The last value of every local in the oracle's `trace.json`, canonicalised.
  #
  # The oracle numbers types and variable names by first appearance, so a
  # `Value` event's `variable_id` indexes the `VariableName` events and a
  # value's `type_id` indexes the `Type` events.
  def oracle_locals(out_dir)
    events = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace.json')))
    type_names = events.filter_map { |event| event['Type']&.fetch('lang_type') }
    var_names = events.filter_map { |event| event['VariableName'] }
    last = {}
    events.each do |event|
      value = event['Value'] or next
      last[var_names.fetch(value.fetch('variable_id'))] = value.fetch('value')
    end
    last.transform_values { |value| canonical(value, type_names) }
  end

  # The canonical `self` argument of the first call to each method in
  # `method_names` in the oracle's `trace.json`. A method is matched on its
  # name after the `#` that qualifies it with the receiver's class; `Call`
  # events index the `Function` events with their `function_id`.
  def oracle_receivers(out_dir, method_names)
    events = JSON.parse(Utf8IO.read(File.join(out_dir, 'trace.json')))
    type_names = events.filter_map { |event| event['Type']&.fetch('lang_type') }
    var_names = events.filter_map { |event| event['VariableName'] }
    functions = events.filter_map { |event| event['Function']&.fetch('name') }
    calls = events.filter_map { |event| event['Call'] }.map do |call|
      [functions.fetch(call.fetch('function_id')),
       call.fetch('args').map { |arg| [var_names.fetch(arg.fetch('variable_id')), arg.fetch('value')] }]
    end
    first_receivers(calls, method_names, type_names)
  end

  # The canonical `self` argument of the first call to each method in
  # `method_names` in a native recording decoded by `ct-print --full`.
  def native_receivers(bundle, method_names)
    calls = bundle.fetch('events').select { |event| event['kind'] == 'call_entry' }.map do |event|
      [event.fetch('function'), event.fetch('args').map { |arg| [arg.fetch('varname'), arg.fetch('value')] }]
    end
    first_receivers(calls, method_names, bundle.fetch('types'))
  end

  # `calls` is a list of `[function name, [[arg name, value], ...]]`.
  def first_receivers(calls, method_names, type_names)
    receivers = {}
    calls.each do |function, args|
      method = function.split('#').last
      next unless method_names.include?(method) && !receivers.key?(method)

      receiver = args.to_h.fetch('self') { flunk "the call to #{function} has no self argument: #{args.inspect}" }
      receivers[method] = canonical(receiver, type_names)
    end
    assert_equal method_names.sort, receivers.keys.sort, "calls recorded: #{calls.map(&:first).inspect}"
    receivers
  end

  # The native recording in `out_dir`, decoded by `ct-print --full`.
  def native_bundle(out_dir)
    containers = Dir.glob(File.join(out_dir, '*.ct'))
    assert_equal 1, containers.length, "expected one .ct container in #{out_dir}"
    stdout, stderr, status = Utf8IO.capture3(CtPrintSupport::CT_PRINT, '--full', containers.first)
    assert_predicate status, :success?, "ct-print --full failed: #{stderr}"
    JSON.parse(stdout)
  end

  # The last value of every local in a decoded native recording, as decoded.
  def last_native_values(bundle)
    last = {}
    bundle.fetch('events').each do |event|
      next unless event['kind'] == 'step'

      event.fetch('vars').each { |var| last[var.fetch('varname')] = var.fetch('value') }
    end
    last
  end

  # The last value of every local in a decoded native recording, canonicalised.
  def native_locals(bundle)
    type_names = bundle.fetch('types')
    last_native_values(bundle).transform_values { |value| canonical(value, type_names) }
  end

  # A value tree in a recorder-neutral form: `[kind, type name, payload]`.
  #
  # Only differences of SPELLING between the two formats are folded:
  #   * a value with fields is a `Struct` (`field_values`) in the oracle, and a
  #     `Tuple` (`elements`) or a `Struct` in `ct-print`;
  #   * the oracle suffixes repeated composite type names with " (#n)" to keep
  #     its type table unique (`Pair (#0)`, `Pair (#1)`);
  #   * the oracle writes a Float's `f` as a String.
  # Everything else -- kind, payload, element and field order, type name --
  # is compared as recorded.
  def canonical(value, type_names)
    kind = value.fetch('kind')
    type = type_names.fetch(value.fetch('type_id')).to_s.sub(/ \(#\d+\)\z/, '')
    case kind
    when 'Int' then ['Int', type, value.fetch('i')]
    when 'Float' then ['Float', type, Float(value.fetch('f'))]
    when 'String' then ['String', type, value.fetch('text')]
    when 'Bool' then ['Bool', type, value.fetch('b')]
    when 'Raw' then ['Raw', type, value.fetch('r')]
    when 'None' then ['None', type]
    when 'Sequence' then ['Sequence', type, value.fetch('elements').map { |e| canonical(e, type_names) }]
    when 'Struct', 'Tuple'
      fields = value['field_values'] || value['elements'] || []
      ['Composite', type, fields.map { |e| canonical(e, type_names) }]
    when 'Error' then ['Error', type, value['msg']]
    else
      flunk "unexpected value kind #{kind.inspect}: #{value.inspect}"
    end
  end
end
