# frozen_string_literal: true

# How `CodeTracer::RubyRecorder` reacts when its native extension cannot be
# loaded or constructed (`RubyRecorder#load_native_recorder` and
# `CodeTracer::Native.load_extension!`).
#
# The contract under test:
#
# * A `LoadError` — the extension is missing, corrupt, or built for another
#   Ruby — leaves the recorder unavailable and is reported on stderr with
#   the real error (class and message) and the path of the extension that
#   failed to load, so the cause is visible instead of an empty recording.
# * Every other exception propagates. A bug in the extension's constructor,
#   an `Interrupt`, or an `exit` must not be turned into a one-line warning
#   and an unavailable recorder.
#
# The failure this guards against: the loader used to `rescue Exception` and
# only warn, so every failure above looked like "the recorder produced
# nothing", which the test suite reported as unexpected (empty) output.
#
# Each case runs a real Ruby subprocess. The corrupt-extension cases copy the
# gem's `lib/` into a scratch gem root whose extension directory holds a file
# that is not a shared library, so the real loader code runs unmodified
# against a real `dlopen` failure, and the process under test cannot already
# have the real extension loaded.
require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'

class NativeLoaderErrorsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  GEM_LIB = File.join(ROOT, 'gems', 'codetracer-ruby-recorder', 'lib')

  # Every subprocess is supervised, so a regression that hangs the loader
  # fails the test instead of wedging the suite.
  SUBPROCESS_TIMEOUT = 60

  def setup
    # The loader reports real paths (`require_relative` resolves symlinks),
    # so the scratch root must be one too: macOS's temp dir sits behind the
    # /var -> /private/var symlink.
    @root = File.realpath(Dir.mktmpdir('ct-native-loader-'))
    @out_dir = File.join(@root, 'out')
    FileUtils.mkdir_p(@out_dir)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  # A scratch copy of the gem whose native extension is `contents` instead
  # of a shared library. Returns `[lib_dir, extension_path]`.
  #
  # The extension sits exactly where `CodeTracer::Native.load_extension!`
  # looks for it (`<gem>/ext/native_tracer/target/release`), under the name
  # `require` expects, and without a Cargo-named `lib…` artifact next to it
  # that the loader would link over it.
  def corrupt_gem(contents)
    gem_root = File.join(@root, 'gem')
    FileUtils.mkdir_p(gem_root)
    FileUtils.cp_r(GEM_LIB, File.join(gem_root, 'lib'))
    ext_dir = File.join(gem_root, 'ext', 'native_tracer', 'target', 'release')
    FileUtils.mkdir_p(ext_dir)
    extension = File.join(ext_dir, "codetracer_ruby_recorder.#{RbConfig::CONFIG['DLEXT']}")
    File.binwrite(extension, contents)
    [File.join(gem_root, 'lib'), extension]
  end

  # Run `ruby -I lib_dir -e script args…` and return `[stdout, stderr, status]`.
  def run_ruby(lib_dir, script, *args)
    # `--` ends Ruby's own options, so an argument such as `--out-dir`
    # reaches the script's ARGV instead of the interpreter.
    capture(RbConfig.ruby, '-I', lib_dir, '-e', script, '--', *args)
  end

  # `Open3.capture3` under a watchdog: the child is killed, and the test
  # fails, if it has not exited within SUBPROCESS_TIMEOUT seconds. Done in
  # Ruby rather than with timeout(1), which macOS does not ship.
  def capture(*cmd)
    Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      unless wait_thr.join(SUBPROCESS_TIMEOUT)
        begin
          Process.kill('KILL', wait_thr.pid)
        rescue Errno::ESRCH
          # Exited between the join and the kill.
        end
        wait_thr.join
        flunk "#{cmd.inspect} did not finish within #{SUBPROCESS_TIMEOUT}s"
      end
      [readers[0].value, readers[1].value, wait_thr.value]
    end
  end

  # The message `require` itself gives for `extension`, computed in a fresh
  # process. It is the oracle for "the real error": the dlopen wording differs
  # by platform (`file too short`, `invalid ELF header`, `not a mach-o file`,
  # …), so the test asks the platform rather than hard-coding one.
  def require_error_for(extension)
    out, err, status = capture(
      RbConfig.ruby, '-e',
      'begin; require ARGV[0]; rescue LoadError => e; print e.message; exit 0; end; exit 1',
      extension
    )
    assert status.success?, "requiring the corrupt extension did not raise LoadError: #{err}"
    refute_empty out
    out
  end

  # Constructing a recorder against a corrupt extension leaves it unavailable
  # and names both the real error and the file that failed to load.
  def test_corrupt_extension_reports_load_error_and_path
    lib_dir, extension = corrupt_gem("this is not a shared library\n")
    expected_reason = require_error_for(extension)

    out, err, status = run_ruby(lib_dir, <<~RUBY, @out_dir)
      require 'codetracer_ruby_recorder'
      recorder = CodeTracer::RubyRecorder.new(ARGV[0])
      puts "available=\#{recorder.available?}"
    RUBY

    assert status.success?, "the loader did not survive a LoadError: #{err}"
    assert_equal "available=false\n", out
    assert_includes err, 'LoadError', 'the error class is not reported'
    assert_includes err, expected_reason, 'the real load error is not reported'
    assert_includes err, "native extension #{extension}",
                    'the path of the extension that failed to load is not named'
  end

  # The same through the CLI: exit 1, nothing traced, the program not run,
  # and the cause on stderr.
  def test_cli_with_corrupt_extension_fails_with_the_cause
    lib_dir, extension = corrupt_gem("\x7FELF but truncated".b)
    program = File.join(@root, 'program.rb')
    File.write(program, "puts 'the program ran'\n")

    out, err, status = run_ruby(lib_dir, <<~RUBY, '--out-dir', @out_dir, program)
      require 'codetracer_ruby_recorder'
      exit CodeTracer::RubyRecorder.parse_argv_and_trace_ruby_file(ARGV)
    RUBY

    assert_equal 1, status.exitstatus, "stdout: #{out}\nstderr: #{err}"
    refute_includes out, 'the program ran'
    assert_includes err, 'LoadError'
    assert_includes err, "native extension #{extension}"
    assert_empty Dir.glob(File.join(@out_dir, '*.ct'))
  end

  # An exception other than LoadError, raised while the recorder is being
  # constructed, propagates out of `RubyRecorder.new` unchanged.
  #
  # The extension is stood in for by a `CodeTracerNativeRecorder` defined
  # before the gem is required: `load_extension!` then skips `require`, and
  # the stand-in's constructor raises. That is the failure shape of a bug in
  # the extension's own `initialize` (an unwritable output directory, a
  # writer that fails to open), which must surface as an error.
  def test_non_load_error_from_the_extension_propagates
    out, err, status = run_ruby(GEM_LIB, <<~RUBY, @out_dir)
      class CodeTracerNativeRecorder
        def self.new(*) = raise(ArgumentError, 'boom from the native constructor')
      end
      require 'codetracer_ruby_recorder'
      begin
        CodeTracer::RubyRecorder.new(ARGV[0])
        puts 'swallowed'
      rescue ArgumentError => e
        puts "propagated: \#{e.message}"
      end
    RUBY

    assert status.success?, err
    assert_equal "propagated: boom from the native constructor\n", out
    refute_includes err, 'native tracer unavailable'
  end

  # `exit` (SystemExit) and other non-StandardError exceptions are not load
  # failures either: the process ends with the status that was asked for.
  def test_system_exit_from_the_extension_is_not_swallowed
    out, err, status = run_ruby(GEM_LIB, <<~RUBY, @out_dir)
      class CodeTracerNativeRecorder
        def self.new(*) = exit(7)
      end
      require 'codetracer_ruby_recorder'
      CodeTracer::RubyRecorder.new(ARGV[0])
      puts 'swallowed'
    RUBY

    assert_equal 7, status.exitstatus, "stdout: #{out}\nstderr: #{err}"
    assert_empty out
  end

  # A ScriptError that is not a LoadError (here NotImplementedError, which
  # Ruby raises for an unsupported platform feature) is not a missing
  # extension and propagates too: only LoadError is rescued.
  def test_script_error_other_than_load_error_propagates
    out, err, status = run_ruby(GEM_LIB, <<~RUBY, @out_dir)
      class CodeTracerNativeRecorder
        def self.new(*) = raise(NotImplementedError, 'not on this platform')
      end
      require 'codetracer_ruby_recorder'
      begin
        CodeTracer::RubyRecorder.new(ARGV[0])
        puts 'swallowed'
      rescue NotImplementedError => e
        puts "propagated: \#{e.message}"
      end
    RUBY

    assert status.success?, err
    assert_equal "propagated: not on this platform\n", out
  end
end
