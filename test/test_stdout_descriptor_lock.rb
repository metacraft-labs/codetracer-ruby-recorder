# frozen_string_literal: true

# Two threads write to standard output at the same time through two distinct
# IO objects on descriptor 1: `STDOUT` and an `IO.new(1)` alias. Standard
# output is the descriptor, so both objects' writes are Write Events, and the
# Event order is the byte order only when every write to descriptor 1 holds
# one shared lock from the write through its Event. A lock per IO object lets
# one thread write, the other write and record, and the first record last.
#
# Real Ruby subprocess and the production pure recorder; nothing is mocked.
require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'rbconfig'
require_relative 'utf8_io'

class StdoutDescriptorLockTest < Minitest::Test
  WRITES = 2000

  def test_writes_through_distinct_descriptor_one_objects_record_in_byte_order
    Dir.mktmpdir('ct-stdout-descriptor-lock-') do |root|
      program = File.join(root, 'two_receivers.rb')
      File.write(program, <<~RUBY)
        STDOUT.sync = true
        alias_out = IO.new(1, autoclose: false)
        alias_out.sync = true
        raise 'alias is STDOUT' if alias_out.equal?(STDOUT)
        a = Thread.new { #{WRITES}.times { |i| STDOUT.write "a\#{i}\\n" } }
        b = Thread.new { #{WRITES}.times { |i| alias_out.write "b\#{i}\\n" } }
        a.join
        b.join
      RUBY
      recorder = File.expand_path('../gems/codetracer-pure-ruby-recorder/bin/codetracer-pure-ruby-recorder', __dir__)
      output_dir = File.join(root, 'pure')
      stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, recorder, '--out-dir', output_dir, program)
      assert result.success?, stderr
      assert_equal 2 * WRITES, stdout.lines.size, 'both threads reached descriptor 1'
      events = JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
      writes = events.filter_map { |event| event['Event'] }.select { |event| event['kind'] == 0 }
      assert_equal stdout, writes.map { |event| event.fetch('content') }.join,
                   'the ordered Events are the bytes that reached descriptor 1'
    end
  end
end
