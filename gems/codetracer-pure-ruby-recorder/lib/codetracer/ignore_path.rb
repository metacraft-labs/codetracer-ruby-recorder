# frozen_string_literal: true

# Which source paths a recording leaves out.
#
# The decision uses the real locations of this Ruby, its gems, and the
# recorder's own files, compared as whole path components. A substring
# such as `recorder.rb`, `lib/ruby` or `gems/` is not enough: a user's
# `my_recorder.rb`, `lib/ruby_scripts/app.rb`, or a program under a folder
# named `gems/` is still the user's program.
#
# Left out:
# * `<internal:` paths (C-level Ruby frames);
# * `*.gemspec` files — a gem's specification is Ruby that RubyGems
#   evaluates whenever it activates the gem, and it lives in
#   `<gem home>/specifications/`, beside `gems/` rather than inside it;
# * this Ruby's standard library (`RbConfig` library directories);
# * installed gems (`Gem.path`, `Gem.default_dir`, Bundler bundle and
#   `path:` / `git:` gem roots, including gem homes under the user's
#   home folder and a local `vendor/bundle`);
# * the recorder's own files (and the Rack middleware gem when it is loaded).
#
# The program being recorded is kept even when it lies inside a gem
# folder: that gem's root is a keep prefix for this run. When a keep
# prefix and an ignore root both match, the longer (more specific)
# folder wins, so `Gem.path` does not hide `lib/` beside the gem's
# entry file.
#
# Paths are expanded and, when the file exists, resolved through symlinks
# so a version-manager shim or a relative program path still matches.

require 'rbconfig'

module CodeTracer
  module IgnorePath
    STDLIB_CONFIG_KEYS = %w[
      rubylibdir
      rubyarchdir
      sitedir
      sitelibdir
      sitearchdir
      vendordir
      vendorlibdir
      vendorarchdir
    ].freeze

    module_function

    # Roots and keep-paths for one recording. `program` is the file the
    # CLI loaded, or nil for the library API.
    def configuration(program: nil)
      keep = program_keep_paths(program)
      gem_root = installed_gem_root_containing(program)
      keep.concat(path_forms(gem_root)) if gem_root
      [ignore_roots, keep.uniq]
    end

    def ignore?(path, program: nil, roots: nil, keep: nil)
      return true if path.nil? || path.empty?
      return true if path.start_with?('<internal:')
      # See the module comment: gemspecs sit beside `gems/`, and RubyGems
      # evaluates them while the program is running.
      return true if path.end_with?('.gemspec')

      roots, keep = configuration(program: program) if roots.nil? || keep.nil?
      candidates = path_forms(path)
      best_keep = longest_match(candidates, keep)
      best_root = longest_match(candidates, roots)
      return false if best_keep && (best_root.nil? || best_keep >= best_root)

      !best_root.nil?
    end

    def ignore_roots
      roots = []
      roots.concat(stdlib_roots)
      roots.concat(gem_roots)
      roots.concat(recorder_roots)
      canonical_roots(roots)
    end

    def stdlib_roots
      STDLIB_CONFIG_KEYS.filter_map { |key| RbConfig::CONFIG[key] }
    end

    def gem_roots
      roots = []
      roots.concat(gem_homes)
      if defined?(Gem)
        Gem.loaded_specs.each_value do |spec|
          roots << spec.full_gem_path if spec.respond_to?(:full_gem_path)
        end
      end
      roots.concat(bundler_gem_roots)
      roots
    end

    def gem_homes
      homes = []
      if defined?(Gem)
        homes.concat(Array(Gem.path))
        homes << Gem.default_dir if Gem.default_dir
        homes << Gem.dir if Gem.respond_to?(:dir) && Gem.dir
      end
      homes.concat(bundler_bundle_paths)
      homes.compact
    end

    # Bundler raises GemfileNotFound from `bundle_path` / `load` when the
    # process has required Bundler but has no Gemfile. That must not abort
    # the recording.
    def bundler_bundle_paths
      return [] unless defined?(Bundler)

      paths = []
      begin
        paths << Bundler.bundle_path.to_s if Bundler.respond_to?(:bundle_path)
      rescue Exception
        # Bundler is present but not set up for this process.
      end
      paths
    end

    def bundler_gem_roots
      return [] unless defined?(Bundler)

      roots = []
      begin
        Bundler.load.specs.each do |spec|
          roots << spec.full_gem_path if spec.respond_to?(:full_gem_path)
        end
      rescue Exception
        # Bundler is present but not set up for this process.
      end
      roots
    end

    def installed_gem_root_containing(program)
      return nil if program.nil? || program.to_s.empty?

      forms = path_forms(program.to_s)
      gem_homes.each do |home|
        gem_install_dirs(home).each do |gems_dir|
          forms.each do |form|
            next unless under?(form, gems_dir)

            name = form[(normalize(gems_dir).length + 1)..].to_s.split('/').first
            return File.join(gems_dir, name) if name && !name.empty?
          end
        end
      end

      spec_roots = []
      if defined?(Gem)
        Gem.loaded_specs.each_value do |spec|
          spec_roots << spec.full_gem_path if spec.respond_to?(:full_gem_path)
        end
      end
      spec_roots.concat(bundler_gem_roots)
      canonical_roots(spec_roots).find do |gem_root|
        forms.any? { |form| under?(form, gem_root) }
      end
    end

    def gem_install_dirs(home)
      dirs = []
      gems_dir = File.join(home.to_s, 'gems')
      dirs << gems_dir if File.directory?(gems_dir)
      Dir.glob(File.join(home.to_s, 'ruby', '*', 'gems')).each do |path|
        dirs << path if File.directory?(path)
      end
      dirs
    rescue StandardError
      []
    end

    def recorder_roots
      roots = []
      gem_root = File.expand_path('../..', __dir__)
      roots << gem_root
      ext_dir = File.join(gem_root, 'ext', 'native_tracer')
      roots << ext_dir if File.directory?(ext_dir)
      if defined?(CodeTracer::Rack::Middleware)
        location = CodeTracer::Rack::Middleware.instance_method(:call).source_location
        roots << gem_root_from_file(location[0]) if location && location[0]
      end
      roots.compact
    end

    def gem_root_from_file(file)
      dir = File.dirname(File.expand_path(file))
      dir = File.dirname(dir) while File.basename(dir) != 'lib' && dir != File.dirname(dir)
      File.basename(dir) == 'lib' ? File.dirname(dir) : File.dirname(File.expand_path(file))
    end

    def program_keep_paths(program)
      return [] if program.nil? || program.to_s.empty?

      path_forms(program.to_s)
    end

    def canonical_roots(paths)
      paths.compact.flat_map { |path| path_forms(path.to_s) }.reject(&:empty?).uniq
    end

    def path_forms(path)
      expanded = File.expand_path(path)
      forms = [normalize(path), normalize(expanded)]
      begin
        forms << normalize(File.realpath(expanded))
      rescue StandardError
        # The path may not exist (an `<internal:` frame, a deleted file).
      end
      forms.uniq
    end

    def normalize(path)
      path.to_s.tr('\\', '/').sub(%r{/+\z}, '')
    end

    def same_path?(left, right)
      normalize(left) == normalize(right)
    end

    # True when +path+ is +root+ or a file under it, compared as whole
    # path components so `lib/ruby` does not match `lib/ruby_scripts`.
    def under?(path, root)
      path = normalize(path)
      root = normalize(root)
      return false if path.empty? || root.empty?

      path == root || path.start_with?("#{root}/")
    end

    def longest_match(candidates, prefixes)
      best = nil
      candidates.each do |candidate|
        prefixes.each do |prefix|
          next unless under?(candidate, prefix)

          length = normalize(prefix).length
          best = length if best.nil? || length > best
        end
      end
      best
    end
  end
end
