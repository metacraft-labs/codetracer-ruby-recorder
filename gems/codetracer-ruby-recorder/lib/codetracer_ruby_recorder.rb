# SPDX-License-Identifier: MIT
# Library providing a helper method to execute the native tracer.
#
# CLI compliance: this recorder follows the CLI convention every CodeTracer
# recorder shares. It is **CTFS-only**:
# there is no `--format` flag and no `CODETRACER_FORMAT` environment
# variable.  Use `ct print` (shipped with `codetracer-trace-format-nim`) to
# convert recorded `*.ct` traces into JSON or human-readable text.
#
# Recognised environment variables:
#
# * `CODETRACER_RUBY_RECORDER_OUT_DIR` — fallback for `--out-dir`.
# * `CODETRACER_RUBY_RECORDER_DISABLED` — set to `1` or `true` to skip
#   recording entirely (the target script still runs).

require 'optparse'
require 'fileutils'
require 'rbconfig'
require_relative 'codetracer/kernel_patches'
require_relative 'codetracer/native'

module CodeTracer
  class RubyRecorder
    # Parse the disabled environment variable, accepting `1` / `true`
    # (case-insensitive) as truthy.  Any other value (including unset)
    # leaves recording enabled, as the shared recorder CLI convention says.
    def self.disabled_via_env?
      raw = ENV['CODETRACER_RUBY_RECORDER_DISABLED']
      return false if raw.nil?

      raw.strip.downcase == '1' || raw.strip.downcase == 'true'
    end

    def self.parse_argv_and_trace_ruby_file(argv)
      options = {}
      parser = OptionParser.new do |opts|
        opts.banner = 'usage: codetracer-ruby-recorder [options] <program> [args]'
        opts.separator ''
        opts.separator 'Options:'
        opts.on('-o DIR', '--out-dir DIR',
                'Directory to write the CTFS trace bundle ' \
                '(defaults to ./ct-traces, or $CODETRACER_RUBY_RECORDER_OUT_DIR when set).') do |dir|
          options[:out_dir] = dir
        end
        opts.on('-h', '--help', 'Print this help and exit') do
          puts opts
          puts ''
          puts 'Output format:'
          puts '  The recorder always writes the canonical CTFS trace bundle (a single'
          puts '  *.ct file).  There is no format-selector flag or environment variable.'
          puts '  To convert a recorded trace to JSON or human-readable text, run'
          puts '  `ct print` (shipped with codetracer-trace-format-nim) on the produced'
          puts '  *.ct file.'
          puts ''
          puts 'Environment variables:'
          puts '  CODETRACER_RUBY_RECORDER_OUT_DIR   Default output directory'
          puts '                                      (overridden by --out-dir).'
          puts '  CODETRACER_RUBY_RECORDER_DISABLED  Set to 1 or true to skip recording'
          puts '                                      entirely; the script still runs.'
          puts '  CODETRACER_RUBY_RECORDER_DEBUG     Enable additional debug logging.'
          exit
        end
        opts.on('-V', '--version', 'Print version and exit') do
          version_file = File.join(__dir__, '..', '..', 'version.txt')
          version = File.exist?(version_file) ? File.read(version_file).strip : 'unknown'
          puts "codetracer-ruby-recorder #{version}"
          exit
        end
      end

      # Reject the legacy --format flag explicitly so callers see a clear
      # failure rather than silently writing CTFS while believing they
      # asked for JSON or binary.  The recorder writes CTFS only.
      #
      # Only the recorder's own arguments are checked, before any of them is
      # acted on: those before the program name or a `--` that ends them, the
      # value of an option such as `--out-dir` included.  Every argument after
      # the program name belongs to the traced program (README:
      # `<path to ruby file> [-- <program args>]`), which may take a `-f` or a
      # `--format` of its own.  The scan stops where `order!` below stops
      # (https://docs.ruby-lang.org/en/3.3/optparse/tutorial_rdoc.html#label-Method+order-21):
      # at the first argument that is neither an option nor an option's value,
      # or at `--`.  (OptionParser also accepts abbreviated long options such
      # as `--out DIR`; the scan does not expand them, so a format flag after
      # such a value is rejected by OptionParser as an invalid option.)
      value_options = parser.top.list.grep(OptionParser::Switch::RequiredArgument).flat_map { |sw| sw.short + sw.long }
      options_end = 0
      while options_end < argv.length && argv[options_end].start_with?('-') && !%w[- --].include?(argv[options_end])
        options_end += value_options.include?(argv[options_end]) ? 2 : 1
      end
      if argv.take(options_end).any? { |a| a == '--format' || a == '-f' || a.start_with?('--format=') || a.start_with?('-f=') }
        $stderr.puts 'codetracer-ruby-recorder: error: the --format / -f flag has been removed.'
        $stderr.puts '  The recorder always writes CTFS.  Use `ct print` (shipped with'
        $stderr.puts '  codetracer-trace-format-nim) to convert the recorded *.ct file to JSON.'
        exit 2
      end

      parser.order!(argv)

      program = argv.shift
      if program.nil?
        $stderr.puts parser
        exit 1
      end

      # Remaining arguments after the program name are passed to the traced program
      program_args = argv.dup

      out_dir = options[:out_dir] || ENV['CODETRACER_RUBY_RECORDER_OUT_DIR'] || Dir.pwd

      # CODETRACER_RUBY_RECORDER_DISABLED short-circuits the recorder
      # entirely: the target program still runs (so callers get the same
      # stdout / exit behaviour) but no trace is written.
      if disabled_via_env?
        original_argv = ARGV.dup
        ARGV.clear
        ARGV.concat(program_args)
        begin
          load program
        ensure
          ARGV.clear
          ARGV.concat(original_argv)
        end
        return 0
      end

      trace_ruby_file(program, out_dir, program_args)
    end

    # The path a recorded source file takes under `meta_dat/sources/`: the
    # recorded path with its root removed. On POSIX that is the leading `/`.
    # On Windows it is the drive (`C:`) and the separator after it, because
    # `C:` is not a valid directory name and mkdir refuses it. The replay
    # backend finds a bundled file by matching trailing components of the
    # recorded path, so `C:/Users/a/x.rb` is found at `Users/a/x.rb`.
    def self.bundled_source_relative_path(source_path)
      source_path.sub(/\A[A-Za-z]:/, '').sub(%r{\A[/\\]+}, '')
    end

    def self.bundle_source_file(program, out_dir)
      return unless program && File.file?(program)

      root = File.join(out_dir, 'meta_dat', 'sources')
      paths = [program, File.expand_path(program)].uniq
      paths.each do |source_path|
        dest = File.join(root, bundled_source_relative_path(source_path))
        FileUtils.mkdir_p(File.dirname(dest))
        FileUtils.cp(source_path, dest)
      end
    end

    # Trace the given Ruby program and write a CTFS bundle to `out_dir`.
    # The output format is hard-pinned to CTFS: the recorder has no JSON or
    # binary output.
    def self.trace_ruby_file(program, out_dir, program_args = [])
      recorder = RubyRecorder.new(out_dir)
      return 1 unless recorder.available?

      ENV['CODETRACER_RUBY_RECORDER_OUT_DIR'] = out_dir
      bundle_source_file(program, out_dir)

      recorder.start
      begin
        # Set ARGV to contain the program arguments
        original_argv = ARGV.dup
        ARGV.clear
        ARGV.concat(program_args)

        load program
      ensure
        # Restore original ARGV
        ARGV.clear
        ARGV.concat(original_argv)

        native_recorder = recorder.instance_variable_get(:@recorder)
        native_recorder.disable_tracing if native_recorder
        CodeTracer::KernelPatches.uninstall(recorder)
        recorder.instance_variable_set(:@active, false)
        # Unbind the span entry points BEFORE the writer is closed.  A
        # middleware still finishing a request at shutdown then gets the
        # "not recording" answer (`register_span` -> false) instead of an
        # IOError from a closed writer.
        CodeTracer::Native.uninstall
        native_recorder.flush_trace if native_recorder
      end

      # Verify trace files were actually produced — the native extension can
      # load successfully but fail to capture events if built against a
      # different Ruby version (ABI mismatch).  CTFS-only: the recorder
      # writes a single *.ct file (no trace.json / trace.bin fallbacks).
      trace_produced = Dir.glob(File.join(out_dir, '*.ct')).any?
      unless trace_produced
        warn "codetracer-ruby-recorder: WARNING: no .ct trace file produced in #{out_dir}"
        warn "  The native extension may need to be rebuilt for Ruby #{RUBY_VERSION}."
        warn "  Run: cd #{File.expand_path('..', __dir__)} && just build-extension"
        return 1
      end
      0
    end

    # Execute the native tracer CLI logic with the provided +argv+.
    def self.execute(argv)
      parse_argv_and_trace_ruby_file(argv)
    end

    def initialize(out_dir)
      @recorder = nil
      @active = false
      load_native_recorder(out_dir)
    end

    # Start the recorder and install kernel patches
    def start
      return if @active || @recorder.nil?

      @recorder.enable_tracing
      CodeTracer::KernelPatches.install(self)
      @active = true
    end

    # Stop the recorder and remove kernel patches
    def stop
      return unless @active

      @recorder.disable_tracing if @recorder
      CodeTracer::KernelPatches.uninstall(self)
      @active = false
    end

    # Record event for kernel patches integration
    def record_event(path, line, content)
      @recorder.record_event(path, line, content) if @recorder
    end

    # Flush trace to output directory
    def flush_trace
      # See the note in `trace_ruby_file`: the span entry points must stop
      # pointing at a writer that is about to be closed.
      CodeTracer::Native.uninstall
      @recorder.flush_trace if @recorder
    end

    # Check if recorder is available
    def available?
      !@recorder.nil?
    end

    private

    # Load the native extension and construct the recorder writing to
    # `out_dir`.
    #
    # Only a `LoadError` — the extension is missing, corrupt, or built for
    # another Ruby — is handled here: the recorder is left unavailable and the
    # real error is reported together with the file that failed to load, so
    # the caller (and a user reading stderr) sees the cause rather than just
    # an empty recording.  Every other exception propagates.  A failure in the
    # extension's constructor, an `Interrupt` or an `exit` is not "the
    # extension is unavailable", and turning it into a warning hid real errors.
    def load_native_recorder(out_dir)
      begin
        # The dlopen dance (Cargo's `lib`-prefixed cdylib name vs. the name
        # `require` expects) lives in CodeTracer::Native, which also needs it
        # for its read-side helpers.
        CodeTracer::Native.load_extension!
      rescue LoadError => e
        report_load_error(e)
        @recorder = nil
        return
      end

      # Format is hard-pinned to CTFS — the second positional argument
      # to the native `initialize` is kept for backward FFI compatibility
      # but every Ruby caller passes :ctfs.  See
      # ext/native_tracer/src/lib.rs::begin_trace which now writes only
      # the CTFS multi-stream container.
      @recorder = CodeTracerNativeRecorder.new(out_dir, :ctfs)
      # Request spans: publish the live recorder so middleware in OTHER gems (the
      # Rack middleware above all) can append request spans to this
      # container.  Done here rather than in `start` because the span entry
      # points are useful — and harmless — before the event hook is armed.
      CodeTracer::Native.install(@recorder)
    end

    # Tell the user why the native extension could not be loaded: the error's
    # class and message, the extension file, and how to rebuild it.
    def report_load_error(error)
      warn 'codetracer-ruby-recorder: native tracer unavailable: cannot load the native extension ' \
           "#{CodeTracer::Native.extension_path}: #{error.class}: #{error.message}"
      warn "  Rebuild it for Ruby #{RUBY_VERSION} with `just build-extension`."
    end
  end
end
