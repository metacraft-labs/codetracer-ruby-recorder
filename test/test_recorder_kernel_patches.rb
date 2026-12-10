# frozen_string_literal: true

# `CodeTracer::KernelPatches` as the PRODUCTION recorder ships it
# (`gems/codetracer-ruby-recorder/lib/codetracer/kernel_patches.rb`).
#
# test_kernel_patches.rb covers the pure recorder's copy of this file. Both
# gems ship one, and `just test` loads every test file into one process, so
# this file loads the production copy in a subprocess of its own: the copy
# under test is then the only one defined.
#
# The tracer is a plain object with `record_event`, the whole interface
# KernelPatches uses. Writes go to real standard output (descriptor 1, a pipe
# here); what each tracer received is reported on standard error as JSON.

require 'minitest/autorun'
require 'json'
require 'rbconfig'
require_relative 'utf8_io'

class RecorderKernelPatchesTest < Minitest::Test
  LIB = File.expand_path('../gems/codetracer-ruby-recorder/lib/codetracer/kernel_patches', __dir__)

  # Defines `Collector`, `report(label, *collectors)` and loads the copy under
  # test; the scenario's code follows.
  PRELUDE = <<~RUBY
    require 'json'
    require #{LIB.inspect}
    $stdout.sync = true
    class Collector
      attr_reader :contents
      def initialize = @contents = []
      def record_event(_path, _line, content) = @contents << content
    end
    def report(label, *collectors)
      $stderr.puts "REPORT \#{label} \#{JSON.generate(collectors.map(&:contents))}"
    end
  RUBY

  # Run +scenario+ and return `[stdout, {label => contents-per-collector}]`.
  def run_scenario(scenario)
    stdout, stderr, status = Utf8IO.capture3(RbConfig.ruby, '-e', PRELUDE + scenario)
    assert_predicate status, :success?, "scenario failed:\n#{stdout}\n#{stderr}"
    reports = stderr.lines.grep(/\AREPORT /).to_h do |line|
      _, label, json = line.chomp.split(' ', 3)
      [label, JSON.parse(json)]
    end
    [stdout, reports]
  end

  def test_kernel_writes_record_what_they_print
    stdout, reports = run_scenario(<<~'RUBY')
      t = Collector.new
      CodeTracer::KernelPatches.install(t)
      puts 'a', 'b'
      print 'x', 'y'
      STDOUT.write('p', 'q')
      CodeTracer::KernelPatches.uninstall(t)
      report 'all', t
    RUBY

    assert_equal "a\nb\nxypq", stdout
    assert_equal [["a\nb\n", 'xy', 'pq']], reports.fetch('all')
  end

  # Installing a tracer that is already installed changes nothing: every
  # write is still recorded once.
  def test_installing_a_tracer_twice_records_each_write_once
    _, reports = run_scenario(<<~'RUBY')
      t = Collector.new
      CodeTracer::KernelPatches.install(t)
      CodeTracer::KernelPatches.install(t)
      print 'once'
      STDOUT.write('twice?')
      CodeTracer::KernelPatches.reset
      report 'all', t
    RUBY

    assert_equal [%w[once twice?]], reports.fetch('all')
  end

  # Every installed tracer receives every write, and removing one tracer
  # leaves the others recording exactly as before: a Kernel `print` of
  # several values is still one Event.
  def test_each_installed_tracer_receives_every_write_until_uninstalled
    _, reports = run_scenario(<<~'RUBY')
      first = Collector.new
      second = Collector.new
      CodeTracer::KernelPatches.install(first)
      CodeTracer::KernelPatches.install(second)
      print 'both'
      puts 'both-puts'
      CodeTracer::KernelPatches.uninstall(first)
      print 'second', '-only'
      CodeTracer::KernelPatches.uninstall(second)
      print 'neither'
      report 'all', first, second
    RUBY

    assert_equal [['both', "both-puts\n"], ['both', "both-puts\n", 'second-only']], reports.fetch('all')
  end

  def test_reset_stops_every_tracer_and_restores_kernel_output
    stdout, reports = run_scenario(<<~'RUBY')
      first = Collector.new
      second = Collector.new
      CodeTracer::KernelPatches.install(first)
      CodeTracer::KernelPatches.install(second)
      CodeTracer::KernelPatches.reset
      puts 'after-reset'
      STDOUT.write("raw\n")
      report 'all', first, second
    RUBY

    assert_equal "after-reset\nraw\n", stdout
    assert_equal [[], []], reports.fetch('all')
  end

  # Kernel output sent to a `$stdout` that is not descriptor 1 is not
  # standard output: it reaches that object and records nothing.
  def test_kernel_output_to_a_reassigned_stdout_is_not_recorded
    stdout, reports = run_scenario(<<~'RUBY')
      require 'stringio'
      t = Collector.new
      CodeTracer::KernelPatches.install(t)
      $stdout = StringIO.new
      p 1
      print 'x'
      puts 'y'
      captured = $stdout.string
      $stdout = STDOUT
      CodeTracer::KernelPatches.uninstall(t)
      report 'all', t
      report 'captured', Struct.new(:contents).new([captured])
    RUBY

    assert_equal '', stdout
    assert_equal [["1\nxy\n"]], reports.fetch('captured')
    assert_equal [[]], reports.fetch('all')
  end

  # A recorded write converts its argument the way `IO#write` does, so the
  # bytes written match an unrecorded write, and the Event matches the bytes.
  # An object whose `to_s` returns a non-String is written with the default
  # `Object#to_s`.
  def test_recorded_write_converts_arguments_like_io_write
    stdout, reports = run_scenario(<<~'RUBY')
      odd = Object.new
      def odd.to_s = 42
      STDOUT.write(odd, "\n")
      t = Collector.new
      CodeTracer::KernelPatches.install(t)
      STDOUT.write(odd, "\n")
      CodeTracer::KernelPatches.uninstall(t)
      report 'all', t
    RUBY

    unrecorded, recorded = stdout.lines
    assert_match(/\A#<Object:0x\h+>\n\z/, unrecorded)
    assert_equal unrecorded, recorded
    assert_equal [[recorded]], reports.fetch('all')
  end

  # The intercepted `syswrite` and `write_nonblock` keep the original arity:
  # two buffers are an ArgumentError, not a write of the first one.
  def test_syswrite_and_write_nonblock_keep_their_arity_while_recording
    stdout, reports = run_scenario(<<~'RUBY')
      t = Collector.new
      CodeTracer::KernelPatches.install(t)
      errors = %i[syswrite write_nonblock].map do |method|
        STDOUT.public_send(method, 'one', 'two')
        "#{method}: no error"
      rescue ArgumentError
        "#{method}: ArgumentError"
      end
      CodeTracer::KernelPatches.uninstall(t)
      report 'errors', Struct.new(:contents).new(errors)
      report 'all', t
    RUBY

    assert_equal [['syswrite: ArgumentError', 'write_nonblock: ArgumentError']], reports.fetch('errors')
    assert_equal '', stdout, 'nothing may be written by a call with the wrong arity'
    assert_equal [[]], reports.fetch('all')
  end
end
