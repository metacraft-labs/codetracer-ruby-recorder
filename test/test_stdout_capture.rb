# frozen_string_literal: true

# Real Ruby subprocesses, production native/pure recorders and production
# ct-print exercise standard IO. No runtime, IO or recorder is mocked.
require 'minitest/autorun'
require 'open3'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'
require 'timeout'
require_relative 'utf8_io'
require_relative 'ct_print_support'

class StdoutCaptureTest < Minitest::Test
  def test_real_stdio_preserves_conversion_returns_errors_and_thread_guards
    Dir.mktmpdir('ct-stdout-control-') do |root|
      program = File.join(root, 'stdio.rb')
      File.write(program, <<~'RUBY')
        class OutputValue
          def identity_probe(label)
            identity = Object.instance_method(:to_s).bind_call(self)
            File.write(File.join(__dir__, 'identities.txt'), "#{label}\t#{identity}\n", mode: 'a')
            label
          end

          def self.check_identities
            @@first = new
            @@second = new
            @@first.identity_probe('first')
            @@second.identity_probe('second')
            @@first.identity_probe('first-again')
          end

          def to_s
            $stderr.write "CONVERSION\n"
            'coerced'
          end
        end
        File.write(File.join(__dir__, 'identities.txt'), '')
        OutputValue.check_identities
        class ReceiverOverride < OutputValue
          def class
            raise 'user receiver.class was invoked'
          end
          def self.name
            raise 'user class.name was invoked'
          end
        end
        ReceiverOverride.new.identity_probe('override')
        def identity_probe(label)
          actual_main = Binding.instance_method(:receiver).bind_call(TOPLEVEL_BINDING)
          raise 'main identity changed' unless BasicObject.instance_method(:equal?).bind_call(self, actual_main)
          File.write(File.join(__dir__, 'identities.txt'), "#{label}\tmain\n", mode: 'a')
          label
        end
        GC.start
        GC.compact
        identity_probe('main-after-gc')
        class BadOutputValue
          def to_s
            raise 'conversion-control'
          end
        end
        puts 'kernel'
        # Converted once, and written between the arguments as Ruby writes it.
        class SelfPrinting
          def to_s
            $stdout.write 'inner-'
            'outer'
          end
        end
        puts 'kernel-a', SelfPrinting.new
        $stdout.flush
        raise 'syswrite return changed' unless $stdout.syswrite("syswrite\n") == 9
        $stdout.puts ['array-a', 'array-b']
        $stdout.print 'prefix:'
        raise 'write return changed' unless $stdout.write(OutputValue.new) == 7
        $stdout.write "\n"
        begin
          $stdout.write(BadOutputValue.new)
          raise 'missing conversion error'
        rescue RuntimeError => error
          raise unless error.message == 'conversion-control'
        end
        first = Thread.new { $stdout.write "thread-a\n" }
        first.join
        second = Thread.new { $stdout.write "thread-b\n" }
        second.join
        File.open(File.join(__dir__, 'other-stream.txt'), 'w') { |file| file.write 'not-stdout' }
        $stderr.write "STDERR-CONTROL\n"
      RUBY
      baseline, baseline_error, status = Utf8IO.capture3(RbConfig.ruby, program)
      assert status.success?, baseline_error
      assert_equal "kernel\nkernel-a\ninner-outer\nsyswrite\narray-a\narray-b\nprefix:coerced\nthread-a\nthread-b\n", baseline
      %w[pure native].each do |backend|
        gem = backend == 'pure' ? 'codetracer-pure-ruby-recorder' : 'codetracer-ruby-recorder'
        recorder = File.expand_path("../gems/#{gem}/bin/#{gem}", __dir__)
        output_dir = File.join(root, backend)
        stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, recorder, '--out-dir', output_dir, program)
        assert result.success?, "#{backend}: #{stderr}"
        assert_equal baseline, stdout, "#{backend}: original output and no duplicate delegation"
        assert_equal 1, stderr.lines.count { |line| line.chomp == 'CONVERSION' }, "#{backend}: one conversion"
        assert_equal 1, stderr.lines.count { |line| line.chomp == 'STDERR-CONTROL' }, "#{backend}: stderr unchanged"
        identities = Utf8IO.readlines(File.join(root, 'identities.txt'), chomp: true).map { |line| line.split("\t", 2) }.to_h
        assert_equal identities.fetch('first'), identities.fetch('first-again'), 'same receiver alias'
        refute_equal identities.fetch('first'), identities.fetch('second'), 'distinct receivers retain identity'
        if backend == 'pure'
          events = JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
          assert_identity_renderings(events, identities, backend)
          writes = events.filter_map { |event| event['Event'] }.select { |event| event['kind'] == 0 }
          assert_equal baseline, writes.map { |event| event.fetch('content') }.join
          assert(writes.all? { |event| event.fetch('metadata') == '' })
        else
          ct_print = ENV['CT_PRINT'] || File.expand_path('../../codetracer-trace-format-nim/ct-print', __dir__)
          container = Dir[File.join(output_dir, '**', '*.ct')].fetch(0)
          decoded, diagnostics, decoded_status = Utf8IO.capture3(ct_print, '--full', container)
          assert decoded_status.success?, diagnostics
          bundle = JSON.parse(decoded)
          assert_identity_renderings(bundle, identities, backend)
          writes = bundle.fetch('events').select { |event| event['kind'] == 'io' && event['io_kind'] == 'Write' }
          assert_equal baseline, writes.map { |event| event.fetch('text') }.join
          # Canonical full JSON omits precisely empty metadata (Nim addEventMetadata).
          # Any emitted metadata field here signals unexpected nonempty recorder data.
          assert(writes.all? { |event| !event.key?('metadata') })
        end
        assert_equal 'not-stdout', Utf8IO.read(File.join(root, 'other-stream.txt'))
      end
    end
  end

  BACKENDS = %w[pure native].freeze

  # `IO#syswrite` and `IO#write_nonblock` hand bytes to the descriptor without
  # calling `IO#write` (CRuby `rb_io_syswrite` / `io_write_nonblock`,
  # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-syswrite and
  # https://docs.ruby-lang.org/en/3.4/IO.html#method-i-write_nonblock), so they
  # are intercepted in their own right: one Event per call on the stdout
  # receiver, carrying exactly the bytes the call reports written, and none for
  # a call that reports no byte written (it returns 0, or raises). `$stdout.write`
  # is the control that was already captured.
  def test_syswrite_and_write_nonblock_record_one_event_per_call_with_the_written_bytes
    Dir.mktmpdir('ct-stdout-syswrite-') do |root|
      program = File.join(root, 'syswrite.rb')
      File.write(program, <<~'RUBY')
        class Coerced
          def to_s
            $stderr.write "CONVERSION\n"
            "c\n"
          end
        end
        class BadValue
          def to_s
            raise 'conversion-control'
          end
        end
        raise 'syswrite return changed' unless $stdout.syswrite("a\n") == 2
        raise 'write_nonblock return changed' unless $stdout.write_nonblock("b\n") == 2
        raise 'syswrite conversion changed' unless $stdout.syswrite(Coerced.new) == 2
        raise 'write_nonblock conversion changed' unless $stdout.write_nonblock(Coerced.new, exception: false) == 2
        # Zero bytes written: no Event.
        raise 'empty syswrite changed' unless $stdout.syswrite('') == 0
        raise 'empty write_nonblock changed' unless $stdout.write_nonblock('', exception: false) == 0
        # A call that raises: no Event, and the error is the original one.
        %i[syswrite write_nonblock].each do |method|
          begin
            $stdout.public_send(method, BadValue.new)
            raise "missing #{method} conversion error"
          rescue RuntimeError => error
            raise unless error.message == 'conversion-control'
          end
        end
        begin
          $stdout.syswrite
          raise 'missing syswrite arity error'
        rescue ArgumentError
        end
        $stdout.write "d\n"
      RUBY
      baseline, baseline_error, status = Utf8IO.capture3(RbConfig.ruby, program)
      assert status.success?, baseline_error
      assert_equal "a\nb\nc\nc\nd\n", baseline
      BACKENDS.each do |backend|
        output_dir = File.join(root, backend)
        stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, recorder_bin(backend), '--out-dir', output_dir, program)
        assert result.success?, "#{backend}: #{stderr}"
        assert_equal baseline, stdout, "#{backend}: original output"
        assert_equal 2, stderr.lines.count { |line| line.chomp == 'CONVERSION' }, "#{backend}: one conversion per call"
        assert_equal ["a\n", "b\n", "c\n", "c\n", "d\n"], recorded_stdout_writes(backend, output_dir),
                     "#{backend}: one Event per syswrite/write_nonblock/write call that wrote bytes"
      end
    end
  end

  # A nonblocking stdout pipe that fills up: `write_nonblock` writes a prefix of
  # its buffer, then reports `:wait_writable` (`exception: false`) or raises
  # `IO::WaitWritable`; once the reader closes the pipe, `syswrite` and
  # `write_nonblock` raise `Errno::EPIPE`. Only the written bytes are recorded.
  def test_partial_and_failed_nonblocking_stdout_writes_record_only_the_written_bytes
    Dir.mktmpdir('ct-stdout-nonblock-') do |root|
      program = File.join(root, 'nonblock.rb')
      File.write(program, <<~'RUBY')
        require 'io/nonblock'
        require 'json'
        chunk = (('a'..'z').to_a.join * 400)[0, 10_000]
        results = []
        $stdout.nonblock = true
        loop do
          written = $stdout.write_nonblock(chunk, exception: false)
          results << written
          break if written == :wait_writable
          raise 'stdout pipe never filled' if results.length > 1_000
        end
        begin
          $stdout.write_nonblock(chunk)
          raise 'missing IO::WaitWritable'
        rescue IO::WaitWritable
          results << 'raised'
        end
        $stdout.nonblock = false
        $stderr.write "FULL\n"
        # Blocks until the test drains the pipe.
        results << $stdout.syswrite("after\n")
        results << $stdout.syswrite("end\n")
        # The test closes the pipe, then stdin.
        $stdin.read
        %i[syswrite write_nonblock].each do |method|
          begin
            $stdout.public_send(method, "lost\n")
            raise "missing #{method} EPIPE"
          rescue Errno::EPIPE
            results << 'epipe'
          end
        end
        File.write(File.join(__dir__, 'results.json'), JSON.generate([chunk, results]))
      RUBY
      BACKENDS.each do |backend|
        output_dir = File.join(root, backend)
        output, errors, status = run_until_stdout_closed(recorder_bin(backend), '--out-dir', output_dir, program)
        assert status.success?, "#{backend}: #{errors}"
        chunk, results = JSON.parse(Utf8IO.read(File.join(root, 'results.json')))
        written = results.grep(Integer)
        assert(written.any? { |count| count.positive? && count < chunk.bytesize },
               "#{backend}: the pipe took a partial write (#{results.inspect})")
        assert_includes results, 'wait_writable', "#{backend}: :wait_writable under exception: false"
        assert_equal 1, results.count('raised'), "#{backend}: IO::WaitWritable raised"
        assert_equal 2, results.count('epipe'), "#{backend}: both methods raised EPIPE"
        expected = written[0...-2].select(&:positive?).map { |count| chunk.byteslice(0, count) } + ["after\n", "end\n"]
        assert_equal [6, 4], written.last(2), "#{backend}: blocking syswrite return values"
        # Sizes first, so a failure prints a short diff instead of 60 KB.
        assert_equal expected.join.bytesize, output.bytesize, "#{backend}: bytes that reached the pipe"
        assert expected.join == output, "#{backend}: bytes that reached the pipe"
        writes = recorded_stdout_writes(backend, output_dir)
        assert_equal expected.map(&:bytesize), writes.map(&:bytesize),
                     "#{backend}: one Event per call, with the written prefix only (sizes)"
        assert expected == writes, "#{backend}: one Event per call, with the written prefix only (contents)"
      end
    end
  end

  # `Kernel#p` writes once per argument (CRuby `rb_f_p`,
  # https://docs.ruby-lang.org/en/3.4/Kernel.html#method-i-p), so with no
  # argument it writes nothing and only returns nil. The recorded stdout
  # Events must be the bytes the program printed: none for a bare `p` (not a
  # newline), and its own for the `p 1` after it.
  def test_bare_kernel_p_writes_nothing_and_records_no_event
    assert_recorded_stdout_events('bare-p', <<~'RUBY', ["1\n"])
      result = p
      raise "bare p returned #{result.inspect}" unless result.nil?
      result = p(*[])
      raise "p(*[]) returned #{result.inspect}" unless result.nil?
      result = p 1
      raise "p 1 returned #{result.inspect}" unless result == 1
    RUBY
  end

  # `p` inspects an Array argument whole: `p [1, 2]` writes "[1, 2]\n" and
  # `p []` writes "[]\n". (It is `puts` that writes an Array's elements on
  # lines of their own.) The Event holds what `p` wrote.
  def test_kernel_p_records_an_array_argument_as_it_writes_it
    assert_recorded_stdout_events('array-p', <<~'RUBY', ["[1, 2]\n", "[]\n", "[[3], \"four\"]\n"])
      raise 'p [1, 2] return changed' unless p([1, 2]) == [1, 2]
      raise 'p [] return changed' unless p([]) == []
      raise 'p nested return changed' unless p([[3], 'four']) == [[3], 'four']
    RUBY
  end

  # Runs +source+ unrecorded, then under each recorder. The recorded run must
  # print the same bytes, and its stdout Write Events, in order, must be
  # exactly +events+, whose concatenation is what the unrecorded run printed.
  # Both recorders are compared in one assertion, so that a failure shows the
  # Events of each.
  def assert_recorded_stdout_events(label, source, events)
    Dir.mktmpdir("ct-stdout-#{label}-") do |root|
      program = File.join(root, "#{label}.rb")
      File.write(program, source)
      baseline, baseline_error, status = Utf8IO.capture3(RbConfig.ruby, program)
      assert status.success?, baseline_error
      assert_equal events.join, baseline, 'the expected Events are the bytes an unrecorded run prints'
      recorded = BACKENDS.to_h do |backend|
        output_dir = File.join(root, backend)
        stdout, stderr, result = Utf8IO.capture3(RbConfig.ruby, recorder_bin(backend), '--out-dir', output_dir, program)
        assert result.success?, "#{backend}: #{stderr}"
        assert_equal baseline, stdout, "#{backend}: original output"
        [backend, recorded_stdout_writes(backend, output_dir)]
      end
      assert_equal BACKENDS.to_h { |backend| [backend, baseline] }, recorded.transform_values(&:join),
                   'the stdout Events hold exactly the bytes the program wrote'
      assert_equal BACKENDS.to_h { |backend| [backend, events] }, recorded, 'one Event per write that wrote bytes'
    end
  end

  # Run +command+ with stdout on a pipe nobody reads until the program reports
  # `FULL` on stderr; then drain stdout up to the program's final `end\n` line,
  # close it, and close stdin to let the program try writing to a closed pipe.
  def run_until_stdout_closed(*command)
    Timeout.timeout(300) do
      Open3.popen3(RbConfig.ruby, *command) do |stdin, stdout, stderr, wait|
        stdout.binmode
        errors = +''
        until errors.end_with?("FULL\n")
          line = stderr.gets
          flunk "program ended before filling stdout: #{errors}" if line.nil?
          errors << line
        end
        output = +''.b
        output << stdout.readpartial(65_536) until output.end_with?("end\n")
        stdout.close
        stdin.close
        errors << stderr.read
        [Utf8IO.text(output), Utf8IO.text(errors), wait.value]
      end
    end
  end

  def recorder_bin(backend)
    gem = backend == 'pure' ? 'codetracer-pure-ruby-recorder' : 'codetracer-ruby-recorder'
    File.expand_path("../gems/#{gem}/bin/#{gem}", __dir__)
  end

  # The contents of the recorded standard-output Write Events, in order: the
  # pure recorder's `trace.json`, or the native `.ct` decoded by `ct-print`.
  def recorded_stdout_writes(backend, output_dir)
    if backend == 'pure'
      events = JSON.parse(Utf8IO.read(File.join(output_dir, 'trace.json')))
      events.filter_map { |event| event['Event'] }.select { |event| event['kind'] == 0 }.map { |event| event.fetch('content') }
    else
      container = Dir[File.join(output_dir, '**', '*.ct')].fetch(0)
      decoded, diagnostics, decoded_status = Utf8IO.capture3(CtPrintSupport::CT_PRINT, '--full', container)
      assert decoded_status.success?, diagnostics
      JSON.parse(decoded).fetch('events')
          .select { |event| event['kind'] == 'io' && event['io_kind'] == 'Write' }
          .map { |event| event.fetch('text') }
    end
  end

  # Compare unprojected production data to actual trusted-core identities
  # captured in the same application process, independently of the recorder.
  def assert_identity_renderings(data, expected, backend)
    calls = []
    if backend == 'pure'
      functions = []
      variables = []
      types = []
      data.each do |event|
        functions << event.fetch('Function').fetch('name') if event.key?('Function')
        variables << event.fetch('VariableName') if event.key?('VariableName')
        types << event.fetch('Type').fetch('lang_type') if event.key?('Type')
        next unless event.key?('Call')
        call = event.fetch('Call')
        next unless functions.fetch(call.fetch('function_id')).split('#').last == 'identity_probe'
        arguments = call.fetch('args').to_h { |argument| [variables.fetch(argument.fetch('variable_id')), argument.fetch('value')] }
        calls << [arguments.fetch('label'), arguments.fetch('self'), types]
      end
    else
      data.fetch('events').each do |event|
        next unless event['kind'] == 'call_entry' && event.fetch('function').split('#').last == 'identity_probe'
        arguments = event.fetch('args').to_h { |argument| [argument.fetch('varname'), argument.fetch('value')] }
        calls << [arguments.fetch('label'), arguments.fetch('self'), data.fetch('types')]
      end
    end
    assert_equal expected.keys, calls.map { |label, _receiver, _types| label.fetch('text') },
                 "#{backend}: exact probe call order and labels"
    calls.each do |label, receiver, types|
      assert_equal 'String', label.fetch('kind')
      assert_equal 'Raw', receiver.fetch('kind')
      rendering = expected.fetch(label.fetch('text'))
      expected_class = rendering == 'main' ? 'Object' : rendering.match(/\A#<(OutputValue|ReceiverOverride):0x[0-9a-f]+>\z/)&.captures&.fetch(0)
      refute_nil expected_class, 'independent actual core identity has a complete supported shape'
      assert_equal expected_class, types.fetch(receiver.fetch('type_id'))
      assert_equal expected.fetch(label.fetch('text')), receiver.fetch('r'),
                   "#{backend}: exact implicit receiver for this labeled call, without golden projection"
    end
  end
end
