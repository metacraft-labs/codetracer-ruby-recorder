# frozen_string_literal: true

# Standard output is the stream on file descriptor 1, whichever Ruby reference
# reaches it: a recorded Write (ordinal 0) Event is a write to an IO object
# whose descriptor is 1 when the write is made. Reassigning `$stdout` to a File
# or a StringIO takes Kernel and `$stdout` writes off standard output, while a
# `STDOUT` write made meanwhile is still standard output; `IO#reopen` keeps the
# descriptor, so `STDOUT` reopened onto a file is still standard output.
#
# Each scenario compares the concatenated ordered Events with the bytes that
# actually reached descriptor 1 (the subprocess's stdout, plus the files
# `STDOUT` was reopened onto), for both the pure recorder (JSON) and the
# production native recorder (`.ct`, decoded by `ct-print`).
#
# Real Ruby subprocesses, the production recorders and the production
# `ct-print`; nothing is mocked.
require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'rbconfig'
require_relative 'utf8_io'
require_relative 'ct_print_support'

class StdoutReceiverIdentityTest < Minitest::Test
  GEMS = File.expand_path('../gems', __dir__)

  BACKENDS = {
    'pure' => { gem: 'codetracer-pure-ruby-recorder', lib: 'codetracer_pure_ruby_recorder',
                recorder: 'CodeTracer::PureRubyRecorder' },
    'native' => { gem: 'codetracer-ruby-recorder', lib: 'codetracer_ruby_recorder',
                  recorder: 'CodeTracer::RubyRecorder' }
  }.freeze

  # Reassigns `$stdout` to a File, a StringIO and a plain object that forwards
  # to `STDOUT`, writing through Kernel, `$stdout` and `STDOUT` each time,
  # restores it, then reopens `STDOUT` onto a file. `CT_TEST_SESSION` names
  # the reopened file, so a second session in the same process reopens onto
  # a file of its own.
  RECEIVER_PROGRAM = <<~'RUBY'
    require 'stringio' unless defined?(StringIO)
    session = ENV.fetch('CT_TEST_SESSION', '1')
    original = $stdout
    $stdout = File.open(File.join(__dir__, "file-target-#{session}.txt"), 'w')
    puts 'kernel-to-file'
    $stdout.write "global-to-file\n"
    STDOUT.write "constant-while-file\n"
    $stdout.close
    $stdout = StringIO.new
    puts 'kernel-to-stringio'
    $stdout.write "global-to-stringio\n"
    STDOUT.write "constant-while-stringio\n"
    # Not an IO and on no descriptor, but its writes reach descriptor 1
    # through STDOUT, so they are standard output, recorded once each.
    forwarder = Object.new
    def forwarder.write(*chunks) = STDOUT.write(*chunks)
    def forwarder.puts(*values) = STDOUT.puts(*values)
    $stdout = forwarder
    puts 'kernel-through-forwarder'
    $stdout.write "global-through-forwarder\n"
    $stdout = original
    puts 'restored'
    STDOUT.flush
    STDOUT.reopen(File.join(__dir__, "reopened-#{session}.txt"), 'w')
    puts 'after-reopen'
    STDOUT.flush
  RUBY

  # What one run of RECEIVER_PROGRAM puts on descriptor 1, before and after
  # `STDOUT` is reopened onto a file.
  BEFORE_REOPEN = "constant-while-file\nconstant-while-stringio\n" \
                  "kernel-through-forwarder\nglobal-through-forwarder\nrestored\n"
  AFTER_REOPEN = "after-reopen\n"

  # Runs two recording sessions, one after the other, in one process through
  # the recorder's library API, each over the same program and into its own
  # output directory.
  # `stringio` is loaded before the first session: the library API applies
  # none of the command-line recorder's ignore patterns, so a `require` made
  # inside a session would trace all of RubyGems' `require`.
  SESSIONS_DRIVER = <<~'RUBY'
    require 'stringio'
    lib, recorder_class, program, *out_dirs = ARGV
    require lib
    out_dirs.each_with_index do |out_dir, index|
      ENV['CT_TEST_SESSION'] = (index + 1).to_s
      recorder = Object.const_get(recorder_class).new(out_dir)
      recorder.start
      begin
        load program
      ensure
        recorder.stop
      end
      recorder.flush_trace
    end
  RUBY

  # Control: with `$stdout` left alone, the Events are exactly the bytes on
  # descriptor 1.
  def test_events_equal_descriptor_one_bytes_without_reassignment
    BACKENDS.each_key do |backend|
      Dir.mktmpdir("ct-stdout-receiver-control-#{backend}-") do |root|
        program = write_program(root, <<~'RUBY')
          puts 'kernel'
          $stdout.write "global\n"
          STDOUT.write "constant\n"
        RUBY
        stdout, output_dir = record_cli(backend, root, program)
        assert_equal "kernel\nglobal\nconstant\n", stdout, backend
        assert_equal stdout, written(backend, output_dir), "#{backend}: Events equal the bytes on descriptor 1"
      end
    end
  end

  def test_events_follow_descriptor_one_not_the_stdout_global
    BACKENDS.each_key do |backend|
      Dir.mktmpdir("ct-stdout-receiver-#{backend}-") do |root|
        program = write_program(root, RECEIVER_PROGRAM)
        stdout, output_dir = record_cli(backend, root, program)
        assert_redirected_targets(root, '1', backend)
        assert_equal BEFORE_REOPEN, stdout, backend
        assert_equal AFTER_REOPEN, Utf8IO.read(File.join(root, 'reopened-1.txt')), backend
        assert_descriptor_one_events(written(backend, output_dir), BEFORE_REOPEN + AFTER_REOPEN, backend)
      end
    end
  end

  # The same receiver control repeated for a second session in the same
  # process: each session's Events are exactly its own descriptor-1 bytes.
  def test_second_session_in_one_process_follows_descriptor_one
    BACKENDS.each do |backend, config|
      Dir.mktmpdir("ct-stdout-receiver-sessions-#{backend}-") do |root|
        program = write_program(root, RECEIVER_PROGRAM)
        driver = File.join(root, 'driver.rb')
        File.write(driver, SESSIONS_DRIVER)
        out_dirs = [File.join(root, 'session-1'), File.join(root, 'session-2')]
        lib = File.join(GEMS, config.fetch(:gem), 'lib', config.fetch(:lib))
        stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, driver, lib, config.fetch(:recorder),
                                                 program, *out_dirs)
        assert result.success?, "#{backend}: #{stderr}"
        %w[1 2].each { |session| assert_redirected_targets(root, session, backend) }
        # Session 1 reopens STDOUT onto reopened-1.txt, so everything session 2
        # writes to descriptor 1 before its own reopen lands there.
        assert_equal BEFORE_REOPEN, stdout, backend
        assert_equal AFTER_REOPEN + BEFORE_REOPEN, Utf8IO.read(File.join(root, 'reopened-1.txt')), backend
        assert_equal AFTER_REOPEN, Utf8IO.read(File.join(root, 'reopened-2.txt')), backend
        out_dirs.each_with_index do |out_dir, index|
          assert_descriptor_one_events(written(backend, out_dir), BEFORE_REOPEN + AFTER_REOPEN,
                                       "#{backend} session #{index + 1}")
        end
      end
    end
  end

  # `IO#syswrite` and `IO#write_nonblock` bypass `write`, and follow
  # descriptor 1 the same way: while `$stdout` holds a File they record
  # nothing for `$stdout`, and one Event for `STDOUT` and for another IO
  # object on descriptor 1; `STDOUT` reopened onto a file is still standard
  # output. Only these two methods write here, so no buffered `write` is
  # pending when they hand their bytes to the descriptor.
  RAW_RECEIVER_PROGRAM = <<~'RUBY'
    original = $stdout
    $stdout = File.open(File.join(__dir__, 'raw-file-target.txt'), 'w')
    $stdout.syswrite "global-syswrite-to-file\n"
    $stdout.write_nonblock "global-nonblock-to-file\n"
    STDOUT.syswrite "constant-syswrite-while-file\n"
    STDOUT.write_nonblock "constant-nonblock-while-file\n"
    alias_io = IO.for_fd(1, autoclose: false)
    alias_io.syswrite "alias-syswrite-while-file\n"
    alias_io.write_nonblock "alias-nonblock-while-file\n"
    $stdout.close
    $stdout = original
    $stdout.syswrite "restored-syswrite\n"
    $stdout.write_nonblock "restored-nonblock\n"
    STDOUT.reopen(File.join(__dir__, 'raw-reopened.txt'), 'w')
    STDOUT.syswrite "after-reopen-syswrite\n"
    STDOUT.write_nonblock "after-reopen-nonblock\n"
  RUBY

  RAW_BEFORE_REOPEN = "constant-syswrite-while-file\nconstant-nonblock-while-file\n" \
                      "alias-syswrite-while-file\nalias-nonblock-while-file\n" \
                      "restored-syswrite\nrestored-nonblock\n"
  RAW_AFTER_REOPEN = "after-reopen-syswrite\nafter-reopen-nonblock\n"

  def test_syswrite_and_write_nonblock_follow_descriptor_one_not_the_stdout_global
    BACKENDS.each_key do |backend|
      Dir.mktmpdir("ct-stdout-receiver-raw-#{backend}-") do |root|
        program = write_program(root, RAW_RECEIVER_PROGRAM)
        stdout, output_dir = record_cli(backend, root, program)
        assert_equal "global-syswrite-to-file\nglobal-nonblock-to-file\n",
                     Utf8IO.read(File.join(root, 'raw-file-target.txt')), backend
        assert_equal RAW_BEFORE_REOPEN, stdout, backend
        assert_equal RAW_AFTER_REOPEN, Utf8IO.read(File.join(root, 'raw-reopened.txt')), backend
        assert_descriptor_one_events(written(backend, output_dir), RAW_BEFORE_REOPEN + RAW_AFTER_REOPEN, backend)
      end
    end
  end

  private

  def write_program(root, source)
    program = File.join(root, 'program.rb')
    File.write(program, source)
    program
  end

  # Records +program+ through +backend+'s command-line recorder; returns its
  # stdout and the output directory.
  def record_cli(backend, root, program)
    gem = BACKENDS.fetch(backend).fetch(:gem)
    recorder = File.join(GEMS, gem, 'bin', gem)
    output_dir = File.join(root, 'trace')
    stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, recorder, '--out-dir', output_dir, program)
    assert result.success?, "#{backend}: #{stderr}"
    [stdout, output_dir]
  end

  # The concatenated contents of the Write Events recorded in +output_dir+,
  # in order: `trace.json` for the pure recorder, the `.ct` container decoded
  # by `ct-print` for the native one.
  def written(backend, output_dir)
    if backend == 'pure'
      events = JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
      writes = events.filter_map { |event| event['Event'] }.select { |event| event['kind'].zero? }
      writes.map { |event| event.fetch('content') }.join
    else
      container = Dir[File.join(output_dir, '**', '*.ct')].fetch(0)
      decoded, diagnostics, status = Utf8IO.capture3(CtPrintSupport::CT_PRINT, '--full', container)
      assert status.success?, diagnostics
      writes = JSON.parse(decoded).fetch('events').select do |event|
        event['kind'] == 'io' && event['io_kind'] == 'Write'
      end
      writes.map { |event| event.fetch('text') }.join
    end
  end

  # The writes `$stdout` sent to a File reached that file, and nothing else did.
  def assert_redirected_targets(root, session, label)
    assert_equal "kernel-to-file\nglobal-to-file\n",
                 Utf8IO.read(File.join(root, "file-target-#{session}.txt")), label
  end

  def assert_descriptor_one_events(written, descriptor_one_bytes, label)
    refute_includes written, 'to-file', "#{label}: a write to a File held by $stdout is not standard output"
    refute_includes written, 'to-stringio', "#{label}: a write to a StringIO held by $stdout is not standard output"
    assert_equal descriptor_one_bytes, written, "#{label}: Events equal the bytes that reached descriptor 1"
  end
end
