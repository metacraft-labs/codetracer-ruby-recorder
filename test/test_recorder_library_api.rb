# frozen_string_literal: true

# The production recorder used as a library (`CodeTracer::RubyRecorder`
# `new` / `start` / `stop` / `flush_trace`, as the README's "Installing as a
# gem" section shows) and the process-wide span and marker facade
# (`CodeTracer::Native`) that the Rack middleware and user code call.
#
# Promises checked here, from the documentation of those two classes:
#
# * `stop` ends both the step recording and the stdout capture; `start`
#   after `stop` resumes both.
# * After `flush_trace` the facade reports "not recording" again.
# * With no recording, every facade entry point is a no-op with a signal:
#   `next_step_index` is nil (step 0 is a real step), `current_thread_id` is
#   0, `register_span` and the marker calls are false, `ensure_marker_id` is
#   nil.
# * Span ids are 1-based and monotonic within a container, and start again
#   from 1 for the next recording in the same process.
# * `register_span` defaults: `status` unknown (0), `shares_timeline` true;
#   metadata keys and values are stored as Strings, in order; an open record
#   followed by the settled one is visible as two records with
#   `settled: false` and as one settled record otherwise.
#
# Each recording runs in its own subprocess (the recorder, the event hook and
# the facade are process-wide) and is read back through the canonical
# decoders: `ct-print` for events and `read_span_stream` for spans.

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'rbconfig'
require 'tmpdir'
require_relative 'ct_print_support'
require_relative 'utf8_io'
require_relative '../gems/codetracer-ruby-recorder/lib/codetracer/native'

class RecorderLibraryApiTest < Minitest::Test
  include CtPrintSupport

  ROOT = File.expand_path('..', __dir__)
  GEM_LIB = File.join(ROOT, 'gems/codetracer-ruby-recorder/lib')

  # Two recording sessions through one recorder, with output and a marked
  # line between them. The facade is probed once the trace is flushed.
  SESSIONS_PROGRAM = <<~'RUBY'
    require 'codetracer_ruby_recorder'
    recorder = CodeTracer::RubyRecorder.new(ARGV.fetch(0))
    recorder.start
    puts 'first-session'
    recorder.stop
    puts 'between-sessions'
    between = :between_sessions_line # LINE-BETWEEN
    recorder.start
    puts 'second-session'
    recorder.stop
    recorder.flush_trace
    span = CodeTracer::Native.register_span(span_id: 1, span_type: 'test', label: 'late')
    puts "AFTER-FLUSH active=#{CodeTracer::Native.active?} span=#{span}"
  RUBY

  # Two recordings in one process, each registering spans through the facade.
  SPANS_PROGRAM = <<~'RUBY'
    require 'codetracer_ruby_recorder'
    ARGV.each do |out_dir|
      recorder = CodeTracer::RubyRecorder.new(out_dir)
      ids = Array.new(3) { CodeTracer::Native.allocate_span_id }
      puts "IDS #{ids.inspect}"
      CodeTracer::Native.register_span(span_id: ids[0], span_type: 'test', label: 'defaults',
                                       metadata: [[:zeta, 1], ['alpha', :two]])
      CodeTracer::Native.register_span(span_id: ids[1], span_type: 'test', label: 'interval',
                                       is_open: true, start_step: 0)
      CodeTracer::Native.register_span(span_id: ids[1], span_type: 'test', label: 'interval',
                                       status: CodeTracer::Native::SPAN_STATUS_ERROR,
                                       start_step: 0, end_step: 0)
      recorder.flush_trace
    end
  RUBY

  # The facade's answers in a process that never started a recording.
  IDLE_PROGRAM = <<~'RUBY'
    require 'codetracer/native'
    n = CodeTracer::Native
    answers = {
      active: n.active?,
      next_step_index: n.next_step_index,
      current_thread_id: n.current_thread_id,
      register_span: n.register_span(span_id: 1, span_type: 'test', label: 'idle'),
      ensure_marker_id: n.ensure_marker_id('boundary'),
      mark_send: n.mark_correlation_send('boundary', key: 'k'),
      mark_recv: n.mark_correlation_recv('boundary', key: 'k'),
      span_coverage: n.mark_span_coverage('0af7651916cd43dd8448eb211c80319c', 'b7ad6b7169203331', 1, 1)
    }
    puts JSON.generate(answers)
  RUBY

  # One send marker by interned id with a key name and a description, and
  # one receive marker by boundary label with a description.
  MARKERS_PROGRAM = <<~'RUBY'
    require 'codetracer_ruby_recorder'
    recorder = CodeTracer::RubyRecorder.new(ARGV.fetch(0))
    recorder.start
    id = CodeTracer::Native.ensure_marker_id('queue')
    sent = CodeTracer::Native.mark_correlation_send('queue', key: 'k1', key_text: 'order_id',
                                                    desc: 'Outbound order', marker_id: id)
    received = CodeTracer::Native.mark_correlation_recv('queue', key: 'k1', desc: 'Inbound order')
    recorder.stop
    recorder.flush_trace
    puts "MARKED sent=#{sent} received=#{received}"
  RUBY

  def setup
    @dir = Dir.mktmpdir('codetracer-library-')
  end

  def teardown
    FileUtils.remove_entry(@dir) if File.directory?(@dir)
  end

  def run_program(source, *args)
    program = File.join(@dir, 'program.rb')
    File.write(program, source)
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, '-rjson', '-I', GEM_LIB, program, *args,
                                             chdir: @dir)
    assert_predicate status, :success?, "program failed:\n#{stdout}\n#{stderr}"
    [program, stdout]
  end

  def container_in(out_dir)
    containers = Dir.glob(File.join(out_dir, '*.ct'))
    assert_equal 1, containers.length, "expected one .ct in #{out_dir}: #{containers.inspect}"
    containers.first
  end

  def test_stop_pauses_and_start_resumes_steps_and_stdout
    out_dir = File.join(@dir, 'trace')
    program, stdout = run_program(SESSIONS_PROGRAM, out_dir)
    assert_includes stdout, "first-session\nbetween-sessions\nsecond-session\n"

    events = ct_print_events(container_in(out_dir))
    # ct-print spells the kind as the EventLogKind name, with or without its
    # `elk` prefix, and the bytes as `data` or `content`; see `read_trace`
    # in test_tracer.rb.
    writes = events.select { |event| event['type'] == 'io' && event['kind'].to_s.delete_prefix('elk') == 'Write' }
    assert_equal "first-session\nsecond-session\n", writes.map { |event| event['data'] || event['content'] }.join,
                 'stdout between stop and start was recorded, or a session after start was not'

    between_line = File.readlines(program).index { |line| line.include?('LINE-BETWEEN') } + 1
    lines = events.select { |event| event['type'] == 'step' }.map { |event| event['line'] }
    refute_includes lines, between_line, 'a line executed between stop and start was recorded'
    assert_includes lines, between_line + 2, 'the session after start recorded no steps'
  end

  def test_flush_trace_unbinds_the_facade
    _, stdout = run_program(SESSIONS_PROGRAM, File.join(@dir, 'trace'))

    assert_includes stdout, 'AFTER-FLUSH active=false span=false'
  end

  def test_facade_is_a_signalling_no_op_without_a_recording
    _, stdout = run_program(IDLE_PROGRAM)

    assert_equal({ 'active' => false, 'next_step_index' => nil, 'current_thread_id' => 0,
                   'register_span' => false, 'ensure_marker_id' => nil, 'mark_send' => false,
                   'mark_recv' => false, 'span_coverage' => false },
                 JSON.parse(stdout.lines.last))
  end

  def test_span_ids_are_one_based_monotonic_and_restart_per_recording
    first = File.join(@dir, 'first')
    second = File.join(@dir, 'second')
    _, stdout = run_program(SPANS_PROGRAM, first, second)

    assert_equal ['IDS [1, 2, 3]', 'IDS [1, 2, 3]'], stdout.lines.map(&:chomp).grep(/\AIDS /)
  end

  def test_registered_spans_round_trip_with_their_defaults_and_metadata
    out_dir = File.join(@dir, 'trace')
    run_program(SPANS_PROGRAM, out_dir)
    container = container_in(out_dir)

    settled = CodeTracer::Native.read_span_stream(container)
    assert_equal([1, 2], settled.map { |span| span['span_id'] })

    defaults = settled.first
    assert_equal CodeTracer::Native::SPAN_STATUS_UNKNOWN, defaults['status']
    assert_equal false, defaults['is_open']
    assert_equal true, defaults['shares_timeline']
    assert_equal [%w[zeta 1], %w[alpha two]], defaults['metadata']

    interval = settled.last
    assert_equal false, interval['is_open']
    assert_equal 2, interval['status'], 'SPAN_STATUS_ERROR must be the wire value 2'

    records = CodeTracer::Native.read_span_stream(container, settled: false)
    assert_equal [[1, false], [2, true], [2, false]],
                 records.map { |span| [span['span_id'], span['is_open']] },
                 'every record, the open one included, in append order'
  end

  # The span type the Request Panel selects its rows by, and the status
  # values it colours them by, are wire values of the span stream.
  def test_span_wire_constants
    assert_equal 'web-request', CodeTracer::Native::SPAN_TYPE_WEB_REQUEST
    assert_equal [0, 1, 2], [CodeTracer::Native::SPAN_STATUS_UNKNOWN, CodeTracer::Native::SPAN_STATUS_OK,
                             CodeTracer::Native::SPAN_STATUS_ERROR]
  end

  # Every optional marker field reaches the recorded payload, on both the
  # send and the receive side, and so does a marker sent by interned id.
  def test_marker_fields_reach_the_payload
    out_dir = File.join(@dir, 'trace')
    run_program(MARKERS_PROGRAM, out_dir)

    send_marker, recv_marker = ct_print_markers(container_in(out_dir))
    refute_nil recv_marker, 'expected a send and a recv marker'
    assert_equal({ 'boundary_id' => 'queue', 'direction' => 'send', 'key_value' => 'k1',
                   'key_text' => 'order_id', 'description' => 'Outbound order' },
                 send_marker.fetch('correlation_marker').slice('boundary_id', 'direction', 'key_value',
                                                               'key_text', 'description'))
    assert_equal({ 'boundary_id' => 'queue', 'direction' => 'recv', 'key_value' => 'k1',
                   'key_text' => 'key', 'description' => 'Inbound order' },
                 recv_marker.fetch('correlation_marker').slice('boundary_id', 'direction', 'key_value',
                                                               'key_text', 'description'))
  end

  # A freshly built Cargo artifact (`libcodetracer_ruby_recorder.<ext>`)
  # replaces an older copy under the name `require` loads, and an older Cargo
  # artifact does not replace a newer copy.
  def test_loader_prefers_the_newer_of_the_two_extension_files
    release = File.join(ROOT, 'gems/codetracer-ruby-recorder/ext/native_tracer/target/release')
    built = %w[so bundle dylib dll].map { |ext| File.join(release, "libcodetracer_ruby_recorder.#{ext}") }
                                   .find { |path| File.file?(path) }
    skip "no Cargo-named extension in #{release}; run `just build-extension`" unless built

    # Each case names which file holds the valid extension; the other one
    # holds bytes that cannot be loaded, and the valid file is the newer one.
    { 'stale loader copy' => :cargo_artifact, 'stale Cargo artifact' => :loader_copy }.each do |label, valid|
      lib_dir, files = extension_layout(label.tr(' ', '-'), File.extname(built))
      invalid = valid == :cargo_artifact ? :loader_copy : :cargo_artifact
      FileUtils.cp(built, files.fetch(valid))
      File.binwrite(files.fetch(invalid), 'not a shared library')
      File.utime(Time.now - 3600, Time.now - 3600, files.fetch(invalid))

      stdout, stderr, status = Utf8IO.capture3(
        RbConfig.ruby, '-I', lib_dir, '-e',
        "require 'codetracer/native'; CodeTracer::Native.load_extension!; puts defined?(CodeTracerNativeRecorder)"
      )
      assert_predicate status, :success?, "#{label}: the newer, valid extension was not loaded\n#{stdout}\n#{stderr}"
      assert_equal "constant\n", stdout, label
    end
  end

  # A copy of the gem's lib/ under a temporary gem root, and the two paths
  # `load_extension!` considers: the name `require` loads and Cargo's name.
  def extension_layout(name, cargo_ext)
    gem_root = File.join(@dir, name)
    FileUtils.mkdir_p(gem_root)
    FileUtils.cp_r(GEM_LIB, File.join(gem_root, 'lib'))
    ext_dir = File.join(gem_root, 'ext/native_tracer/target/release')
    FileUtils.mkdir_p(ext_dir)
    [File.join(gem_root, 'lib'),
     { loader_copy: File.join(ext_dir, "codetracer_ruby_recorder.#{RbConfig::CONFIG['DLEXT']}"),
       cargo_artifact: File.join(ext_dir, "libcodetracer_ruby_recorder#{cargo_ext}") }]
  end

  # Metadata lookups scan the ordered pairs by key.
  def test_span_metadata_value_looks_up_by_key_with_a_default
    span = { 'metadata' => [%w[http.method GET], %w[http.route GET]] }

    assert_equal 'GET', CodeTracer::Native.span_metadata_value(span, 'http.method')
    assert_nil CodeTracer::Native.span_metadata_value(span, 'GET', nil),
               'a key that only appears as a value must not match'
    assert_equal '', CodeTracer::Native.span_metadata_value(span, 'http.status')
    assert_equal 'n/a', CodeTracer::Native.span_metadata_value(span, 'http.status', 'n/a')
    assert_equal 'n/a', CodeTracer::Native.span_metadata_value({}, 'http.status', 'n/a'),
                 'a span without metadata has no keys'
  end
end
