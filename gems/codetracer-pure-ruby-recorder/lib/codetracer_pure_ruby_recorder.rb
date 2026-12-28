# SPDX-License-Identifier: MIT
# Copyright (c) 2025 Metacraft Labs Ltd
# See LICENSE file in the project root for full license information.

# ---------------------------------------------------------------------------
# Gem entry point for the pure-Ruby **reference** recorder.
#
# This gem deliberately emits the legacy 3-file JSON shape
# (`trace.json`, `trace_metadata.json`, `trace_paths.json`). The
# production recorder is the sibling gem `codetracer-ruby-recorder`
# (Rust native extension, CTFS v3 output). Both are run against the
# same test programs and fixtures so each acts as an independent
# oracle for the other — see the gem README for the rationale and
# `gems/codetracer-pure-ruby-recorder/README.md` /
# `test/test_tracer.rb` for the full cross-validation flow.
#
# Do not migrate this gem to CTFS without updating the test
# framework's ct-print normaliser in lockstep.
# ---------------------------------------------------------------------------

require 'json'
require 'optparse'
require_relative 'recorder'
require_relative 'codetracer/assignment_reconstructor'
require_relative 'codetracer/kernel_patches'

module CodeTracer
  class PureRubyRecorder
    # Capture MRI core methods before application execution. Receiver metadata
    # must not dispatch application renderers or class/name overrides.
    CORE_EQUAL = BasicObject.instance_method(:equal?)
    CORE_CLASS = Object.instance_method(:class)
    CORE_IDENTITY = Object.instance_method(:to_s)
    CORE_MODULE_NAME = Module.instance_method(:name)
    CORE_BINDING_RECEIVER = Binding.instance_method(:receiver)
    unless CORE_CLASS.owner.equal?(Kernel) && CORE_CLASS.source_location == ['<internal:kernel>', 18]
      raise "CodeTracer requires the pinned MRI core class method"
    end
    {CORE_EQUAL => BasicObject, CORE_IDENTITY => Kernel,
      CORE_MODULE_NAME => Module, CORE_BINDING_RECEIVER => Binding}.each do |method, owner|
      unless method.owner.equal?(owner) && method.source_location.nil?
        raise "CodeTracer requires native Ruby receiver inspection"
      end
    end
    MAIN_RECEIVER = CORE_BINDING_RECEIVER.bind_call(TOPLEVEL_BINDING)

    attr_accessor :calls_tracepoint, :return_tracepoint,
                  :line_tracepoint, :raise_tracepoint, :tracing

    attr_reader :ignore_list, :record, :debug

    # Parse the disabled environment variable, accepting `1` / `true`
    # (case-insensitive) as truthy.  Any other value (including unset)
    # leaves recording enabled, as the recorder CLI convention every
    # CodeTracer recorder shares says.
    def self.disabled_via_env?
      raw = ENV['CODETRACER_RUBY_RECORDER_DISABLED']
      return false if raw.nil?

      raw.strip.downcase == '1' || raw.strip.downcase == 'true'
    end

    # Version printed by `--version`. An installed gem ships `version.txt`
    # next to `lib/`; a repository checkout keeps the same file at the
    # repository root. Either location is enough; `unknown` is only the
    # last resort when neither file is present.
    def self.cli_version
      [
        File.expand_path('../version.txt', __dir__),
        File.expand_path('../../../version.txt', __dir__)
      ].each do |path|
        return File.read(path).strip if File.file?(path)
      end
      'unknown'
    end

    # Tokens that belong to the recorder itself: everything before the
    # program name, stopping at `--` or at the first non-option. `--format`
    # after the program is a program argument, not a recorder flag.
    # `--out-dir` / `-o` take a value, which is not itself the program.
    def self.recorder_options_before_program(argv)
      options = []
      i = 0
      while i < argv.length
        arg = argv[i]
        break if arg == '--'
        if arg == '-o' || arg == '--out-dir'
          options << arg
          i += 1
          if i < argv.length
            options << argv[i]
            i += 1
          end
          next
        end
        break unless arg.start_with?('-') && arg != '-'

        options << arg
        i += 1
      end
      options
    end

    def self.removed_format_flag?(arg)
      arg == '--format' || arg == '-f' || arg.start_with?('--format=') || arg.start_with?('-f=')
    end

    # `$0` / `$PROGRAM_NAME` must be a String. `File.path` accepts the same
    # path-like objects `load` does, including Pathname
    # (https://docs.ruby-lang.org/en/3.4/File.html#method-c-path).
    def self.program_name_string(program)
      File.path(program)
    end

    # Library entry: the caller continues after `trace_ruby_file` returns, so
    # the previous `$0` is restored in `ensure`. That covers a normal end, an
    # exception the program leaves uncaught, and `exit` (`SystemExit`).
    def self.with_library_program_name(program)
      previous = $PROGRAM_NAME
      $PROGRAM_NAME = program_name_string(program)
      begin
        yield
      ensure
        $PROGRAM_NAME = previous
      end
    end

    # CLI: `at_exit` handlers are part of the program and run after this
    # method returns, so the previous name is restored only at process exit.
    # `at_exit` is last-registered-first, therefore the restore is registered
    # *before* the program is loaded.
    def self.with_cli_program_name(program)
      previous = $PROGRAM_NAME
      $PROGRAM_NAME = program_name_string(program)
      at_exit { $PROGRAM_NAME = previous }
      yield
    end

    def self.parse_argv_and_trace_ruby_file(argv)
      require 'optparse'
      lib_dir = File.expand_path('../lib', __dir__)
      $LOAD_PATH.unshift(lib_dir) unless $LOAD_PATH.include?(lib_dir)

      options = {}
      parser = OptionParser.new do |opts|
        opts.banner = "usage: codetracer-pure-ruby-recorder [options] <program> [<program args>]"
        opts.separator ''
        opts.separator 'Options:'
        opts.on('-o DIR', '--out-dir DIR',
                'Directory to write trace files ' \
                '(falls back to $CODETRACER_RUBY_RECORDER_OUT_DIR, then cwd).') do |dir|
          options[:out_dir] = dir
        end
        opts.on('-h', '--help', 'Print this help and exit') do
          puts opts
          puts ''
          puts 'Output format:'
          puts '  This pure-Ruby fallback recorder writes the legacy 3-file JSON shape'
          puts '  (trace.json, trace_metadata.json, trace_paths.json).  The canonical'
          puts '  native recorder (codetracer-ruby-recorder) writes a single CTFS'
          puts '  bundle (*.ct).  There is no format-selector flag or environment'
          puts '  variable.  To convert a recorded CTFS trace to JSON or human-readable'
          puts '  text, use `ct print` (shipped with codetracer-trace-format-nim).'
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
          puts "codetracer-pure-ruby-recorder #{cli_version}"
          exit
        end
      end

      # Reject the legacy --format flag explicitly so callers see a clear
      # failure rather than silently writing the default format while
      # believing they asked for something else.  No recorder accepts a
      # format selector, and the pure recorder has none either way.
      if recorder_options_before_program(argv).any? { |a| removed_format_flag?(a) }
        $stderr.puts 'codetracer-pure-ruby-recorder: error: the --format / -f flag is not accepted.'
        $stderr.puts '  The native recorder writes CTFS; this pure fallback writes the legacy'
        $stderr.puts '  3-file JSON shape.  Use `ct print` (shipped with codetracer-trace-format-nim)'
        $stderr.puts '  to convert a recorded CTFS *.ct file to JSON or human-readable text.'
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
      # Keep the program name until process exit so `at_exit` still sees it.
      # `trace_ruby_file` restores `$0` to whatever it was on entry, which
      # after this assignment is the program path.
      with_cli_program_name(program) do
        if disabled_via_env?
          original_argv = ARGV.dup
          ARGV.clear
          ARGV.concat(program_args)
          begin
            Kernel.load(program)
          ensure
            ARGV.clear
            ARGV.concat(original_argv)
          end
          return 0
        end

        trace_ruby_file(program, out_dir, program_args)
        0
      end
    end

    def self.trace_ruby_file(program, out_dir, program_args = [])
      tracer = PureRubyRecorder.new(out_dir, debug: ENV['CODETRACER_RUBY_RECORDER_DEBUG'] == '1')

      tracer.record.register_call('', 1, '<top-level>', [])
      tracer.ignore('lib/ruby')
      tracer.ignore('codetracer_pure_ruby_recorder.rb')
      tracer.ignore(File.expand_path(__FILE__))
      tracer.ignore('recorder.rb')
      tracer.ignore('assignment_reconstructor.rb')
      tracer.ignore('<internal:')
      tracer.ignore('gems/')

      # Exit status (the shared recorder CLI convention), the same as the native
      # recorder's: an exception the traced program leaves uncaught, its
      # `exit` status, and an internal recorder error raised while it runs
      # all propagate, so the process ends as `ruby <program>` would
      # (uncaught exception: message on stderr, exit 1; `exit N`: exit N;
      # the backtrace also shows the recorder's own frames).
      # The trace recorded so far is still written. A failure to write it is
      # a recorder error and replaces the program's status with exit 1.
      begin
        tracer.trace_block do
          # Set ARGV to contain the program arguments
          original_argv = ARGV.dup
          ARGV.clear
          ARGV.concat(program_args)

          with_library_program_name(program) { Kernel.load(program) }
        rescue Exception => e
          if tracer.debug && !e.is_a?(SystemExit)
            codetracer_original_puts ''
            codetracer_original_puts '==== trace.rb error while tracing program ==='
            codetracer_original_puts 'ERROR'
            codetracer_original_puts e
            codetracer_original_puts e.backtrace
            codetracer_original_puts '====================='
            codetracer_original_puts ''
          end
          raise
        ensure
          # Restore original ARGV. `$0` is restored by `with_library_program_name`.
          ARGV.clear
          ARGV.concat(original_argv)
        end
      ensure
        tracer.record.serialize(program, out_dir)
      end
      0
    end

    # The recorder's own source files. Its methods run on the traced
    # program's thread (the patched `puts`/`p`/`print` call straight into
    # `record_event`), so without these every output line would record the
    # recorder's frames too, and their return values -- the event log
    # itself -- as program values.
    OWN_SOURCES = [
      File.expand_path(__FILE__),
      File.expand_path('recorder.rb', __dir__),
      File.expand_path('codetracer/assignment_reconstructor.rb', __dir__),
      File.expand_path('codetracer/kernel_patches.rb', __dir__)
    ].freeze

    def initialize(out_dir, debug: false)
      @tracing = false
      @record = TraceRecord.new
      @ignore_list = OWN_SOURCES.dup
      @out_dir = out_dir
      @debug = debug
      @call_depth = 0
      @record.debug = debug if @record.respond_to?(:debug=)
      # Assignment-event reconstructor.  We attach a variable
      # resolver that delegates id minting to TraceRecord so the
      # reconstructor stays decoupled from the recorder's id tables.
      @assignment_reconstructor = AssignmentReconstructor.new
      @assignment_reconstructor.attach_variable_resolver(
        ->(name) { @record.load_variable_id(name) }
      )
      setup_tracepoints
    end

    def tracks_call?(tp)
      tp.path.end_with?('.rb') && !@ignore_list.any? { |path| tp.path.include?(path) }
    end

    def ignore(path)
      @ignore_list << path
    end

    def setup_tracepoints
      @calls_tracepoint = TracePoint.new(:call) do |tp|
        disable_tracepoints
        record_call(tp)
        enable_tracepoints
      end

      @return_tracepoint = TracePoint.new(:return) do |tp|
        disable_tracepoints
        record_return(tp)
        enable_tracepoints
      end

      @line_tracepoint = TracePoint.new(:line) do |tp|
        disable_tracepoints
        record_step(tp)
        enable_tracepoints
      end

      @raise_tracepoint = TracePoint.new(:raise) do |tp|
        disable_tracepoints
        record_exception(tp)
        enable_tracepoints
      end

      # Emit BindVariable + Assignment events for block
      # parameters when a block is entered (`xs.each do |x| ... end`).
      # The MRI `:call` tracepoint does *not* fire on blocks; only
      # `:b_call` does, so without this we'd miss block-arg binding
      # entirely.  We classify block parameter binding as
      # `RValue::Compound([])` for now — the actual value flows in
      # via the enclosing iterator's call args, and the db-backend
      # correlates them via the call site manifest.
      @block_call_tracepoint = TracePoint.new(:b_call) do |tp|
        disable_tracepoints
        record_block_call(tp)
        enable_tracepoints
      end

      @block_return_tracepoint = TracePoint.new(:b_return) do |tp|
        disable_tracepoints
        record_block_return(tp)
        enable_tracepoints
      end
    end

    def record_block_call(tp)
      return unless self.tracks_call?(tp)
      param_names = tp.parameters.map { |(_kind, name)| name&.to_s }.compact
      return if param_names.empty?
      events = @assignment_reconstructor.on_call(
        tp.binding,
        param_names,
        tp.path,
        tp.lineno
      )
      drain_assignment_events(events)
    end

    def record_block_return(tp)
      return unless self.tracks_call?(tp)
      @assignment_reconstructor.on_return(tp.binding, tp.path)
    end

    # Returns the call's `[name, value]` pairs (`self` first) without
    # registering them: `record_call` registers them as step variables only
    # after the callee's entry Step, so they belong to the callee's frame.
    def prepare_args(tp)
      args_after_self = tp.parameters.map do |(kind, name)|
        value = if tp.binding.nil? || name.nil?
            @record.nil_value
          else
            begin
              @record.to_value(tp.binding.local_variable_get(name))
            rescue
              @record.nil_value
            end
          end
        [name.to_sym, value]
      end

      receiver = tp.self
      begin
        receiver_class = CORE_CLASS.bind_call(receiver)
        class_name = CORE_MODULE_NAME.bind_call(receiver_class)
        text = if CORE_EQUAL.bind_call(receiver, MAIN_RECEIVER)
          'main'
        elsif CORE_EQUAL.bind_call(receiver_class, Class) || CORE_EQUAL.bind_call(receiver_class, Module)
          CORE_MODULE_NAME.bind_call(receiver) || CORE_IDENTITY.bind_call(receiver)
        else
          CORE_IDENTITY.bind_call(receiver)
        end
        self_value = @record.raw_obj_value(text, class_name)
      rescue StandardError
        self_value = ValueRecord.new(kind: 'Error',
          type_id: @record.load_type_id(ERROR, 'CodeTracerEncodingError'),
          msg: '<codetracer: inspecting this value raised a Ruby exception>')
      end
      [[:self, self_value]] + args_after_self
    end

    def record_call(tp)
      if self.tracks_call?(tp)
        module_name = CORE_MODULE_NAME.bind_call(CORE_CLASS.bind_call(tp.self))
        method_name_prefix = module_name == 'Object' ? '' :  "#{module_name}#"
        method_name = "#{method_name_prefix}#{tp.method_id}"
        if @debug
          codetracer_original_puts "call #{method_name} with #{tp.parameters}"
        end
        @call_depth += 1
        args = prepare_args(tp)
        arg_records = args.map do |(name, value)|
          [@record.load_variable_id(name), value]
        end
        # Call-entry ordering (CTFS frame-attribution invariant): the Call
        # FIRST, then the callee's definition-line Step, then the callee's
        # argument values. A Step that precedes the Call belongs to the
        # caller's frame (CTFS's next-step `entry_step` convention), so a
        # def-line Step emitted before the Call would sit at caller depth and
        # make Step Over / Reverse Step Over stop on the callee's `def` line.
        # The production recorder (`ext/native_tracer/src/lib.rs`, `:call`
        # arm) emits the same order, and the two are compared event for
        # event by `test/test_tracer.rb`.
        call_key = @record.register_call(tp.path, tp.lineno, method_name, arg_records)
        @record.register_step(tp.path, tp.lineno)
        args.each do |(name, value)|
          @record.register_variable(name, value)
        end
        # Emit BindVariable + Assignment events for each
        # parameter so the db-backend can resolve parameter-binding
        # hops as Path A (confidence 1.0) without re-deriving them
        # from the call site.  Block parameters are bound the same
        # way by `record_block_call` (TracePoint event `:b_call`),
        # which records no Call.
        param_names = tp.parameters.map { |(_kind, name)| name&.to_s }.compact
        # Notify the reconstructor before draining events so the
        # `last_call_key` it stamps onto FunctionReturn shapes
        # references this call.  The key is the one `register_call`
        # minted: the call's position among the Call events recorded
        # so far, counting from 0 (the `<top-level>` call in a CLI
        # recording).  It is not the call depth, which calls made one
        # after another from the same frame share.
        @assignment_reconstructor.note_call(call_key)
        events = @assignment_reconstructor.on_call(
          tp.binding,
          param_names,
          tp.path,
          tp.lineno
        )
        drain_assignment_events(events)
      end
    end

    def record_return(tp)
      if self.tracks_call?(tp) && @call_depth > 0
        @call_depth -= 1
        if @debug
          codetracer_original_puts 'return'
        end
        return_value = @record.to_value(tp.return_value)
        @record.register_step(tp.path, tp.lineno)
        # return value support inspired by existing IDE-s/envs like
        # Visual Studio/JetBrains IIRC
        # (Nikola Gamzakov showed me some examples)
        @record.register_variable("<return_value>", return_value)
        @record.events << [:Return, ReturnRecord.new(return_value)]
        # Drop the frame's reconstructor state so the
        # `@frames` hash doesn't grow unbounded.
        @assignment_reconstructor.on_return(tp.binding, tp.path)
      end
    end

    def record_step(tp)
      if self.tracks_call?(tp)
        @record.register_step(tp.path, tp.lineno)
        # Run the assignment reconstructor BEFORE recording
        # the per-line variable snapshot.  The reconstructor diffs
        # the previous frame state against the current binding's
        # locals, then emits BindVariable + Assignment events for
        # every changed name.  These must precede
        # the Value events for the same variables so the
        # db-backend Path A pass sees the explicit hop before
        # observing the new value.
        events = @assignment_reconstructor.on_line(
          tp.binding,
          tp.path,
          tp.lineno
        )
        drain_assignment_events(events)
        variables = load_variables(tp.binding)
        variables.each do |(name, value)|
          @record.register_variable(name, value)
        end
      end
    end

    # Translate the [:BindVariable, :Assignment] event tuples coming
    # out of the reconstructor into actual register_* calls on the
    # underlying TraceRecord.
    #
    # The reconstructor uses symbol-keyed names internally because
    # `binding.local_variables` returns symbols.  The TraceRecord
    # stores its variable map keyed by whatever the caller passes;
    # the existing line/call code paths pass symbols (via
    # `prepare_args`).  We pass symbols here for the same reason so
    # the lookup hits the same map slot the existing per-line value
    # event uses — otherwise we'd mint a fresh `VariableId` for the
    # same logical name and break the db-backend's name-to-id
    # correlation.
    def drain_assignment_events(events)
      events.each do |tuple|
        case tuple[0]
        when :BindVariable
          name = tuple[1]
          @record.register_bind_variable(name.to_sym)
        when :Assignment
          _kind, name, rvalue = tuple
          @record.register_assignment(name.to_sym, rvalue)
        end
      end
    end

    def record_event(*args)
      if args.length == 2
        caller, content = args
        begin
          location = parse_caller_location(caller[0])
          path, line = location[0], location[1].to_i
          @record.register_step(path, line)
        rescue
          # ignore for now
        end
        @record.events << [:Event, RecordEvent.new(EVENT_KIND_WRITE, content, "")]
      elsif args.length == 3
        path, line, content = args
        @record.register_step(path, line)
        @record.events << [:Event, RecordEvent.new(EVENT_KIND_WRITE, content, "")]
      else
        raise ArgumentError, "wrong number of arguments"
      end
    end

    # Parse a caller location string like "path:line ..." into [path, line_str].
    # Handles Windows drive-letter paths (e.g. "D:/foo/bar.rb:42 in ...").
    def parse_caller_location(loc)
      # Strip everything after the first space (method info)
      loc = loc.split[0]
      # On Windows, paths start with a drive letter followed by ':'.
      # Split on ':' and recombine the drive letter prefix if present.
      parts = loc.split(':')
      if parts.length >= 3 && parts[0].length == 1 && parts[0] =~ /[A-Za-z]/
        # Drive letter detected: "D" + ":/path/to/file.rb" + "42"
        path = "#{parts[0]}:#{parts[1]}"
        line_str = parts[2]
      elsif parts.length >= 2
        path = parts[0]
        line_str = parts[1]
      else
        path = loc
        line_str = "0"
      end
      [path, line_str]
    end

    def record_exception(tp)
      @record.events << [:Event, RecordEvent.new(EVENT_KIND_ERROR, tp.raised_exception.to_s, "")]
    end

    def start
      # Set before the tracepoints are enabled: the callbacks they fire
      # re-enable them only while it is set (see `stop`).
      @active = true
      ::CodeTracer::KernelPatches.install(self)
      enable_tracepoints
    end

    # End recording: nothing that runs after `stop` returns is recorded until
    # the next `start`, and `tracing` is false.
    #
    # `TracePoint#disable` is Ruby code (`<internal:trace_point>`, see
    # https://docs.ruby-lang.org/en/3.3/TracePoint.html#method-i-disable), so
    # each call to it, like each line of this method, fires events on the
    # tracepoints still enabled. Every callback ends with
    # `enable_tracepoints`, which would switch them all back on, and the
    # recorder would go on recording after `stop` returned. So would a
    # callback that another thread is in the middle of when `stop` runs.
    # Once `@active` is cleared, `enable_tracepoints` does nothing until the
    # next `start`, so the first callback that runs leaves every tracepoint
    # off.
    #
    # One case remains open: a callback that is already past that check when
    # `stop` runs (on another thread, or interrupted by a signal handler that
    # calls `stop`) still switches the tracepoints back on, and `tracing`
    # reads true, until the next event. That event is recorded, and its
    # callback leaves every tracepoint off.
    def stop
      @active = false
      disable_tracepoints
      ::CodeTracer::KernelPatches.uninstall(self)
    end

    def trace_block(&block)
      raise ArgumentError, "no block given" unless block_given?

      start
      begin
        yield
      ensure
        stop
      end
    end

    # Flush trace to output directory - compatible with native recorder API
    def flush_trace
      @record.serialize('', @out_dir)
    end

    private

    def enable_tracepoints
      # From `stop` to the next `start`, a callback must not resume recording
      # (see `stop`).
      return unless @active

      @calls_tracepoint.enable
      @return_tracepoint.enable
      @raise_tracepoint.enable
      @block_call_tracepoint&.enable
      @block_return_tracepoint&.enable
      @tracing = true
      # We intentionally enable the line tracepoint after the other tracepoints
      # to avoid recording the initial activation call as a line event.
      @line_tracepoint.enable
    end

    def disable_tracepoints
      # We disable the line tracepoint first to avoid recording the deactivation
      # call as a line event.
      @line_tracepoint.disable
      @calls_tracepoint.disable
      @return_tracepoint.disable
      @raise_tracepoint.disable
      @block_call_tracepoint&.disable
      @block_return_tracepoint&.disable
      @tracing = false
    end

    # Collect local variables from the current binding and convert them
    # into CodeTracer values. Variables that refer to the recorder itself
    # (or its TraceRecord) are ignored to avoid serialising the entire
    # tracer state, which quickly leads to deep recursion and huge traces.
    def load_variables(binding)
      return [] if binding.nil?

      binding.local_variables.each_with_object([]) do |name, result|
        v = binding.local_variable_get(name)

        next if v.equal?(self) || v.equal?(@record)

        out = @record.to_value(v)
        result << [name, out]
      end
    end
  end
end
