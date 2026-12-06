# frozen_string_literal: true

# Standard output is the stream on file descriptor 1, whichever Ruby reference
# reaches it: a recorded Write (ordinal 0) Event is a write to an IO object
# whose descriptor is 1 when the write is made. Reassigning `$stdout` to a File
# or a StringIO takes Kernel and `$stdout` writes off standard output, while a
# `STDOUT` write made meanwhile is still standard output; `IO#reopen` keeps the
# descriptor, so `STDOUT` reopened onto a file is still standard output.
#
# Real Ruby subprocess and the production pure recorder; nothing is mocked.
# The native recorder is not exercised here because it needs its Rust
# extension built; it shares the same `StdoutWrites` receiver test.
require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'rbconfig'
require_relative 'utf8_io'

class StdoutReceiverIdentityTest < Minitest::Test
  RECORDER = File.expand_path('../gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder', __dir__)

  def record(root, source)
    program = File.join(root, 'program.rb')
    File.write(program, source)
    output_dir = File.join(root, 'trace')
    stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, RECORDER, '--out-dir', output_dir, program)
    assert result.success?, stderr
    events = JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
    writes = events.filter_map { |event| event['Event'] }.select { |event| event['kind'].zero? }
    [stdout, writes.map { |event| event.fetch('content') }]
  end

  # Control: with `$stdout` left alone, the Events are exactly the bytes on
  # descriptor 1 today.
  def test_events_equal_descriptor_one_bytes_without_reassignment
    Dir.mktmpdir('ct-stdout-receiver-control-') do |root|
      stdout, writes = record(root, <<~'RUBY')
        puts 'kernel'
        $stdout.write "global\n"
        STDOUT.write "constant\n"
      RUBY
      assert_equal "kernel\nglobal\nconstant\n", stdout
      assert_equal stdout, writes.join
    end
  end

  def test_events_follow_descriptor_one_not_the_stdout_global
    Dir.mktmpdir('ct-stdout-receiver-') do |root|
      stdout, writes = record(root, <<~'RUBY')
        require 'stringio'
        original = $stdout
        $stdout = File.open(File.join(__dir__, 'file-target.txt'), 'w')
        puts 'kernel-to-file'
        $stdout.write "global-to-file\n"
        STDOUT.write "constant-while-file\n"
        $stdout.close
        $stdout = StringIO.new
        puts 'kernel-to-stringio'
        STDOUT.write "constant-while-stringio\n"
        $stdout = original
        puts 'restored'
        STDOUT.flush
        STDOUT.reopen(File.join(__dir__, 'reopened.txt'), 'w')
        puts 'after-reopen'
        STDOUT.flush
      RUBY
      reopened = Utf8IO.read(File.join(root, 'reopened.txt'))
      assert_equal "constant-while-file\nconstant-while-stringio\nrestored\n", stdout
      assert_equal "after-reopen\n", reopened
      assert_equal "kernel-to-file\nglobal-to-file\n", Utf8IO.read(File.join(root, 'file-target.txt'))
      refute_includes writes.join, 'to-file', 'a write to a File held by $stdout is not standard output'
      refute_includes writes.join, 'to-stringio', 'a write to a StringIO held by $stdout is not standard output'
      assert_equal stdout + reopened, writes.join, 'Events equal the bytes that reached descriptor 1'
    end
  end
end
