# SPDX-License-Identifier: MIT

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'rbconfig'
require_relative '../gems/codetracer-pure-ruby-recorder/lib/codetracer/kernel_patches'

class MockTracer
  attr_reader :events, :name

  def initialize(name = "tracer")
    @events = []
    @name = name
  end

  def record_event(path, lineno, content)
    @events << { path: path, lineno: lineno, content: content }
  end

  def clear_events
    @events = []
  end
end

class TestKernelPatches < Minitest::Test
  def setup
    @tracer1 = MockTracer.new("tracer1")
    @tracer2 = MockTracer.new("tracer2")
    CodeTracer::KernelPatches.reset
  end

  def teardown
    CodeTracer::KernelPatches.reset
    assert_empty CodeTracer::KernelPatches.class_variable_get(:@@tracers), "Tracers should be empty after teardown"
  end

  def test_patching_and_basic_event_recording
    CodeTracer::KernelPatches.install(@tracer1)

    expected_line_p = __LINE__; p 'hello'
    expected_line_puts = __LINE__; puts 'world'
    expected_line_print = __LINE__; print 'test'

    assert_equal 3, @tracer1.events.size

    event_p = @tracer1.events[0]
    assert_equal __FILE__, event_p[:path]
    assert_equal expected_line_p, event_p[:lineno]
    assert_equal "\"hello\"\n", event_p[:content] # p uses inspect

    event_puts = @tracer1.events[1]
    assert_equal __FILE__, event_puts[:path]
    assert_equal expected_line_puts, event_puts[:lineno]
    assert_equal "world\n", event_puts[:content]

    event_print = @tracer1.events[2]
    assert_equal __FILE__, event_print[:path]
    assert_equal expected_line_print, event_print[:lineno]
    assert_equal "test", event_print[:content]

    CodeTracer::KernelPatches.uninstall(@tracer1)
  end

  def test_multiple_tracers
    CodeTracer::KernelPatches.install(@tracer1)
    CodeTracer::KernelPatches.install(@tracer2)

    expected_line_multi = __LINE__; p 'multitest'

    assert_equal 1, @tracer1.events.size
    assert_equal 1, @tracer2.events.size

    event1_multi = @tracer1.events.first
    assert_equal __FILE__, event1_multi[:path]
    assert_equal expected_line_multi, event1_multi[:lineno]
    assert_equal "\"multitest\"\n", event1_multi[:content]

    event2_multi = @tracer2.events.first
    assert_equal __FILE__, event2_multi[:path]
    assert_equal expected_line_multi, event2_multi[:lineno]
    assert_equal "\"multitest\"\n", event2_multi[:content]

    CodeTracer::KernelPatches.uninstall(@tracer1)
    @tracer1.clear_events
    @tracer2.clear_events

    expected_line_one_left = __LINE__; p 'one left'

    assert_empty @tracer1.events, "Tracer1 should have no events after being uninstalled"
    assert_equal 1, @tracer2.events.size

    event2_one_left = @tracer2.events.first
    assert_equal __FILE__, event2_one_left[:path]
    assert_equal expected_line_one_left, event2_one_left[:lineno]
    assert_equal "\"one left\"\n", event2_one_left[:content]

    CodeTracer::KernelPatches.uninstall(@tracer2)
  end

  def test_restoration_of_original_methods
    CodeTracer::KernelPatches.install(@tracer1)
    CodeTracer::KernelPatches.uninstall(@tracer1)

    # To truly test restoration, we'd capture stdout. Here, we focus on the tracer not being called.
    # If KernelPatches is working, uninstalling the last tracer should remove the patches.
    p 'original restored' # This line's output will go to actual stdout

    assert_empty @tracer1.events, "Tracer should not record events after being uninstalled and patches removed"
  end

  def test_reset_removes_all_tracers_and_restores_methods
    CodeTracer::KernelPatches.install(@tracer1)
    CodeTracer::KernelPatches.install(@tracer2)

    CodeTracer::KernelPatches.reset

    assert_empty CodeTracer::KernelPatches.class_variable_get(:@@tracers), "No tracers should remain after reset"

    p 'after reset'

    assert_empty @tracer1.events, "Tracer1 should not record after reset"
    assert_empty @tracer2.events, "Tracer2 should not record after reset"

    assert_equal Kernel.instance_method(:codetracer_original_p), Kernel.instance_method(:p)
    assert_equal Kernel.instance_method(:codetracer_original_puts), Kernel.instance_method(:puts)
    assert_equal Kernel.instance_method(:codetracer_original_print), Kernel.instance_method(:print)
  end

  def test_correct_event_arguments
    CodeTracer::KernelPatches.install(@tracer1)

    arg_obj = { key: "value", number: 123 }

    expected_line_p_detailed = __LINE__; p "detailed_p", arg_obj
    expected_line_puts_detailed = __LINE__; puts "detailed_puts", arg_obj.to_s
    expected_line_print_detailed = __LINE__; print "detailed_print", arg_obj.to_s

    assert_equal 3, @tracer1.events.size

    event_p = @tracer1.events[0]
    assert_equal __FILE__, event_p[:path], "Path for p mismatch"
    assert_equal expected_line_p_detailed, event_p[:lineno], "Line number for p mismatch"
    # p calls inspect on each argument and joins with newline if multiple, but here it's one string then obj
    assert_equal "\"detailed_p\"\n{key: \"value\", number: 123}\n", event_p[:content], "Content for p mismatch"


    event_puts = @tracer1.events[1]
    assert_equal __FILE__, event_puts[:path], "Path for puts mismatch"
    assert_equal expected_line_puts_detailed, event_puts[:lineno], "Line number for puts mismatch"
    # puts calls to_s on each argument and prints each on a new line
    assert_equal "detailed_puts\n{key: \"value\", number: 123}\n", event_puts[:content], "Content for puts mismatch"


    event_print = @tracer1.events[2]
    assert_equal __FILE__, event_print[:path], "Path for print mismatch"
    assert_equal expected_line_print_detailed, event_print[:lineno], "Line number for print mismatch"
    # print calls to_s on each argument and prints them sequentially
    assert_equal "detailed_print{key: \"value\", number: 123}", event_print[:content], "Content for print mismatch"

    CodeTracer::KernelPatches.uninstall(@tracer1)
  end

  # A Kernel output method converts each argument exactly once, as the
  # unrecorded method does, so an argument whose conversion itself writes to
  # stdout leaves the same bytes on stdout, and the recorded output Events
  # concatenate to exactly those bytes.
  class StdoutWritingValue
    def to_s
      $stdout.write('inner')
      'outer'
    end
  end

  # Standard output is descriptor 1, not whatever `$stdout` holds, so the
  # output is captured there: descriptor 1 is pointed at a pipe for the
  # block (`STDOUT.reopen`, which is `dup2`) and restored afterwards. A
  # thread drains the pipe meanwhile, so a large output cannot fill it.
  def at_descriptor_one(writer)
    saved = STDOUT.dup
    STDOUT.flush
    STDOUT.reopen(writer)
    begin
      yield
    ensure
      STDOUT.flush
      STDOUT.reopen(saved)
      saved.close
    end
  end

  def captured_stdout(&block)
    reader, writer = IO.pipe
    drain = Thread.new { reader.read }
    begin
      at_descriptor_one(writer, &block)
    ensure
      writer.close
    end
    drain.value
  ensure
    reader&.close
  end

  def test_kernel_puts_converts_each_argument_once
    unrecorded = captured_stdout { puts StdoutWritingValue.new }
    CodeTracer::KernelPatches.install(@tracer1)
    recorded = captured_stdout { puts StdoutWritingValue.new }
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_equal "innerouter\n", unrecorded
    assert_equal unrecorded, recorded, 'recorded run printed different bytes'
    assert_equal recorded, @tracer1.events.map { |e| e[:content] }.join,
                 'output Events do not concatenate to the printed bytes'
  end

  def test_explicit_stdout_puts_converts_each_argument_once
    unrecorded = captured_stdout { $stdout.puts StdoutWritingValue.new }
    CodeTracer::KernelPatches.install(@tracer1)
    recorded = captured_stdout { $stdout.puts StdoutWritingValue.new }
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_equal unrecorded, recorded
    assert_equal recorded, @tracer1.events.map { |e| e[:content] }.join
  end

  # The rest of this file holds the recorder's stdout invariants beyond the
  # single-argument case above: a recorded run writes the bytes an
  # unrecorded run writes, every user conversion runs once, and the output
  # Events concatenate to those bytes, in order.

  # Writes to stdout from its conversion, and counts how often it is
  # converted.
  class CountingWriter
    attr_reader :conversions

    def initialize(name)
      @name = name
      @conversions = 0
    end

    def to_s
      @conversions += 1
      $stdout.write("<#{@name}>")
      @name
    end

    def inspect
      @conversions += 1
      $stdout.write("<#{@name}>")
      "##{@name}"
    end
  end

  # Responds to to_ary, which is how puts recognises a list.
  class ListLike
    def initialize(*items)
      @items = items
    end

    def to_ary
      @items
    end
  end

  def recorded_contents(tracer = @tracer1)
    tracer.events.map { |e| e[:content] }.join('')
  end

  # Runs +block+ (given the values from +make+) unrecorded and recorded,
  # and checks the three invariants. Returns the recorded output.
  def assert_recording_transparent(make, &block)
    unrecorded_values = make.call
    unrecorded = captured_stdout { block.call(*unrecorded_values) }
    recorded_values = make.call
    CodeTracer::KernelPatches.install(@tracer1)
    begin
      recorded = captured_stdout { block.call(*recorded_values) }
    ensure
      CodeTracer::KernelPatches.uninstall(@tracer1)
    end
    assert_equal unrecorded, recorded, 'recorded run printed different bytes'
    unrecorded_values.zip(recorded_values).each do |plain, traced|
      next unless plain.respond_to?(:conversions)

      assert_equal plain.conversions, traced.conversions, 'a conversion ran a different number of times'
    end
    assert_equal recorded, recorded_contents, 'output Events do not concatenate to the printed bytes'
    recorded
  end

  def test_multiple_arguments_keep_ruby_write_order
    make = -> { [CountingWriter.new('a'), CountingWriter.new('b')] }
    assert_equal "<a>a\n<b>b\n", assert_recording_transparent(make) { |a, b| puts a, b }
    @tracer1.clear_events
    assert_equal "x\n<b>b\n", assert_recording_transparent(make) { |_a, b| puts 'x', b }
    @tracer1.clear_events
    assert_equal '<a>a<b>b', assert_recording_transparent(make) { |a, b| print a, b }
    @tracer1.clear_events
    assert_equal "x<b>b", assert_recording_transparent(make) { |_a, b| print 'x', b }
    @tracer1.clear_events
    assert_equal "<a>#a\n<b>#b\n", assert_recording_transparent(make) { |a, b| p a, b }
    @tracer1.clear_events
    assert_equal "\"x\"\n<b>#b\n", assert_recording_transparent(make) { |_a, b| p 'x', b }
  end

  def test_one_event_per_call_without_nested_output
    CodeTracer::KernelPatches.install(@tracer1)
    captured_stdout do
      puts 'a', 'b', ['c', ['d']]
      print 'e', 'f'
      p 'g', :h
    end
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_equal(["a\nb\nc\nd\n", 'ef', "\"g\"\n:h\n"], @tracer1.events.map { |e| e[:content] })
  end

  def test_puts_arrays_and_to_ary
    make = -> { [CountingWriter.new('a')] }
    assert_recording_transparent(make) { |a| puts [a, ['x', a]], ListLike.new('y', a) }
    @tracer1.clear_events
    recursive = ['r']
    recursive << recursive
    assert_equal "r\n[...]\n", assert_recording_transparent(-> { [] }) { puts recursive }
    @tracer1.clear_events
    assert_equal "\nend\n", assert_recording_transparent(-> { [] }) { puts; puts []; puts [[], []]; puts "end\n" }
    assert_equal ["\n", "end\n"], @tracer1.events.map { |e| e[:content] }, 'an empty array writes nothing'
  end

  def test_print_separators_and_terminator
    verbose = $VERBOSE
    $VERBOSE = nil # assigning $, and $\ is deprecated
    separator = $,
    terminator = $\
    $, = '-'
    $\ = "!\n"
    make = -> { [CountingWriter.new('a'), CountingWriter.new('b')] }
    assert_equal "x-<b>b-c!\n", assert_recording_transparent(make) { |_a, b| print 'x', b, 'c' }
    @tracer1.clear_events
    assert_equal 'yz', assert_recording_transparent(-> { [] }) { $stdout.write('y', 'z') }
  ensure
    $, = separator
    $\ = terminator
    $VERBOSE = verbose
  end

  def test_p_returns_its_arguments_and_inspects_once
    a = CountingWriter.new('a')
    CodeTracer::KernelPatches.install(@tracer1)
    results = nil
    captured_stdout { results = [p, p(a), p(a, 'b')] }
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_nil results[0]
    assert_same a, results[1]
    assert_equal [a, 'b'], results[2]
    assert_equal 2, a.conversions
  end

  def test_conversion_error_writes_the_arguments_before_it
    bad = Object.new
    def bad.to_s = raise(ArgumentError, 'conversion-control')
    make = -> { [] }
    assert_recording_transparent(make) do
      puts 'before', bad
    rescue ArgumentError => e
      assert_equal 'conversion-control', e.message
    end
  end

  def test_syswrite_records_the_bytes_written
    make = -> { [CountingWriter.new('a')] }
    assert_equal '<a>a', assert_recording_transparent(make) { |a| assert_equal 1, $stdout.syswrite(a) }
    assert_equal(['<a>', 'a'], @tracer1.events.map { |e| e[:content] })
  end

  # write_nonblock may write only part of its argument; the Event holds that
  # part, and a write that writes nothing records nothing.
  def test_write_nonblock_records_the_bytes_written
    # Nothing drains the pipe here: it has to fill up.
    reader, writer = IO.pipe
    payload = 'x' * (4 * 1024 * 1024)
    written = again = nil
    CodeTracer::KernelPatches.install(@tracer1)
    begin
      at_descriptor_one(writer) do
        written = $stdout.write_nonblock(payload)
        again = $stdout.write_nonblock(payload, exception: false)
        assert_raises(IO::WaitWritable) { $stdout.write_nonblock(payload) }
      end
    ensure
      CodeTracer::KernelPatches.uninstall(@tracer1)
    end
    writer.close
    printed = reader.read
    reader.close
    assert_operator written, :<, payload.bytesize, 'the pipe accepted the whole payload; the test needs a partial write'
    assert_equal :wait_writable, again
    assert_equal written, printed.bytesize
    assert_equal([printed], @tracer1.events.map { |e| e[:content] })
  end

  # A tracer that is slow to record, so that without a lock held across a
  # write and its Event another thread's write lands in between.
  class SlowTracer < MockTracer
    def record_event(path, lineno, content)
      sleep 0.001
      super
    end
  end

  def test_concurrent_writes_record_events_in_write_order
    tracer = SlowTracer.new
    CodeTracer::KernelPatches.install(tracer)
    printed = captured_stdout do
      threads = 4.times.map do |t|
        Thread.new do
          10.times do |i|
            case i % 3
            when 0 then puts "puts #{t}.#{i}"
            when 1 then $stdout.write("write #{t}.#{i}\n")
            else $stdout.syswrite("syswrite #{t}.#{i}\n")
            end
          end
        end
      end
      threads.each(&:join)
    end
    CodeTracer::KernelPatches.uninstall(tracer)
    assert_equal 40, printed.lines.size
    assert_equal printed, recorded_contents(tracer)
  end

  # A signal handler cannot take a lock; output from one is still written
  # and recorded.
  def test_output_from_a_signal_handler
    skip 'no SIGUSR2 on this platform' unless Signal.list.key?('USR2')
    CodeTracer::KernelPatches.install(@tracer1)
    previous = nil
    printed = captured_stdout do
      previous = trap('USR2') { puts 'from trap'; $stdout.write("write from trap\n") }
      Process.kill('USR2', Process.pid)
      # Bounded, so that a handler that never runs fails the test below
      # instead of hanging the suite.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep 0.01 until @tracer1.events.size >= 2 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_equal "from trap\nwrite from trap\n", printed
    assert_equal printed, recorded_contents
  ensure
    trap('USR2', previous || 'DEFAULT')
  end

  # The production recorder carries the same patches as this oracle.
  def test_both_recorders_carry_the_same_kernel_patches
    gems = File.expand_path('../gems', __dir__)
    assert_equal File.read(File.join(gems, 'codetracer-pure-ruby-recorder/lib/codetracer/kernel_patches.rb')),
                 File.read(File.join(gems, 'codetracer-ruby-recorder/lib/codetracer/kernel_patches.rb'))
  end

  # --- No user code under the recorder's lock --------------------------------

  PURE_PATCHES = File.expand_path('../gems/codetracer-pure-ruby-recorder/lib/codetracer/kernel_patches', __dir__)

  # Runs +body+ in a child Ruby whose descriptor 1 is a pipe, recorded when
  # +record+ is true, and returns what it printed and the Events it recorded.
  # A child that is still running after +deadline+ seconds is killed and
  # fails the test: the defects these tests guard against hang.
  def run_child(body, record:, deadline: 20)
    Dir.mktmpdir('ct-kernel-patches-') do |dir|
      events_path = File.join(dir, 'events.json')
      errors_path = File.join(dir, 'stderr.txt')
      script = <<~RUBY
        require 'json'
        require #{PURE_PATCHES.dump}
        events = []
        tracer = Object.new
        tracer.define_singleton_method(:record_event) { |_path, _line, content| events << content }
        CodeTracer::KernelPatches.install(tracer) if #{record}
        #{body}
        STDOUT.flush
        CodeTracer::KernelPatches.reset
        File.write(#{events_path.dump}, JSON.generate(events))
      RUBY
      reader, writer = IO.pipe
      pid = Process.spawn(RbConfig.ruby, '-e', script, out: writer, err: errors_path)
      writer.close
      drain = Thread.new { reader.read }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      until (status = Process.wait2(pid, Process::WNOHANG)&.last)
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > deadline
          Process.kill(:KILL, pid)
          Process.wait(pid)
          flunk "#{record ? 'recorded' : 'unrecorded'} run did not finish within #{deadline}s (hung)"
        end
        sleep 0.02
      end
      printed = drain.value
      reader.close
      assert status.success?, "#{record ? 'recorded' : 'unrecorded'} run failed: #{File.read(errors_path)}"
      [printed, JSON.parse(File.read(events_path))]
    end
  end

  def assert_child_transparent(body)
    unrecorded, = run_child(body, record: false)
    recorded, events = run_child(body, record: true)
    assert_equal unrecorded, recorded, 'recorded run printed different bytes'
    assert_equal recorded, events.join(''), 'output Events do not concatenate to the printed bytes'
    recorded
  end

  # `$stdout` is a plain object whose `write` waits for another thread that
  # prints. It is not on descriptor 1, so nothing of it is recorded, and its
  # `write` must not run under a lock the other thread's `puts` also needs.
  def test_custom_stdout_object_runs_outside_the_lock
    body = <<~'RUBY'
      # Kernel#puts, as the program's top level calls it: inside `write` a
      # bare `puts` would be the receiver's own.
      MAIN = self
      relay = Object.new
      relay.instance_variable_set(:@depth, 0)
      def relay.write(*chunks)
        if @depth.zero?
          @depth += 1
          Thread.new { MAIN.send(:puts, 'x') }.join
          @depth -= 1
        end
        STDOUT.write(*chunks)
      end
      def relay.puts(*lines) = lines.each { |line| write("#{line}\n") }
      $stdout = relay
      puts 'a'
      $stdout = STDOUT
    RUBY
    assert_equal "x\na\n", assert_child_transparent(body)
  end

  # The same on descriptor 1: an IO subclass whose own `write` waits for
  # another thread's `puts`. Its `write` is user code; the recorder calls
  # it outside its lock and records the writes it makes.
  def test_stdout_io_subclass_write_runs_outside_the_lock
    body = <<~'RUBY'
      MAIN = self
      class Relay < IO
        def write(*chunks)
          @depth ||= 0
          if @depth.zero?
            @depth += 1
            Thread.new { MAIN.send(:puts, 'x') }.join
            @depth -= 1
          end
          super
        end
      end
      $stdout = Relay.for_fd(1, autoclose: false)
      puts 'a'
      print 'b', "\n"
      $stdout.flush
      $stdout = STDOUT
    RUBY
    # `print` writes each argument with its own `write`, so each waits for
    # its own thread's line.
    assert_equal "x\na\nx\nbx\n\n", assert_child_transparent(body)
  end

  # --- A low-level write of 0 bytes records nothing ---------------------------

  # `syswrite` and `write_nonblock` record exactly the bytes they report
  # written, so one that writes nothing records no Event. (A Kernel call
  # still records one Event, even an empty one: `print ''`.)
  def test_zero_byte_low_level_writes_record_nothing
    CodeTracer::KernelPatches.install(@tracer1)
    printed = captured_stdout do
      assert_equal 0, $stdout.syswrite('')
      assert_equal 0, $stdout.write_nonblock('')
      assert_equal 2, $stdout.syswrite('ab')
      print ''
    end
    CodeTracer::KernelPatches.uninstall(@tracer1)
    assert_equal 'ab', printed
    assert_equal(['ab', ''], @tracer1.events.map { |e| e[:content] })
  end

  # --- Output from another thread or fiber during a conversion ----------------

  # Ruby writes `puts`'s first argument before it converts the second, so
  # what the second's `to_s` prints from another thread or from a fiber
  # comes after it.
  class ElsewhereWriter
    def initialize(how)
      @how = how
    end

    def to_s
      case @how
      when :thread then Thread.new { $stdout.write 'T' }.join
      when :fiber then Enumerator.new { |y| $stdout.write 'F'; y << 1 }.next
      end
      'b'
    end
  end

  def test_output_from_another_thread_or_fiber_keeps_ruby_order
    assert_equal "a\nTb\n", assert_recording_transparent(-> { [ElsewhereWriter.new(:thread)] }) { |v| puts 'a', v }
    @tracer1.clear_events
    assert_equal "a\nFb\n", assert_recording_transparent(-> { [ElsewhereWriter.new(:fiber)] }) { |v| puts 'a', v }
  end

  # --- One lock for descriptor 1 ----------------------------------------------

  # Slow to record only thread `a`'s writes: `a` writes, then stays in its
  # Event while `b` writes. With a lock per IO object, `b` writing through a
  # different object than `a` would write and record during that pause, and
  # the Events would come out in the opposite order to the bytes.
  class SlowForATracer < MockTracer
    def record_event(path, lineno, content)
      sleep 0.005 if content.start_with?('a')
      super
    end
  end

  # `STDOUT` and `IO.new(1)` are distinct objects on the same descriptor;
  # writes through both are ordered by the one stdout lock.
  def test_writes_through_distinct_objects_on_descriptor_one_record_in_byte_order
    tracer = SlowForATracer.new
    CodeTracer::KernelPatches.install(tracer)
    printed = captured_stdout do
      alias_out = IO.new(1, autoclose: false)
      refute alias_out.equal?(STDOUT)
      [STDOUT, alias_out].each { |io| io.sync = true }
      gate = Queue.new
      writers = { 'a' => STDOUT, 'b' => alias_out }.map do |name, io|
        Thread.new do
          gate.pop
          20.times do |i|
            io.write("#{name}#{i}\n")
            Thread.pass
          end
        end
      end
      2.times { gate << true }
      writers.each(&:join)
    end
    CodeTracer::KernelPatches.uninstall(tracer)
    assert_equal 40, printed.lines.size
    assert_equal printed, recorded_contents(tracer)
  end

  # --- Stopping takes the stdout lock -----------------------------------------

  # A tracer that, on its +pause_at+-th Event, tells the test it is
  # recording (`paused`) and then pauses before appending the Event. The
  # test stops recording at exactly that moment: a write's Event is in
  # progress. A stop that does not wait for the stdout lock returns while
  # the Event is still to be appended, so it arrives after the stop.
  class PausingTracer < MockTracer
    attr_reader :paused

    def initialize(name, pause_at)
      super(name)
      @pause_at = pause_at
      @paused = Queue.new
    end

    def record_event(path, lineno, content)
      if events.size == @pause_at && @paused.empty?
        @paused << true
        sleep 0.05
      end
      super
    end
  end

  # Once `uninstall` returns, no Event reaches the removed tracer, and the
  # Events it recorded are a prefix of the bytes the writing thread wrote.
  # Repeated for a second session in the same process.
  def test_uninstall_while_another_thread_writes_records_nothing_after_it_returns
    2.times do |session|
      tracer = PausingTracer.new("session-#{session}", 200)
      written = 0
      done = false
      at_stop = nil
      printed = captured_stdout do
        CodeTracer::KernelPatches.install(tracer)
        writer = Thread.new do
          until done
            $stdout.write "s#{session}-#{written}\n"
            written += 1
          end
        end
        tracer.paused.pop
        CodeTracer::KernelPatches.uninstall(tracer)
        at_stop = tracer.events.map { |event| event[:content] }
        target = written + 200
        Thread.pass until written >= target
        done = true
        writer.join
      end

      refute_empty at_stop, "session #{session}: Events were recorded before stop"
      assert_equal at_stop, tracer.events.map { |event| event[:content] },
                   "session #{session}: no Event after uninstall returned"
      assert printed.start_with?(at_stop.join), "session #{session}: Events are a prefix of the output"
      assert_operator at_stop.join.length, :<, printed.length, "session #{session}: writes continued after stop"
    end
  end

  # A signal handler cannot take a lock, and `uninstall` takes the stdout
  # lock: stopping from a `trap` block must still work, and what the block
  # printed before stopping is recorded.
  def test_uninstall_from_a_signal_handler
    skip 'no SIGUSR2 on this platform' unless Signal.list.key?('USR2')
    CodeTracer::KernelPatches.install(@tracer1)
    previous = nil
    errors = []
    printed = captured_stdout do
      previous = trap('USR2') do
        puts 'from trap'
        CodeTracer::KernelPatches.uninstall(@tracer1)
      rescue StandardError => error
        errors << error
      end
      Process.kill('USR2', Process.pid)
      # Bounded, so that a handler that never runs fails the test below
      # instead of hanging the suite.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until errors.any? || CodeTracer::KernelPatches.class_variable_get(:@@tracers).empty? ||
            Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end
    assert_empty errors
    assert_empty CodeTracer::KernelPatches.class_variable_get(:@@tracers), 'the handler stopped recording'
    assert_equal "from trap\n", printed
    assert_equal printed, recorded_contents
  ensure
    trap('USR2', previous || 'DEFAULT')
  end
end
