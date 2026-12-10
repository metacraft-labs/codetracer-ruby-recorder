# frozen_string_literal: true

# The span, step-coordinate and marker entry points of `CodeTracer::Native`
# (gems/codetracer-ruby-recorder/lib/codetracer/native.rb), exercised the way
# a caller other than the bundled Rack middleware uses them.
#
# `test_request_spans.rb` covers what the middleware writes for real HTTP
# traffic. The middleware passes the same values for several fields on every
# request, though, so it cannot tell a field that round-trips from one the
# recorder hard-codes, and it never takes a facade default or an invalid
# argument. This suite records small programs that call the facade directly
# and reads the result back through the canonical decoders the facade itself
# ships (`read_span_stream`, `trace_step_count`) and through `ct-print`.
#
# The wire semantics asserted here are those documented on `SpanRecord` in the
# shared trace writer (codetracer_trace_writer_nim): `span_id` is 1-based and
# monotonic within a container, an open record's `end_wall_ns` / `end_step`
# are 0, and the three structural flags are independent bits.

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

require_relative 'ct_print_support'
require_relative 'utf8_io'

$LOAD_PATH.unshift(File.expand_path('../gems/codetracer-ruby-recorder/lib', __dir__))
require 'codetracer/native'

class NativeSpanApiTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  RECORDER = File.join(ROOT, 'gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder')
  GEM_LIB = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib')

  def setup
    @root = Dir.mktmpdir('codetracer-span-api-')
  end

  def teardown
    FileUtils.remove_entry(@root) if File.directory?(@root)
  end

  # Every field a caller passes reaches the span stream, an open record
  # carries no end, and a field the caller leaves out takes the facade's
  # documented default.
  def test_span_records_round_trip_with_their_fields_and_defaults
    container, results = record(<<~'RUBY')
      native = CodeTracer::Native
      thread = native.current_thread_id
      common = { span_type: 'job', label: 'nightly-report', start_wall_ns: 1_000,
                 start_step: 3, thread_id: thread,
                 contiguous_on_one_thread: false, shares_timeline: true,
                 concurrent_with_siblings: true,
                 metadata: [['queue', 'reports'], ['attempt', 2]] }
      # One interval published twice: open (with end values the recorder must
      # not keep), then settled.
      opened = native.register_span(span_id: 1, is_open: true, end_wall_ns: 9_999, end_step: 99, **common)
      settled = native.register_span(span_id: 1, status: 2, end_wall_ns: 5_000, end_step: 7, **common)
      # Only what the facade requires; everything else is its default.
      minimal = native.register_span(span_id: 2, span_type: 'job', label: 'defaults')
      RESULTS.merge!('opened' => opened, 'settled' => settled, 'minimal' => minimal, 'thread' => thread)
    RUBY

    assert_equal({ 'opened' => true, 'settled' => true, 'minimal' => true }, results.slice('opened', 'settled', 'minimal'))
    thread = results.fetch('thread')
    assert_operator thread, :>, 0, 'current_thread_id must name a real thread while recording'

    records = CodeTracer::Native.read_span_stream(container, settled: false)
    assert_equal [1, 1, 2], records.map { |r| r['span_id'] }, "records: #{records.inspect}"
    open_record, settled_record, minimal_record = records

    # The open record: what the caller passed, except that an open interval
    # has no end yet.
    assert_equal true, open_record['is_open']
    assert_equal 0, open_record['end_wall_ns'], 'an open record must not carry an end time'
    assert_equal 0, open_record['end_step'], 'an open record must not carry an end step'
    assert_equal 1_000, open_record['start_wall_ns']
    assert_equal 3, open_record['start_step']

    # The settled record: every field as passed.
    assert_equal false, settled_record['is_open']
    assert_equal 2, settled_record['status']
    assert_equal 5_000, settled_record['end_wall_ns']
    assert_equal 7, settled_record['end_step']
    [open_record, settled_record].each do |record|
      assert_equal 'job', record['span_type']
      assert_equal 'nightly-report', record['label']
      assert_equal thread, record['thread_id']
      assert_equal false, record['is_external'], 'this recorder writes inline spans only'
      assert_equal false, record['contiguous_on_one_thread']
      assert_equal true, record['shares_timeline']
      assert_equal true, record['concurrent_with_siblings']
      assert_equal [%w[queue reports], %w[attempt 2]], record['metadata'],
                   'metadata must keep its order, with values rendered as strings'
    end

    # The facade's defaults: unknown status, closed, no structural claims
    # except that the span shares the recording's timeline.
    assert_equal 'defaults', minimal_record['label']
    assert_equal 0, minimal_record['status']
    assert_equal false, minimal_record['is_open']
    assert_equal false, minimal_record['contiguous_on_one_thread']
    assert_equal true, minimal_record['shares_timeline'], 'register_span defaults shares_timeline to true'
    assert_equal false, minimal_record['concurrent_with_siblings']
    assert_equal [], minimal_record['metadata']

    # The settled view applies last-record-wins per span_id.
    settled_view = CodeTracer::Native.read_span_stream(container)
    assert_equal([[1, false, 2], [2, false, 0]],
                 settled_view.map { |r| [r['span_id'], r['is_open'], r['status']] })
  end

  # A record the wire format cannot represent is refused loudly, and nothing
  # is written for it: span id 0 is the wire encoding of "no span", and the
  # status is one of 0 (unknown), 1 (ok) or 2 (error).
  def test_invalid_span_records_are_refused_and_not_written
    container, results = record(<<~'RUBY')
      attempt = lambda do |**fields|
        CodeTracer::Native.register_span(span_type: 'job', label: 'checked', **fields)
      rescue IOError => e
        "IOError: #{e.message}"
      end
      RESULTS['zero_id'] = attempt.call(span_id: 0)
      RESULTS['bad_status'] = attempt.call(span_id: 1, status: 3)
      RESULTS['error_status'] = attempt.call(span_id: 2, status: 2)
    RUBY

    assert_match(/\AIOError: .*span_id/, results.fetch('zero_id').to_s, 'span_id 0 was accepted')
    assert_match(/\AIOError: .*status/, results.fetch('bad_status').to_s, 'status 3 was accepted')
    assert_equal true, results.fetch('error_status'), 'status 2 (error) is valid and must be accepted'
    assert_equal [2], CodeTracer::Native.read_span_stream(container, settled: false).map { |r| r['span_id'] },
                 'a refused record reached the span stream'
  end

  # `next_step_index` is "the step index the next recorded event will
  # occupy", so a span bound to it names the right step; and
  # `trace_step_count` is the number of steps a reader walks.
  def test_step_coordinates_name_the_steps_a_reader_sees
    container, results = record(<<~'RUBY')
      before = CodeTracer::Native.next_step_index
      RESULTS['first_line'] = __LINE__
      middle = CodeTracer::Native.next_step_index
      RESULTS['second_line'] = __LINE__
      RESULTS['indices'] = [before, middle]
    RUBY

    before, middle = results.fetch('indices')
    assert_operator middle, :>, before, 'the recorder stopped advancing after next_step_index'

    # Step ids number every exec-stream event, the thread switch that opens
    # the recording included, so `ct-print --full` gives each of those
    # events a `step_index`.
    exec_events = full_exec_events(container)
    by_index = exec_events.to_h { |event| [event.fetch('step_index'), event] }
    assert_equal (0...exec_events.length).to_a, by_index.keys.sort, 'step indices are not 0..n-1'
    { before => results.fetch('first_line'), middle => results.fetch('second_line') }.each do |index, line|
      step = by_index.fetch(index) { flunk "no step has index #{index}; indices: #{by_index.keys.inspect}" }
      assert_equal line, step['line'],
                   "next_step_index returned #{index}, but that step is #{step.inspect}, not the next line"
    end

    assert_equal exec_events.length, CodeTracer::Native.trace_step_count(container),
                 'trace_step_count disagrees with the step ids ct-print decodes'
  end

  # Span ids are 1-based and monotonic WITHIN a container, so a second
  # recording in the same process starts again from 1.
  def test_span_ids_restart_at_one_for_each_recording
    driver = File.join(@root, 'two_recordings.rb')
    File.write(driver, <<~'RUBY')
      require 'codetracer_ruby_recorder'
      ids = ARGV.map do |out_dir|
        recorder = CodeTracer::RubyRecorder.new(out_dir)
        allocated = [CodeTracer::Native.allocate_span_id, CodeTracer::Native.allocate_span_id]
        recorder.flush_trace
        allocated
      end
      puts "IDS=#{ids.inspect}"
    RUBY
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, '-I', GEM_LIB, driver,
                                             File.join(@root, 'first'), File.join(@root, 'second'))

    assert_predicate status, :success?, stderr
    assert_includes stdout, 'IDS=[[1, 2], [1, 2]]', 'span ids did not restart at 1 for the second recording'
  end

  # A boundary label is interned once per recording: `ensure_marker_id`
  # returns the same id for the same label and a different one for another
  # label, and every marker's payload carries its label's id -- whether the
  # caller passed the id (`marker_id:`) or only the label. The NAMES the key
  # and the shown value were read under reach the payload too, with the
  # library's defaults (`key` / `show`) when the caller gives none.
  def test_marker_ids_and_value_names_round_trip
    container, results = record(<<~'RUBY')
      native = CodeTracer::Native
      id = native.ensure_marker_id('invoice-queue')
      RESULTS['ids'] = [id, native.ensure_marker_id('invoice-queue'), native.ensure_marker_id('audit-log')]
      RESULTS['named'] = native.mark_correlation_send('invoice-queue', key: 'inv-7', show: 'paid',
                                                      key_text: 'invoice_id', show_text: 'state',
                                                      marker_id: id)
      RESULTS['defaults'] = native.mark_correlation_recv('invoice-queue', key: 'inv-7', show: 'paid')
      RESULTS['other'] = native.mark_correlation_send('audit-log', key: 'entry-1')
    RUBY

    id, again, other_id = results.fetch('ids')
    assert_kind_of Integer, id, 'ensure_marker_id must return the interned id while recording'
    assert_equal id, again, 'interning the same label twice must return the same id'
    assert_kind_of Integer, other_id
    refute_equal id, other_id, 'two labels were interned to the same id'
    assert_equal [true, true, true], results.values_at('named', 'defaults', 'other')

    markers = ct_print_markers(container)
    assert_equal %w[invoice-queue invoice-queue audit-log], markers.map { |m| m['boundary_id'] },
                 "markers: #{markers.inspect}"
    named, defaults, other = markers.map { |m| m.fetch('correlation_marker') }
    assert_equal [id, id, other_id], [named, defaults, other].map { |payload| payload['marker_id'] },
                 'a marker does not carry the id of its own label'
    assert_equal %w[invoice_id state], named.values_at('key_text', 'show_text')
    assert_equal %w[key show], defaults.values_at('key_text', 'show_text')
  end

  # A coverage marker names the distributed-trace span it covers and keeps
  # each of the two clocks it was given in its own field
  # (`mark_span_coverage(trace_id, span_id, wall_time_unix_ns,
  # monotonic_time_ns)`); `ct-print --correlation-index` is the reader.
  def test_span_coverage_keeps_the_span_and_both_clocks
    trace_id = '0af7651916cd43dd8448eb211c80319c'
    span_id = 'b7ad6b7169203331'
    container, results = record(<<~RUBY)
      RESULTS['covered'] = CodeTracer::Native.mark_span_coverage(#{trace_id.inspect}, #{span_id.inspect},
                                                                 1_700_000_000_000_000_000, 42)
    RUBY

    assert_equal true, results.fetch('covered')
    stdout, stderr, status = Utf8IO.capture3(CT_PRINT, '--correlation-index', '--json-out', container)
    assert_predicate status, :success?, "ct-print --correlation-index failed: #{stderr}"
    index = JSON.parse(stdout)
    assert_equal 'present', index['correlation_index']
    coverage = index.fetch('entries').select { |entry| entry['kind'] == 'span_coverage' }
    assert_equal 1, coverage.length, "entries: #{index['entries'].inspect}"
    entry = coverage.first
    assert_equal [trace_id, span_id], [entry['trace_id'], entry['span_id']]
    assert_equal 1_700_000_000_000_000_000, entry['wall_time_unix_ns']
    assert_equal 42, entry['monotonic_time_ns']
  end

  # The pair-lookup helper returns the caller's default for a missing key.
  def test_span_metadata_value_falls_back_to_the_callers_default
    span = { 'metadata' => [%w[http.method GET], %w[http.route /users]] }
    assert_equal 'GET', CodeTracer::Native.span_metadata_value(span, 'http.method', 'none')
    assert_equal 'none', CodeTracer::Native.span_metadata_value(span, 'error.message', 'none')
    assert_equal '', CodeTracer::Native.span_metadata_value(span, 'error.message')
  end

  # The native recorder is CTFS-only and says so when asked for another
  # format, rather than silently writing CTFS to a caller who believes it
  # asked for JSON.
  def test_the_native_recorder_refuses_formats_other_than_ctfs
    script = File.join(@root, 'formats.rb')
    File.write(script, <<~'RUBY')
      require 'codetracer/native'
      CodeTracer::Native.load_extension!
      results = %i[json binary ctfs].map do |format|
        CodeTracerNativeRecorder.new(File.join(ARGV.fetch(0), format.to_s), format)
        "#{format}=accepted"
      rescue IOError => e
        "#{format}=#{e.message}"
      end
      puts results
    RUBY
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, '-I', GEM_LIB, script, @root)

    assert_predicate status, :success?, stderr
    lines = stdout.lines.map(&:chomp)
    assert_equal 'ctfs=accepted', lines.last
    lines.first(2).each do |line|
      assert_match(/\A(json|binary)=.*CTFS-only.*ct print/, line, 'a non-CTFS format was accepted')
    end
  end

  private

  # Record `body` (which fills the RESULTS Hash) with the production CLI and
  # return the container path and RESULTS as the program left it.
  def record(body)
    program = File.join(@root, 'program.rb')
    results_path = File.join(@root, 'results.json')
    File.write(program, <<~RUBY)
      require 'json'
      require 'codetracer/native'
      RESULTS = {}
      #{body}
      File.write(#{results_path.inspect}, JSON.generate(RESULTS))
    RUBY
    out_dir = File.join(@root, 'trace')
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, RECORDER, '--out-dir', out_dir, program)
    assert_predicate status, :success?, "recorder failed:\n#{stdout}\n#{stderr}"
    containers = Dir.glob(File.join(out_dir, '*.ct'))
    assert_equal 1, containers.length, "expected one .ct container\n#{stderr}"
    [containers.first, JSON.parse(File.read(results_path))]
  end

  # The exec-stream events of `container` -- the ones `ct-print --full`
  # numbers with a `step_index`: steps and thread switches.
  def full_exec_events(container)
    stdout, stderr, status = Utf8IO.capture3(CT_PRINT, '--full', container)
    assert_predicate status, :success?, "ct-print --full failed: #{stderr}"
    JSON.parse(stdout).fetch('events').reject { |event| event['step_index'].nil? }
  end
end
