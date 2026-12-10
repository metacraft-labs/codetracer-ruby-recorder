# frozen_string_literal: true

# Standard-output Events must follow the byte order of standard output when
# several threads write at once. Each write and the Event that records it are
# made under one reentrant lock for descriptor 1 (`KernelPatches::STDOUT_LOCK`),
# in the explicit `IO#write` path and in the Kernel `puts`/`print`/`p` path;
# without it a thread switch between a write and its Event lets another
# thread's write and Event land in between.
#
# Real Ruby subprocesses, the production native and pure recorders and the
# production ct-print are used; nothing is mocked. A two-thread run whose
# writes happen not to interleave would pass vacuously, so the test refuses
# one, and a one-thread control checks that the comparison itself holds when
# no interleaving is possible. The stop path is covered in
# test_kernel_patches.rb.
require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'rbconfig'
require_relative 'utf8_io'

class StdoutThreadOrderTest < Minitest::Test
  WRITES_PER_THREAD = 10_000

  # Both threads wait on a gate and then write concurrently: thread `a`
  # through `$stdout.write` (IO mode) or Kernel `puts` (Kernel mode), thread
  # `b` through `$stdout.write` or Kernel `print`. Under the fast native
  # recorder each thread yields after every write (`Thread.pass`): otherwise
  # it finishes all its writes within one GVL time slice and no Event could be
  # misordered. The pure recorder is slow enough that the scheduler's timer
  # interleaves the threads by itself, and a yield per write would make it
  # take many minutes.
  CONCURRENT_PROGRAM = <<~'RUBY'
    count = Integer(ENV.fetch('WRITES_PER_THREAD'))
    kernel = ENV.fetch('WRITE_MODE') == 'kernel'
    yield_after_write = ENV.fetch('YIELD_AFTER_WRITE') == '1'
    gate = Queue.new
    writers = %w[a b].map do |name|
      Thread.new do
        gate.pop
        count.times do |i|
          if !kernel
            $stdout.write "#{name}#{i}\n"
          elsif name == 'a'
            puts "#{name}#{i}"
          else
            print "#{name}#{i}\n"
          end
          Thread.pass if yield_after_write
        end
      end
    end
    2.times { gate << true }
    writers.each(&:join)
  RUBY

  # The control: the same writes from one thread, so no interleaving exists.
  SINGLE_THREAD_PROGRAM = <<~'RUBY'
    count = Integer(ENV.fetch('WRITES_PER_THREAD'))
    Thread.new do
      %w[a b].each { |name| count.times { |i| $stdout.write "#{name}#{i}\n" } }
    end.join
  RUBY

  %w[pure native].each do |backend|
    define_method("test_#{backend}_concurrent_io_writes_record_events_in_byte_order") do
      assert_concurrent_order(backend, 'io')
    end

    define_method("test_#{backend}_concurrent_kernel_writes_record_events_in_byte_order") do
      assert_concurrent_order(backend, 'kernel')
    end

    define_method("test_#{backend}_single_thread_control") do
      Dir.mktmpdir('ct-stdout-order-') do |root|
        output, events = record(backend, root, SINGLE_THREAD_PROGRAM, {})
        assert_equal expected_lines.sort, output.lines.sort, "#{backend}: every write reached stdout once"
        assert_equal output, events, "#{backend}: one-thread Events equal the output bytes"
      end
    end
  end

  private

  def expected_lines
    %w[a b].flat_map { |name| Array.new(WRITES_PER_THREAD) { |i| "#{name}#{i}\n" } }
  end

  def assert_concurrent_order(backend, mode)
    Dir.mktmpdir('ct-stdout-order-') do |root|
      output, events = record(backend, root, CONCURRENT_PROGRAM, 'WRITE_MODE' => mode)
      assert_equal output, events, "#{backend}/#{mode}: concatenated Events equal the output bytes"
      lines = output.lines
      assert_equal expected_lines.sort, lines.sort, "#{backend}/#{mode}: every write reached stdout once"
      # Refuse a run that cannot show the defect: each thread must have
      # written while the other was still writing.
      first = %w[a b].to_h { |name| [name, lines.index { |line| line.start_with?(name) }] }
      last = %w[a b].to_h { |name| [name, lines.rindex { |line| line.start_with?(name) }] }
      assert first['a'] < last['b'] && first['b'] < last['a'], "#{backend}/#{mode}: the two threads wrote concurrently"
    end
  end

  # Run +source+ under +backend+ and return [stdout bytes, concatenated
  # stdout Event contents in recorded order].
  def record(backend, root, source, env)
    program = File.join(root, 'program.rb')
    File.write(program, source)
    gem = backend == 'pure' ? 'codetracer-pure-ruby-recorder' : 'codetracer-ruby-recorder'
    recorder = File.expand_path("../gems/#{gem}/bin/#{gem}", __dir__)
    output_dir = File.join(root, backend)
    env = env.merge('WRITES_PER_THREAD' => WRITES_PER_THREAD.to_s,
                    'YIELD_AFTER_WRITE' => backend == 'native' ? '1' : '0')
    stdout, stderr, status = Utf8IO.capture3(env, RbConfig.ruby, recorder, '--out-dir', output_dir, program)
    assert status.success?, "#{backend}: #{stderr}"
    [stdout, recorded_stdout(backend, output_dir)]
  end

  def recorded_stdout(backend, output_dir)
    writes =
      if backend == 'pure'
        JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
            .filter_map { |event| event['Event'] }
            .select { |event| event['kind'] == 0 }
            .map { |event| event.fetch('content') }
      else
        ct_print = ENV['CT_PRINT'] || File.expand_path('../../codetracer-trace-format-nim/ct-print', __dir__)
        container = Dir[File.join(output_dir, '**', '*.ct')].fetch(0)
        decoded, diagnostics, status = Utf8IO.capture3(ct_print, '--full', container)
        assert status.success?, diagnostics
        JSON.parse(decoded).fetch('events')
            .select { |event| event['kind'] == 'io' && event['io_kind'] == 'Write' }
            .map { |event| event.fetch('text') }
      end
    refute_empty writes, "#{backend}: stdout Events were recorded"
    writes.join
  end
end
