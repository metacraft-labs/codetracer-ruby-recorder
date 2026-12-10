# frozen_string_literal: true

# Standard-output Events must follow the byte order of standard output when
# several threads write at once. Each write and the Event that records it are
# made under one reentrant lock for descriptor 1 (`KernelPatches::STDOUT_LOCK`),
# shared by every IO object on it, in the explicit `IO#write` path and in the
# Kernel `puts`/`print`/`p` path; without it a thread switch between a write
# and its Event lets another thread's write and Event land in between. The
# lock is never held while the program's own code runs, so a conversion
# (`to_s`, `inspect`) that waits for another thread's output cannot deadlock.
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
require_relative 'ct_print_support'

class StdoutThreadOrderTest < Minitest::Test
  WRITES_PER_THREAD = 10_000
  # The pure recorder slows down sharply when the threads switch on every
  # write, as they must in alias mode: 1,000 writes per thread take seconds
  # there, 10,000 take many minutes.
  PURE_ALIAS_WRITES_PER_THREAD = 1_000

  # Both threads wait on a gate and then write concurrently. In IO mode both
  # write through `$stdout.write`. In alias mode thread `a` writes through
  # `STDOUT` and thread `b` through a distinct `IO.new(1)` object, two
  # objects on the same descriptor, both synchronous so that each write
  # reaches the descriptor at once rather than sitting in its object's own
  # buffer; whether a lock per object would also pass is checked
  # deterministically in test_kernel_patches.rb. In Kernel mode thread `a`
  # uses `puts` and thread `b` `print`. Under the fast native
  # recorder each thread yields after every write (`Thread.pass`): otherwise
  # it finishes all its writes within one GVL time slice and no Event could be
  # misordered. The pure recorder is slow enough that the scheduler's timer
  # interleaves the threads by itself, and a yield per write would make it
  # take many minutes. Alias mode yields under both recorders: there each
  # write blocks in write(2) while holding the stdout lock, and the writing
  # thread takes the lock again before the other thread wakes.
  CONCURRENT_PROGRAM = <<~'RUBY'
    count = Integer(ENV.fetch('WRITES_PER_THREAD'))
    mode = ENV.fetch('WRITE_MODE')
    yield_after_write = ENV.fetch('YIELD_AFTER_WRITE') == '1'
    gate = Queue.new
    if mode == 'alias'
      STDOUT.sync = true
      alias_out = IO.new(1, autoclose: false)
      alias_out.sync = true
      raise 'IO.new(1) is STDOUT' if alias_out.equal?(STDOUT)
    end
    writers = %w[a b].map do |name|
      Thread.new do
        gate.pop
        count.times do |i|
          if mode == 'io'
            $stdout.write "#{name}#{i}\n"
          elsif mode == 'alias'
            (name == 'a' ? STDOUT : alias_out).write "#{name}#{i}\n"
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

    define_method("test_#{backend}_concurrent_writes_through_stdout_and_io_new_1_record_events_in_byte_order") do
      assert_concurrent_order(backend, 'alias')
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

  # A conversion that waits for another thread's output. Kernel `puts`,
  # `print` and `p` convert their arguments before taking the stdout lock;
  # holding it while `to_s`/`inspect` runs would leave the other thread's
  # write waiting for it, and the program would never finish (Ruby reports
  # "No live threads left. Deadlock?" when no other thread is alive).
  CONVERSION_WAITS_PROGRAMS = {
    'puts' => 'puts Helper.new',
    'print' => 'print Helper.new, "\n"',
    'p' => 'p Inspected.new',
    'io_write_in_thread' => 'puts Helper.new(->(text) { $stdout.write(text) })',
    'io_puts_in_thread' => 'print Helper.new(->(text) { $stdout.puts(text.chomp) }), "\n"'
  }.freeze

  CONVERSION_WAITS_PRELUDE = <<~'RUBY'
    class Helper
      def initialize(emit = ->(text) { puts text.chomp })
        @emit = emit
      end

      def to_s
        Thread.new { @emit.call("from-thread\n") }.join
        'helper'
      end
    end

    class Inspected
      def to_s
        Thread.new { puts 'from-thread' }.join
        'inspected'
      end

      def inspect = "#<#{self}>"
    end
  RUBY

  %w[pure native].each do |backend|
    CONVERSION_WAITS_PROGRAMS.each do |name, statement|
      define_method("test_#{backend}_conversion_waiting_for_another_threads_#{name}_does_not_deadlock") do
        Dir.mktmpdir('ct-stdout-conversion-') do |root|
          source = CONVERSION_WAITS_PRELUDE + statement + "\n"
          program = File.join(root, 'program.rb')
          File.write(program, source)
          unrecorded, error, status = Utf8IO.capture3(RbConfig.ruby, program)
          assert status.success?, "unrecorded: #{error}"
          output, events = record(backend, root, source, {}, deadline: 20)
          assert_equal unrecorded, output, "#{backend}/#{name}: recorded output equals the unrecorded run's"
          assert_equal output, events, "#{backend}/#{name}: concatenated Events equal the output bytes"
        end
      end
    end
  end

  private

  def expected_lines(count = WRITES_PER_THREAD)
    %w[a b].flat_map { |name| Array.new(count) { |i| "#{name}#{i}\n" } }
  end

  def assert_concurrent_order(backend, mode)
    Dir.mktmpdir('ct-stdout-order-') do |root|
      count = backend == 'pure' && mode == 'alias' ? PURE_ALIAS_WRITES_PER_THREAD : WRITES_PER_THREAD
      env = { 'WRITE_MODE' => mode, 'WRITES_PER_THREAD' => count.to_s }
      env['YIELD_AFTER_WRITE'] = '1' if mode == 'alias'
      output, events = record(backend, root, CONCURRENT_PROGRAM, env)
      assert_equal output, events, "#{backend}/#{mode}: concatenated Events equal the output bytes"
      lines = output.lines
      assert_equal expected_lines(count).sort, lines.sort, "#{backend}/#{mode}: every write reached stdout once"
      # Refuse a run that cannot show the defect: each thread must have
      # written while the other was still writing.
      first = %w[a b].to_h { |name| [name, lines.index { |line| line.start_with?(name) }] }
      last = %w[a b].to_h { |name| [name, lines.rindex { |line| line.start_with?(name) }] }
      assert first['a'] < last['b'] && first['b'] < last['a'], "#{backend}/#{mode}: the two threads wrote concurrently"
    end
  end

  # Run +source+ under +backend+ and return [stdout bytes, concatenated
  # stdout Event contents in recorded order]. A run still going after
  # +deadline+ seconds is killed and fails the test, so a hang is reported
  # rather than stalling the suite.
  def record(backend, root, source, env, deadline: 600)
    program = File.join(root, 'program.rb')
    File.write(program, source)
    gem = backend == 'pure' ? 'codetracer-pure-ruby-recorder' : 'codetracer-ruby-recorder'
    recorder = File.expand_path("../gems/#{gem}/bin/#{gem}", __dir__)
    output_dir = File.join(root, backend)
    env = { 'WRITES_PER_THREAD' => WRITES_PER_THREAD.to_s,
            'YIELD_AFTER_WRITE' => backend == 'native' ? '1' : '0' }.merge(env)
    stdout, stderr, status = run_with_deadline(env, [RbConfig.ruby, recorder, '--out-dir', output_dir, program],
                                               deadline, backend)
    assert status.success?, "#{backend}: #{stderr}"
    [stdout, recorded_stdout(backend, output_dir)]
  end

  def run_with_deadline(env, command, deadline, label)
    out_reader, out_writer = IO.pipe
    err_reader, err_writer = IO.pipe
    pid = Process.spawn(env, *command, out: out_writer, err: err_writer)
    [out_writer, err_writer].each(&:close)
    drains = [out_reader, err_reader].map { |reader| Thread.new { reader.read } }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until (status = Process.wait2(pid, Process::WNOHANG)&.last)
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > deadline
        Process.kill(:KILL, pid)
        Process.wait(pid)
        flunk "#{label}: the recorded run did not finish within #{deadline}s (hung)"
      end
      sleep 0.05
    end
    stdout, stderr = drains.map { |drain| Utf8IO.text(drain.value) }
    [stdout, stderr, status]
  ensure
    [out_reader, err_reader].each { |reader| reader&.close unless reader&.closed? }
  end

  def recorded_stdout(backend, output_dir)
    writes =
      if backend == 'pure'
        JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
            .filter_map { |event| event['Event'] }
            .select { |event| event['kind'] == 0 }
            .map { |event| event.fetch('content') }
      else
        container = Dir[File.join(output_dir, '**', '*.ct')].fetch(0)
        decoded, diagnostics, status = Utf8IO.capture3(CtPrintSupport::CT_PRINT, '--full', container)
        assert status.success?, diagnostics
        JSON.parse(decoded).fetch('events')
            .select { |event| event['kind'] == 'io' && event['io_kind'] == 'Write' }
            .map { |event| event.fetch('text') }
      end
    refute_empty writes, "#{backend}: stdout Events were recorded"
    writes.join
  end
end
