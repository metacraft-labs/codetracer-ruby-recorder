# frozen_string_literal: true

# Ruby Assignment events: value-origin tracking in the pure-Ruby recorder.
#
# These tests check that the pure-Ruby recorder emits `BindVariable` and
# `Assignment` events (with the right `RValue` shape) for plain
# assignments, parameter binding and block-argument binding, so a
# debugger can follow where a value came from.
#
# The production native recorder (codetracer-ruby-recorder) emits the
# same events through the trace writer's `add_event(BindVariable | Assignment)`
# API but the Nim CTFS backend currently no-ops both variants until its
# FFI grows support for them; the unit-level tests here exercise the
# pure-Ruby reference implementation, which writes JSON and is the
# cross-validation oracle the native recorder is compared against.

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'utf8_io'

class AssignmentEventsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  TMP_DIR = File.expand_path('tmp/assignment_events', __dir__)

  def setup
    FileUtils.mkdir_p(TMP_DIR)
  end

  # Run the pure-Ruby recorder against the supplied program source and
  # return the parsed trace.
  def trace_program(source, name:)
    program_path = File.join(TMP_DIR, "#{name}.rb")
    File.write(program_path, source)
    out_dir = File.join(TMP_DIR, name)
    FileUtils.rm_rf(out_dir)
    FileUtils.mkdir_p(out_dir)

    recorder = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder')
    cmd = [
      RbConfig.ruby,
      '-I', File.join(ROOT, 'gems/codetracer-pure-ruby-recorder/lib'),
      recorder,
      '-o', out_dir,
      '--',
      program_path
    ]
    stdout, stderr, status = Utf8IO.capture3(*cmd)
    raise "tracer failed (#{status}): #{stderr}\nstdout: #{stdout}" unless status.success?

    trace_path = File.join(out_dir, 'trace.json')
    JSON.parse(Utf8IO.read(trace_path))
  end

  # Walk the event stream and resolve every Assignment / BindVariable
  # back to its source name via the surrounding VariableName events.
  #
  # The pure-Ruby recorder uses a single counter for variable_ids
  # which it advances every time it sees a *fresh* name via
  # `load_variable_id`.  So we can rebuild a `var_id -> name` table
  # by counting VariableName events as we walk.
  def resolve_assignments(trace)
    var_table = []
    trace.each do |event|
      if event.key?('VariableName')
        var_table << event['VariableName']
      end
    end
    assignments = []
    trace.each do |event|
      next unless event.key?('Assignment')
      a = event['Assignment']
      target = var_table[a['to']] || "?#{a['to']}"
      rvalue = a['from']
      # Resolve the receiver id for Simple/FieldAccess/IndexAccess
      # back to a source name so the assertions stay readable.
      if rvalue.is_a?(Hash) && rvalue['kind'] == 'Simple'
        rvalue = rvalue.merge('source_name' => var_table[rvalue['data']] || "?#{rvalue['data']}")
      end
      assignments << [target, rvalue]
    end
    assignments
  end

  def bind_variable_names(trace)
    var_table = []
    binds = []
    trace.each do |event|
      if event.key?('VariableName')
        var_table << event['VariableName']
      elsif event.key?('BindVariable')
        id = event['BindVariable']['variable_id']
        binds << (var_table[id] || "?#{id}")
      end
    end
    binds
  end

  # -----------------------------------------------------------------
  # test_ruby_recorder_emits_assignment_for_local_copy
  # -----------------------------------------------------------------

  def test_ruby_recorder_emits_assignment_for_local_copy
    trace = trace_program(<<~RUBY, name: 'local_copy')
      a = 10
      b = a
      puts b
    RUBY
    assignments = resolve_assignments(trace)
    b_assign = assignments.find { |name, _| name == 'b' }
    refute_nil b_assign, "expected Assignment for `b`, got #{assignments.inspect}"

    rvalue = b_assign.last
    assert_equal 'Simple', rvalue['kind'],
                 "expected RValue::Simple for `b = a`, got #{rvalue.inspect}"
    assert_equal 'a', rvalue['source_name'],
                 "expected Simple to reference `a`, got #{rvalue.inspect}"

    binds = bind_variable_names(trace)
    assert_includes binds, 'b', "expected BindVariable for `b`, got #{binds.inspect}"
  end

  # -----------------------------------------------------------------
  # test_ruby_recorder_emits_block_arg_assignment
  # -----------------------------------------------------------------

  def test_ruby_recorder_emits_block_arg_assignment
    trace = trace_program(<<~RUBY, name: 'block_arg')
      xs = [10, 20, 30]
      xs.each do |x|
        puts x
      end
    RUBY
    assignments = resolve_assignments(trace)

    x_assigns = assignments.select { |name, _| name == 'x' }
    refute_empty x_assigns,
                 "expected at least one ParameterPass-style Assignment for `x`, got #{assignments.inspect}"

    binds = bind_variable_names(trace)
    assert_includes binds, 'x',
                    "expected BindVariable for block parameter `x`, got #{binds.inspect}"
  end

  # -----------------------------------------------------------------
  # test_origin_chain_path_a_confidence_one_ruby
  #
  # SKIP: gated on the db-backend's Path A classifier extension
  # landing.  This test asserts the
  # *recorder's* half of that contract — every link in `a -> b -> c`
  # must surface as an Assignment with RValue::Simple (or Literal for
  # the chain root).  That's necessary for Path A activation in
  # `trace_processor.rs`; the db-backend's classifier-side
  # confidence-1.0 surfacing is a follow-on in the db-backend.
  # -----------------------------------------------------------------

  def test_origin_chain_path_a_confidence_one_ruby
    trace = trace_program(<<~RUBY, name: 'chain')
      a = 10
      b = a
      c = b
      puts c
    RUBY
    assignments = resolve_assignments(trace)

    a_assign = assignments.find { |name, _| name == 'a' }
    refute_nil a_assign, "Path A: expected Assignment for `a`, got #{assignments.inspect}"
    assert_equal 'Literal', a_assign.last['kind'],
                 "Path A: chain root must be Literal, got #{a_assign.last.inspect}"

    b_assign = assignments.find { |name, _| name == 'b' }
    refute_nil b_assign, "Path A: expected Assignment for `b`, got #{assignments.inspect}"
    assert_equal 'Simple', b_assign.last['kind'],
                 "Path A: `b = a` must be Simple, got #{b_assign.last.inspect}"
    assert_equal 'a', b_assign.last['source_name'],
                 "Path A: `b` Simple receiver must be `a`, got #{b_assign.last.inspect}"

    c_assign = assignments.find { |name, _| name == 'c' }
    refute_nil c_assign, "Path A: expected Assignment for `c`, got #{assignments.inspect}"
    assert_equal 'Simple', c_assign.last['kind'],
                 "Path A: `c = b` must be Simple, got #{c_assign.last.inspect}"
    assert_equal 'b', c_assign.last['source_name'],
                 "Path A: `c` Simple receiver must be `b`, got #{c_assign.last.inspect}"
  end

  # -----------------------------------------------------------------
  # Right-hand-side shapes, as listed in the header of
  # gems/codetracer-pure-ruby-recorder/lib/codetracer/assignment_reconstructor.rb:
  # Literal, Simple (a local), IndexAccess (a local with a static integer
  # index), FieldAccess (a local's attribute), FunctionReturn (a call) and
  # Compound (the locals the expression reads, each once).
  # -----------------------------------------------------------------

  # name -> VariableId, in the order the recorder minted them.
  def variable_ids(trace)
    trace.filter_map { |event| event['VariableName'] }.each_with_index.to_h
  end

  # The RValue of the last Assignment to `name`.
  def last_rvalue(assignments, name)
    found = assignments.reverse.find { |target, _| target == name }
    refute_nil found, "expected an Assignment for `#{name}`, got #{assignments.inspect}"
    found.last
  end

  def test_literal_right_hand_sides_classify_as_literal
    trace = trace_program(<<~RUBY, name: 'literals')
      int_value = 7
      negative_value = -3
      float_value = 2.5
      double_quoted = "text"
      single_quoted = 'text'
      symbol_value = :name
      true_value = true
      false_value = false
      nil_value = 1
      nil_value = nil
      p [int_value, negative_value, float_value, double_quoted, single_quoted, symbol_value, true_value, false_value, nil_value]
    RUBY
    assignments = resolve_assignments(trace)
    %w[int_value negative_value float_value double_quoted single_quoted symbol_value
       true_value false_value nil_value].each do |name|
      assert_equal 'Literal', last_rvalue(assignments, name)['kind'],
                   "`#{name}` has a literal right-hand side, got #{last_rvalue(assignments, name).inspect}"
    end
  end

  def test_index_access_records_the_receiver_and_the_static_index
    trace = trace_program(<<~RUBY, name: 'index_access')
      items = [10, 20, 30]
      first = items[0]
      second = items[1]
      last = items[-1]
      puts first + second + last
    RUBY
    receiver = variable_ids(trace).fetch('items')
    assignments = resolve_assignments(trace)
    { 'first' => 0, 'second' => 1, 'last' => -1 }.each do |name, index|
      assert_equal({ 'kind' => 'IndexAccess', 'data' => { 'receiver' => receiver, 'index' => index } },
                   last_rvalue(assignments, name), "`#{name} = items[#{index}]`")
    end
  end

  def test_field_access_records_the_receiver_and_the_field
    trace = trace_program(<<~RUBY, name: 'field_access')
      Point = Struct.new(:x, :y)
      point = Point.new(3, 4)
      abscissa = point.x
      puts abscissa
    RUBY
    assert_equal({ 'kind' => 'FieldAccess', 'data' => { 'receiver' => variable_ids(trace).fetch('point'), 'field' => 'x' } },
                 last_rvalue(resolve_assignments(trace), 'abscissa'))
  end

  # The call key is the position of the producing call among the recorded
  # Call events (the top-level frame is call 0).
  def test_function_return_names_the_call_that_produced_the_value
    trace = trace_program(<<~RUBY, name: 'function_return')
      def triple(value)
        value * 3
      end
      tripled = triple(2)
      puts tripled
    RUBY
    functions = trace.filter_map { |event| event.dig('Function', 'name') }
    calls = trace.filter_map { |event| functions.fetch(event['Call']['function_id']) if event.key?('Call') }
    assert_equal ['<top-level>', 'triple'], calls
    assert_equal({ 'kind' => 'FunctionReturn', 'data' => { 'call_key' => calls.index('triple') } },
                 last_rvalue(resolve_assignments(trace), 'tripled'))
  end

  def test_compound_lists_each_local_on_the_right_hand_side_once
    trace = trace_program(<<~RUBY, name: 'compound')
      def bonus
        1
      end
      a = 2
      b = 3
      total = a + b + bonus
      doubled = a + a
      puts total + doubled
    RUBY
    ids = variable_ids(trace)
    assignments = resolve_assignments(trace)
    assert_equal({ 'kind' => 'Compound', 'data' => [ids.fetch('a'), ids.fetch('b')] }, last_rvalue(assignments, 'total'))
    assert_equal({ 'kind' => 'Compound', 'data' => [ids.fetch('a')] }, last_rvalue(assignments, 'doubled'))
    refute ids.key?('bonus'), 'a method called on the right-hand side is not a variable'
  end

  # `name = identifier` is Simple only when the identifier is a local; a
  # method called without parentheses reads no local at all.
  def test_simple_only_when_the_right_hand_side_is_a_local
    trace = trace_program(<<~RUBY, name: 'simple_needs_local')
      def answer
        42
      end
      source = 1
      copy = source
      result = answer
      puts copy + result
    RUBY
    assignments = resolve_assignments(trace)
    copy = last_rvalue(assignments, 'copy')
    assert_equal %w[Simple source], [copy['kind'], copy['source_name']]
    assert_equal({ 'kind' => 'Compound', 'data' => [] }, last_rvalue(assignments, 'result'))
    refute_includes variable_ids(trace).keys, 'answer'
  end

  def test_comments_and_semicolon_separated_statements_are_classified
    trace = trace_program(<<~RUBY, name: 'comments_semicolons')
      count = 5 # five
      first = 1; second = first
      puts count + second
    RUBY
    assignments = resolve_assignments(trace)
    assert_equal 'Literal', last_rvalue(assignments, 'count')['kind'], 'a trailing comment is not part of the value'
    assert_equal 'Literal', last_rvalue(assignments, 'first')['kind']
    second = last_rvalue(assignments, 'second')
    assert_equal %w[Simple first], [second['kind'], second['source_name']]
  end

  # BindVariable introduces a name once per frame; every store to it is an
  # Assignment.
  def test_bind_variable_once_per_frame_and_an_assignment_per_store
    trace = trace_program(<<~RUBY, name: 'rebinding')
      counter = 1
      counter = 2
      counter = 3
      puts counter
    RUBY
    assert_equal 1, bind_variable_names(trace).count('counter')
    assert_equal(3, resolve_assignments(trace).count { |name, _| name == 'counter' })
  end

  # Each call is a new frame, so each call binds its parameters again.
  def test_each_call_frame_binds_its_parameters
    trace = trace_program(<<~RUBY, name: 'per_call_binding')
      def twice(value)
        value * 2
      end
      puts twice(1)
      puts twice(2)
    RUBY
    assert_equal 2, bind_variable_names(trace).count('value')
    parameter_binding = { 'kind' => 'Compound', 'data' => [] }
    assert_equal(2, resolve_assignments(trace).count { |name, rvalue| name == 'value' && rvalue == parameter_binding })
  end

  # Ruby lets `_` name several parameters of one method; the frame still
  # introduces the name once.
  def test_a_parameter_name_repeated_in_one_signature_is_bound_once
    trace = trace_program(<<~RUBY, name: 'repeated_parameter')
      def pick(_, _)
        :picked
      end
      p pick(1, 2)
    RUBY
    assert_equal 1, bind_variable_names(trace).count('_')
    assert_includes resolve_assignments(trace).map(&:first), '_'
  end

  # A class body and a method called from the same nesting level are
  # different frames: the method binds its local even though the class body
  # bound a local of the same name.
  def test_a_method_binds_its_local_after_a_class_body_used_the_name
    trace = trace_program(<<~RUBY, name: 'class_body_then_method')
      class Settings
        value = 1
        copy = value
      end
      def show
        value = 2
        value + 1
      end
      puts show
    RUBY
    assert_equal 2, bind_variable_names(trace).count('value'), 'the class body and `show` each bind `value`'
  end

  # [line, event, name] for every BindVariable and Assignment, in trace
  # order. `line` is the line of the Step the event follows: the line the
  # program had reached when the recorder emitted the event.
  def bind_and_assignment_events(trace)
    names = variable_ids(trace).invert
    line = nil
    trace.filter_map do |event|
      line = event.dig('Step', 'line') if event.key?('Step')
      if event.key?('BindVariable')
        [line, 'BindVariable', names[event.dig('BindVariable', 'variable_id')]]
      elsif event.key?('Assignment')
        [line, 'Assignment', names[event.dig('Assignment', 'to')]]
      end
    end
  end

  # Class bodies never fire `:return`, so nothing drops a body's frame state
  # when it ends. A second class body at the same depth -- another class, or
  # the first one reopened -- is still a new frame: its first line binds and
  # assigns nothing, and each local is bound and assigned at the line after
  # its store, as in the first body. (Each body ends with a constant so that
  # the store before it has a line to be recorded at.)
  def test_a_second_class_body_at_the_same_depth_binds_nothing_at_its_first_line
    trace = trace_program(<<~RUBY, name: 'second_class_body')
      class First
        first_value = 1
        first_copy = first_value
        FIRST = first_copy
      end
      class Second
        second_value = 2
        second_copy = second_value
        SECOND = second_copy
      end
      class First
        reopened_value = 3
        reopened_copy = reopened_value
        REOPENED = reopened_copy
      end
      puts First::FIRST + Second::SECOND + First::REOPENED
    RUBY
    assert_equal [
      [3, 'BindVariable', 'first_value'], [3, 'Assignment', 'first_value'],
      [4, 'BindVariable', 'first_copy'], [4, 'Assignment', 'first_copy'],
      [8, 'BindVariable', 'second_value'], [8, 'Assignment', 'second_value'],
      [9, 'BindVariable', 'second_copy'], [9, 'Assignment', 'second_copy'],
      [13, 'BindVariable', 'reopened_value'], [13, 'Assignment', 'reopened_value'],
      [14, 'BindVariable', 'reopened_copy'], [14, 'Assignment', 'reopened_copy']
    ], bind_and_assignment_events(trace)
  end

  # A store is a new value in the slot; a value whose `==` raises cannot be
  # compared and is a new value when its identity changed.
  def test_a_store_is_recorded_even_when_the_values_equality_raises
    trace = trace_program(<<~RUBY, name: 'raising_equality')
      class Touchy
        def ==(other)
          raise 'not comparable'
        end
      end
      item = Touchy.new
      item = Touchy.new
      puts item.class
    RUBY
    assert_equal(2, resolve_assignments(trace).count { |name, _| name == 'item' })
  end
end
