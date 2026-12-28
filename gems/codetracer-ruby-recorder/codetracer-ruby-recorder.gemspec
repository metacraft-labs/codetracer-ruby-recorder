Gem::Specification.new do |spec|
  spec.name          = 'codetracer-ruby-recorder'
  # Prefer the repository-root version.txt when building from a checkout;
  # the copy shipped inside the gem is what an installed CLI reads.
  repo_version_file = File.expand_path('../../version.txt', __dir__)
  gem_version_file = File.expand_path('version.txt', __dir__)
  version_file = File.file?(repo_version_file) ? repo_version_file : gem_version_file
  spec.version       = File.read(version_file).strip
  spec.authors       = ['Metacraft Labs']
  spec.email         = ['info@metacraft-labs.com']

  spec.summary       = 'CodeTracer Ruby recorder with native extension'
  spec.description   = 'Ruby tracer that records execution steps via a Rust native extension.'
  spec.license       = 'Apache-2.0'
  spec.homepage      = 'https://github.com/metacraft-labs/codetracer-ruby-recorder'

  spec.files         = Dir[
    'lib/**/*',
    'ext/native_tracer/**/{Cargo.toml,*.rs}',
    'ext/native_tracer/extconf.rb',
    'ext/native_tracer/target/release/*'
  ] + ['version.txt']
  spec.require_paths = ['lib']
  spec.extensions    = []
  spec.bindir        = 'bin'
  spec.executables   = ['codetracer-ruby-recorder']

  spec.add_development_dependency 'rb_sys', '~> 0.9'
end
