# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'rbconfig'

require_relative 'ct_print_support'
require_relative 'utf8_io'

# A callee's definition-line step belongs to the CALLEE's frame.
#
# A CodeTracer trace stores calls in their own stream, and a call record's
# `entry_step` is the first step written AFTER the call was registered: the
# step written just before it belongs to the caller. MRI fires `:call` on the
# method's `def` line, and both recorders turn that into one Step at the `def`
# line. If that Step is written before the Call, it is recorded as a CALLER
# step, one frame too shallow, and a debugger's Step Over from the call site
# stops on the callee's `def` line instead of on the caller's next line;
# Reverse Step Over from the caller's next line stops there too. The callee's
# parameters, registered as values of that same step, would also be shown as
# the caller's locals.
#
# The fixture comparison in `test_tracer.rb` cannot see this: it compares the
# sequence of step LINES, which is the same in both orders. This suite checks
# the frame each `def`-line step is attributed to, in both recorders:
#
# * production recorder: `ct-print --json-events` emits each call record
#   immediately before the step at its `entry_step`, with the call's `depth`.
#   Every call below the top level must enter on the callee's `def` line.
# * pure-Ruby oracle: in its JSON event stream every `Call` must be followed
#   by its `def`-line `Step`, never preceded by it.
#
# No mocks: both recorders run the real program, and the production
# recording is decoded by the real `ct-print`.
class CallEntryFrameAttributionTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  TMP_DIR = File.expand_path('tmp/call_entry_frame_attribution', __dir__)
  PROGRAM = 'nested_calls.rb'
  PURE = 'gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder'
  NATIVE = 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder'

  # The program has outer -> middle -> inner, recursive factorial and mutual
  # recursion, so a check that ran on fewer callee frames than this did not
  # exercise nesting or recursion at all.
  MIN_CALLEE_FRAMES = 3

  def record(script, name)
    out_dir = File.join(TMP_DIR, name)
    FileUtils.rm_rf(out_dir)
    FileUtils.mkdir_p(out_dir)
    Dir.chdir(ROOT) do
      _stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, script, '--out-dir', out_dir,
                                                File.join('test', 'programs', PROGRAM))
      assert status.success?, "#{name} recorder failed: #{stderr}"
    end
    out_dir
  end

  def pure_events
    @pure_events ||= JSON.parse(Utf8IO.read(File.join(record(PURE, 'pure'), 'trace.json')))
  end

  def native_events
    @native_events ||= begin
      ct_files = Dir.glob(File.join(record(NATIVE, 'native'), '*.ct'))
      assert_equal 1, ct_files.size, 'production recorder must write exactly one .ct container'
      assert File.executable?(CT_PRINT), "ct-print not found at #{CT_PRINT}; it is required, not optional"
      ct_print_events(ct_files.first)
    end
  end

  # Function name -> `def` line, from the pure oracle's Function declarations
  # (exactly compared against its fixture by `test_tracer.rb`).
  def def_lines
    pure_events.each_with_object({}) do |event, lines|
      fn = event['Function']
      lines[fn['name']] = fn['line'] if fn
    end
  end

  # --- the rule: one predicate per event shape, used by the checks AND by
  # --- their negative controls, so the control cannot agree with itself.

  # Pure-oracle events: [violations, callee frames checked]. Every Call except
  # the `<top-level>` one must be followed by a Step at its function's `def`
  # line before any other Step.
  def pure_violations(events)
    functions = events.filter_map { |e| e['Function'] }
    violations = []
    checked = 0
    events.each_with_index do |event, index|
      call = event['Call']
      next unless call

      function = functions.fetch(call['function_id'])
      next if function['name'] == '<top-level>'

      checked += 1
      next_step = events[(index + 1)..].find { |e| e.key?('Step') }&.fetch('Step')
      next if next_step && next_step['line'] == function['line']

      violations << "#{function['name']}: first step after its Call is line " \
                    "#{next_step&.fetch('line').inspect}, not its def line #{function['line']}"
    end
    [violations, checked]
  end

  # `ct-print --json-events` events: [violations, callee frames checked].
  # The step emitted right after each call record (its `entry_step`) must be
  # on the callee's `def` line, and every such call must be below the top.
  def native_violations(events, def_line_for)
    violations = []
    checked = 0
    events.each_with_index do |event, index|
      next unless event['type'] == 'call' && event['depth'].to_i >= 1

      name = event['function']
      def_line = def_line_for[name]
      next unless def_line # `<top-level>`-like synthetic frames have no def line

      checked += 1
      entry = events[(index + 1)..].find { |e| e['type'] == 'step' }
      unless entry && entry['step_index'].to_i == event['entry_step'].to_i
        violations << "#{name}: no step event at its entry_step #{event['entry_step']}"
        next
      end
      next if entry['line'] == def_line

      violations << "#{name} (depth #{event['depth']}): entry step is line #{entry['line']}, " \
                    "not its def line #{def_line} - the def-line step was recorded in the caller's frame"
    end
    [violations, checked]
  end

  # --- checks

  def test_pure_oracle_attributes_the_def_line_step_to_the_callee
    violations, checked = pure_violations(pure_events)
    assert_operator checked, :>=, MIN_CALLEE_FRAMES, 'vacuity guard: too few callee frames checked'
    assert_empty violations
  end

  def test_production_recorder_attributes_the_def_line_step_to_the_callee
    violations, checked = native_violations(native_events, def_lines)
    assert_operator checked, :>=, MIN_CALLEE_FRAMES, 'vacuity guard: too few callee frames checked'
    depths = native_events.select { |e| e['type'] == 'call' }.map { |e| e['depth'].to_i }
    assert_operator depths.max, :>=, 3, 'vacuity guard: the outer -> middle -> inner chain must reach depth 3'
    assert_empty violations
  end

  # --- negative controls: the defect's own event order, built from the real
  # --- recordings, must be rejected by the same predicates.

  # Move every callee's def-line Step back in front of its Call (the pre-fix
  # pure-recorder order).
  def with_step_before_call(events)
    out = events.dup
    out.each_index.select { |i| out[i].key?('Call') }.reverse_each do |i|
      j = ((i + 1)...out.size).find { |k| out[k].key?('Step') }
      next unless j

      step = out.delete_at(j)
      out.insert(i, step)
    end
    out
  end

  def test_negative_control_pure_predicate_rejects_step_before_call
    violations, checked = pure_violations(with_step_before_call(pure_events))
    assert_operator checked, :>=, MIN_CALLEE_FRAMES
    assert_equal checked, violations.size, 'every reordered call must be reported'
  end

  # In the pre-fix production recording each def-line step was the caller's
  # last step, so `entry_step` pointed one step later: at the callee's first
  # body line. Shift every non-top-level entry one step forward and move each
  # call record behind that step, reproducing that stream.
  def test_negative_control_native_predicate_rejects_a_caller_depth_def_step
    shifted = []
    pending = nil
    native_events.each do |event|
      if event['type'] == 'call' && event['depth'].to_i >= 1 && def_lines.key?(event['function'])
        pending = event.merge('entry_step' => event['entry_step'].to_i + 1)
        next
      end
      shifted << event
      next unless pending && event['type'] == 'step'

      shifted << pending
      pending = nil
    end
    violations, checked = native_violations(shifted, def_lines)
    assert_operator checked, :>=, MIN_CALLEE_FRAMES
    refute_empty violations, 'the caller-depth def-line stream must be rejected'
  end
end
