# frozen_string_literal: true

# The Nix packages copy installed files one by one (native) or from a
# short list of globs (pure). A gemspec file that never lands in the
# package makes the installed CLI die with LoadError; a missing
# version.txt makes `--version` print "unknown".
#
# This check compares the files each gemspec names with the files the
# matching Nix package installs, without building the flake.

require 'minitest/autorun'
require 'rbconfig'

class NixPackageFilesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  FLAKE = File.read(File.join(ROOT, 'flake.nix'))

  def test_native_nix_package_installs_every_gemspec_runtime_file
    gemspec_files = gemspec_runtime_files('gems/codetracer-ruby-recorder',
                                          'codetracer-ruby-recorder.gemspec')
    installed = native_installed_sources
    missing = gemspec_files.reject { |rel| installed.include?(rel) }
    problems = []
    problems << 'does not install version.txt, so --version prints unknown' unless flake_copies_version?(native_install_phase)
    problems << "does not install gemspec files: #{missing.inspect}" unless missing.empty?
    assert_empty problems, "native Nix package #{problems.join('; ')}\ninstalled: #{installed.inspect}"
  end

  def test_pure_nix_package_installs_every_gemspec_runtime_file
    gemspec_files = gemspec_runtime_files('gems/codetracer-pure-ruby-recorder',
                                          'codetracer_pure_ruby_recorder.gemspec')
    installed = pure_installed_sources
    missing = gemspec_files.reject { |rel| installed.include?(rel) }
    problems = []
    problems << 'does not install version.txt, so --version prints unknown' unless flake_copies_version?(pure_install_phase)
    problems << "does not install gemspec files: #{missing.inspect}" unless missing.empty?
    assert_empty problems, "pure Nix package #{problems.join('; ')}\ninstalled: #{installed.inspect}"
  end

  def gemspec_runtime_files(gem_dir, gemspec_name)
    Dir.chdir(File.join(ROOT, gem_dir)) do
      spec = Gem::Specification.load(gemspec_name)
      files = spec.files.map { |path| path.sub(%r{\A\./}, '') }
      spec.executables.each { |exe| files << File.join(spec.bindir, exe) }
      files.uniq!
      # Runtime files the CLI loads: lib sources, the bin wrapper, and
      # the native extension the loader opens. Cargo manifests stay in
      # the source gem and are not needed to run the installed program.
      files.select do |path|
        absolute = File.join(ROOT, gem_dir, path)
        File.file?(absolute) && (
          path.start_with?('lib/') || path.start_with?('bin/') ||
          path.end_with?('.so', '.dylib', '.bundle')
        )
      end
    end
  end

  def native_install_phase
    FLAKE[/installPhase = ''(.*?)'';/m, 1] or flunk 'native installPhase not found in flake.nix'
  end

  def pure_install_phase
    block = FLAKE[/codetracer-pure-ruby-recorder = pkgs.stdenv.mkDerivation \{.*?\n          \};/m]
    flunk 'pure Nix package not found in flake.nix' unless block

    block[/buildPhase = ''(.*?)'';/m, 1] or flunk 'pure buildPhase not found in flake.nix'
  end

  def native_installed_sources
    phase = native_install_phase
    sources = []
    phase.scan(%r{cp(?:\s+-\S+)*\s+"\$GEM_ROOT/([^"]+)"}) { sources << Regexp.last_match(1) }
    phase.scan(%r{cp(?:\s+-\S+)*\s+\$GEM_ROOT/(\S+)}) { sources << Regexp.last_match(1) }
    sources << 'version.txt' if flake_copies_version?(phase)
    if phase.include?('libcodetracer_ruby_recorder') || phase.include?('codetracer_ruby_recorder.')
      dlext = RbConfig::CONFIG.fetch('DLEXT')
      sources << "ext/native_tracer/target/release/codetracer_ruby_recorder.#{dlext}"
      sources << "ext/native_tracer/target/release/libcodetracer_ruby_recorder.#{dlext}"
    end
    expand_copied_trees(sources, File.join(ROOT, 'gems/codetracer-ruby-recorder'))
  end

  def pure_installed_sources
    phase = pure_install_phase
    gem_root = File.join(ROOT, 'gems/codetracer-pure-ruby-recorder')
    sources = []
    sources << 'bin/codetracer-pure-ruby-recorder' if phase.include?('bin/codetracer-pure-ruby-recorder')
    if phase.match?(%r{lib/\*})
      Dir.glob(File.join(gem_root, 'lib', '**', '*')).each do |path|
        next unless File.file?(path)

        sources << path.delete_prefix("#{gem_root}/")
      end
    end
    sources << 'version.txt' if flake_copies_version?(phase)
    sources.uniq
  end

  def flake_copies_version?(phase)
    phase.include?('version.txt')
  end

  def expand_copied_trees(sources, gem_root)
    expanded = []
    sources.each do |source|
      absolute = File.join(gem_root, source)
      if File.directory?(absolute)
        Dir.glob(File.join(absolute, '**', '*')).each do |path|
          expanded << path.delete_prefix("#{gem_root}/") if File.file?(path)
        end
      else
        expanded << source
      end
    end
    expanded.uniq
  end
end
