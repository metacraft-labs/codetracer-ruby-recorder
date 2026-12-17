# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'rbconfig'

require_relative 'ct_print_support'
require_relative 'utf8_io'

# A block, proc or lambda runs in a frame of its own, one level below the
# frame that invoked it.
#
# A debugger's depth-based motions depend on it: Step Over and Reverse Step
# Over never stop deeper than the frame they started in, and Step Into from a
# line that invokes a callable enters it one frame deeper. If a block's body
# is recorded in the invoking frame, Step Into from `callback.call(value)`
# lands on the lambda's body at the SAME depth, still "inside" the helper,
# and Step Over from that line stops inside the lambda. Other CodeTracer
# recorders give lambdas and arrow functions their own frame; Ruby blocks
# must get one too.
#
# For every block in test/programs/block_frames.rb, invoked through
# `Proc#call` (a lambda and a `proc`), `yield`, `Array#each` and
# `Array#map` (a C method), and `yield` from an endless method, both
# recorders must record:
#
# * a call record named after the block's enclosing frame the way MRI names
#   it (`block in run_blocks`, `block in <main>`), once per invocation;
# * whose entry step is on the block's own line, at the call's depth;
# * one level below the invoking frame, the frame of the last shallower
#   step before it (the helper for `.call` and `yield`, the method for
#   `each`, whose C frame is not recorded);
# * and whose return comes back to that invoking frame: the first step
#   after the block's last step that is shallower than the block is in the
#   invoking frame, at the invoking depth.
#
# A method defined with `define_method` is one frame (MRI reports both a
# method call and a block call for it), so its body must not get a second,
# nested block frame.
#
# Production recorder: `ct-print --json-events` gives each call's depth and
# entry/exit steps and each step's depth. Pure-Ruby oracle: the same view is
# rebuilt from its Call/Return/Step event stream. Both go through one
# predicate, and the negative control feeds that predicate the stream the
# recorders wrote before blocks had frames (the block call records removed
# and their steps returned to the invoking frame) and requires it rejected.
#
# No mocks: both recorders run the real program, and the production
# recording is decoded by the real `ct-print`.
class BlockCallFramesTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  TMP_DIR = File.expand_path('tmp/block_call_frames', __dir__)
  PROGRAM = File.join('test', 'programs', 'block_frames.rb')
  PURE = 'gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder'
  NATIVE = 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder'

  # marker => [expected function name, number of invocations].
  EXPECTED_BLOCKS = {
    'lambda' => ['block in run_blocks', 2], # apply_twice calls it twice
    'proc' => ['block in run_blocks', 1],
    'yield' => ['block in run_blocks', 1],
    'each' => ['block in run_blocks', 2], # one frame per element
    'endless' => ['block in run_blocks', 1],
    'main' => ['block in <main>', 1]
  }.freeze

  # Vacuity guard: a check that validated fewer block frames than this did
  # not exercise blocks at all.
  MIN_BLOCK_FRAMES = 3

  # marker => line, read from the `# block:<name>` / `# bmethod:<name>`
  # comments of the program.
  def marker_lines(kind)
    Utf8IO.read(File.join(ROOT, PROGRAM)).lines.each_with_index.with_object({}) do |(text, index), lines|
      lines[Regexp.last_match(1)] = index + 1 if text =~ /# #{kind}:(\w+)\s*\z/
    end
  end

  def block_lines
    @block_lines ||= marker_lines('block')
  end

  def record(script, name)
    out_dir = File.join(TMP_DIR, name)
    FileUtils.rm_rf(out_dir)
    FileUtils.mkdir_p(out_dir)
    Dir.chdir(ROOT) do
      _stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, script, '--out-dir', out_dir, PROGRAM)
      assert status.success?, "#{name} recorder failed: #{stderr}"
    end
    out_dir
  end

  # The production recording as `ct-print` decodes it: call and step events,
  # each with its depth (thread-switch markers are not program steps).
  def native_stream
    @native_stream ||= begin
      ct_files = Dir.glob(File.join(record(NATIVE, 'native'), '*.ct'))
      assert_equal 1, ct_files.size, 'production recorder must write exactly one .ct container'
      assert File.executable?(CT_PRINT), "ct-print not found at #{CT_PRINT}; it is required, not optional"
      ct_print_events(ct_files.first).select do |event|
        event['type'] == 'call' || (event['type'] == 'step' && event['kind'] != 'sekThreadSwitch')
      end
    end
  end

  # The pure oracle's JSON events rebuilt into the same shape: a Call opens a
  # frame one level below the current one and its entry step is the next
  # Step; a Return closes the innermost frame, whose exit step is the last
  # Step before it.
  def pure_stream
    @pure_stream ||= begin
      events = JSON.parse(Utf8IO.read(File.join(record(PURE, 'pure'), 'trace.json')))
      functions = events.filter_map { |event| event['Function'] }
      stream = []
      open = []
      step_index = -1
      events.each do |event|
        if (call = event['Call'])
          record = { 'type' => 'call', 'function' => functions.fetch(call['function_id'])['name'],
                     'depth' => open.size, 'entry_step' => step_index + 1 }
          open.push(record)
          stream << record
        elsif event.key?('Return')
          open.pop&.store('exit_step', step_index)
        elsif (step = event['Step'])
          step_index += 1
          stream << { 'type' => 'step', 'step_index' => step_index, 'line' => step['line'],
                      'depth' => open.size - 1, 'function' => open.last&.fetch('function') }
        end
      end
      stream
    end
  end

  # --- the rule: one predicate, used by the checks AND by the negative
  # --- control, so the control cannot agree with itself.

  # [violations, block frames validated, invocations per marker].
  def block_frame_violations(stream)
    steps = stream.select { |e| e['type'] == 'step' }.to_h { |s| [s['step_index'].to_i, s] }
    marker_for_line = block_lines.invert
    violations = []
    validated = 0
    invocations = Hash.new(0)
    stream.each do |call|
      next unless call['type'] == 'call' && call['function'].to_s.start_with?('block ')

      depth = call['depth'].to_i
      entry = steps[call['entry_step'].to_i]
      marker = entry && marker_for_line[entry['line']]
      unless marker
        violations << "#{call['function']} (depth #{depth}): entry step is line #{entry&.fetch('line').inspect}, " \
                      'which opens no block of the program'
        next
      end
      invocations[marker] += 1
      label = "#{marker} block (line #{entry['line']})"
      expected_name = EXPECTED_BLOCKS.fetch(marker).first
      violations << "#{label}: named #{call['function'].inspect}, not #{expected_name.inspect}" if call['function'] != expected_name
      violations << "#{label}: entry step at depth #{entry['depth']}, not its call's #{depth}" if entry['depth'].to_i != depth

      # The invoking frame's last step before the block was entered. Not
      # simply the previous step: for the second element of `each` that is
      # the first element's block returning, a sibling frame at this depth.
      invoking = steps.values.reverse.find { |s| s['step_index'].to_i < call['entry_step'].to_i && s['depth'].to_i < depth }
      if invoking.nil? || invoking['depth'].to_i != depth - 1
        violations << "#{label}: call at depth #{depth} is not one below the invoking step's " \
                      "depth #{invoking&.fetch('depth').inspect}"
        next
      end
      back = steps.values.find { |s| s['step_index'].to_i > call['exit_step'].to_i && s['depth'].to_i < depth }
      unless back && back['depth'].to_i == depth - 1 && back['function'] == invoking['function']
        violations << "#{label}: returns to #{back&.values_at('function', 'depth').inspect}, not to the " \
                      "invoking frame #{[invoking['function'], depth - 1].inspect}"
        next
      end
      validated += 1
    end
    EXPECTED_BLOCKS.each do |marker, (_name, count)|
      next if invocations[marker] == count

      violations << "#{marker} block (line #{block_lines[marker]}): #{invocations[marker]} block call records, " \
                    "expected #{count} - its body ran in the invoking frame"
    end
    [violations, validated, invocations]
  end

  # --- checks

  def assert_block_frames(stream)
    assert_equal EXPECTED_BLOCKS.keys.sort, block_lines.keys.sort, 'every expected block has a marker in the program'
    violations, validated, = block_frame_violations(stream)
    assert_empty violations
    assert_operator validated, :>=, MIN_BLOCK_FRAMES, 'vacuity guard: too few block frames validated'
  end

  def test_pure_oracle_records_a_frame_per_block_invocation
    assert_block_frames(pure_stream)
  end

  def test_production_recorder_records_a_frame_per_block_invocation
    assert_block_frames(native_stream)
  end

  # `define_method(:greet) { ... }`: one `Greeter#greet` frame, entered on
  # the block's line, and no block frame nested in it.
  def assert_bmethod_is_one_frame(stream)
    line = marker_lines('bmethod').fetch('greet')
    steps = stream.select { |e| e['type'] == 'step' }.to_h { |s| [s['step_index'].to_i, s] }
    entries = stream.select { |e| e['type'] == 'call' && steps[e['entry_step'].to_i]&.fetch('line') == line }
    assert_equal [['Greeter#greet', 2]], entries.map { |e| [e['function'], e['depth'].to_i] },
                 'a define_method body is one frame below its caller, not a method frame plus a block frame'
  end

  def test_pure_oracle_records_a_define_method_body_as_one_frame
    assert_bmethod_is_one_frame(pure_stream)
  end

  def test_production_recorder_records_a_define_method_body_as_one_frame
    assert_bmethod_is_one_frame(native_stream)
  end

  # --- negative control: the stream as the recorders wrote it before
  # --- blocks had frames must be rejected by the same predicate.

  # Drop every block call record and put its steps back in the frame that
  # invoked it: one level shallower, under the invoking step's function, and
  # the frames nested in it one level shallower too.
  def without_block_frames(stream)
    steps = stream.select { |e| e['type'] == 'step' }.to_h { |s| [s['step_index'].to_i, s] }
    blocks = stream.select { |e| e['type'] == 'call' && e['function'].to_s.start_with?('block ') }
    shallower = Hash.new(0)
    owner = {}
    blocks.each do |block|
      invoking = steps.values.reverse.find do |s|
        s['step_index'].to_i < block['entry_step'].to_i && s['depth'].to_i < block['depth'].to_i
      end
      (block['entry_step'].to_i..block['exit_step'].to_i).each do |index|
        shallower[index] += 1
        owner[index] = invoking['function'] if steps[index]['depth'].to_i == block['depth'].to_i
      end
    end
    stream.reject { |e| blocks.include?(e) }.map do |event|
      next event.merge('depth' => event['depth'].to_i - shallower[event['entry_step'].to_i]) if event['type'] == 'call'

      index = event['step_index'].to_i
      event.merge('depth' => event['depth'].to_i - shallower[index],
                  'function' => owner.fetch(index, event['function']))
    end
  end

  def assert_rejects_blockless(stream)
    _, validated, = block_frame_violations(stream)
    assert_operator validated, :>=, MIN_BLOCK_FRAMES, 'the control needs a recording that has block frames'
    violations, validated, = block_frame_violations(without_block_frames(stream))
    assert_equal 0, validated
    assert_equal EXPECTED_BLOCKS.size, violations.size, 'every block must be reported as missing its frame'
  end

  def test_negative_control_pure_predicate_rejects_blocks_without_frames
    assert_rejects_blockless(pure_stream)
  end

  def test_negative_control_native_predicate_rejects_blocks_without_frames
    assert_rejects_blockless(native_stream)
  end
end
