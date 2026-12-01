## Native Ruby shipping and complete integration graph.
## Contract: this graph ships the same artifacts as `just build` and runs the
## real Ruby suites `just test` runs (gem installation, every test/test_*.rb,
## the CLI convention guard) plus the Cargo tests, unfiltered and without new
## skips.
## Test interpreters execute unchanged real suites; compilation uses typed Cargo
## and owning Nim producer actions, with a typed filesystem artifact transform.
import std/[os, strutils]
import repro_project_dsl
import repro_dsl_stdlib/foreign_env
import ruby_sdk_tools
import "../codetracer-trace-format-nim/build_writer_artifacts"

proc rubyAction(tool, id: string; args: seq[string];
                after: seq[BuildActionDef]; inputs: seq[string];
                outputs: seq[string] = @[];
                extraEnv: seq[(string, string)] = @[];
                refs: seq[string] = @[]): BuildActionDef =
  let call = publicCliCall(tool, tool, "", id & ".invoke", @[
    cliArgSeq("args", args, kind = cpkPositional)])
  result = buildAction(id, call, deps = combineActionDeps([], after),
    inputs = inputs, outputs = outputs, declaredOutputs = outputs,
    toolIdentityRefs = @[tool] & refs,
    dependencyPolicy = automaticMonitorPolicy(), env = extraEnv,
    scratchDirs = @["test/tmp", ".repro/build/ruby-test-tmp"],
    cacheable = false)

proc gemVersion(): string =
  ## The gems' version, from ``version.txt`` at this project's root.
  ##
  ## Read through ``activeProviderProjectRoot()``, never the working
  ## directory: a consumer such as CodeTracer runs this recipe as a
  ## cross-repo producer from its own root. Before a request arrives the
  ## provider also runs every ``build:`` body once with no project root (the
  ## startup pass), where nothing this body registers survives; the file is
  ## not read there, and the version is a placeholder.
  if providerStartupBodyActive():
    return "0.0.0"
  readFile(activeProviderProjectRoot() / "version.txt").strip

package codetracer_ruby_recorder:
  uses:
    "rustc >=1.85"
    "cargo >=1.85"
    "ruby-recorder-sdk"
    "nim >=2.2 <3.0"
    "nimble"
    "git"
    "bash"
    "just"
    "cp"
    "mv"
    "rm"
    "readlink"
    "dirname"
    "grep"
    "capnp"
    "zstd"
    # Workspace siblings the build reads by path: the extension's Cargo
    # build compiles codetracer-trace-format's crates and, through its
    # ``codetracer_trace_writer_nim`` adapter, codetracer-trace-format-nim's
    # Nim library; this recipe imports that repo's ``build_writer_artifacts``;
    # and the ct-print edge below compiles from nim-stew and nim-results (the
    # trace-format-nim package's nimble ``requires``). Naming them here is
    # what pins them in ``repro.lock``, so CI clones the revisions the build
    # was tested against.
    "codetracer-trace-format"
    "codetracer-trace-format-nim"
    "nim-stew"
    "nim-results"
    when defined(linux):
      "gcc"
      "clang"
    elif defined(macosx):
      "clang"
    when not defined(windows):
      # rb-sys's build script runs bindgen, which loads libclang; the
      # `clang` driver above does not carry the library.
      "libclang"
      "pkg-config"
      "openssl"
      # `zstd` above is the CLI only. `buildCtPrint` compiles and links
      # ct-print against `zstd.h`/libzstd and names `zstd-dev` on its edge on
      # POSIX; a constructor called from `build:` cannot provision a tool, so
      # this package must declare every selector in
      # build_writer_artifacts.CtPrintToolSelectors (the C compiler is
      # declared above), or buildCtPrint refuses the package.
      "zstd-dev"
    when defined(windows):
      # A range, so that path mode refuses an old gcc found first on PATH
      # (a Windows runner lists Free Pascal's gcc 2.95 ahead of a usable one,
      # which fails every C compile with "<header>: Invalid argument") and
      # falls through to the declared archive (WinLibs).
      "gcc >=12"
      # From codetracer-trace-format-nim 30bf1a1, buildCtPrint names zstd-dev
      # on Windows too (a MinGW libzstd), and refuses a package without it.
      "zstd-dev"
      "chocolatey"
    # Workspace siblings, resolved BY PATH: the native extension's
    # Cargo.toml path-depends on codetracer-trace-format's crates (among
    # them the Nim-backed codetracer_trace_writer_nim, whose build script
    # compiles codetracer-trace-format-nim's Nim library), and this recipe
    # imports codetracer-trace-format-nim's build_writer_artifacts
    # (ct-print). The storage-contract conformance test calls
    # codetracer_ctfs::recorder_conformance. Naming them here is what puts
    # their pinned revisions in this repo's repro.lock.
    "codetracer-trace-format"
    "codetracer-trace-format-nim"

  # The siblings the launcher-recorder-e2e job
  # (.github/workflows/launcher-recorder-e2e.yml, which calls codetracer's
  # reusable workflow of the same name) clones beside this checkout to build
  # the CodeTracer desktop core and the launcher and record a Ruby program
  # through them. The clone step resolves each one from this repo's committed
  # lock. No edge of this recipe reads them, so they are not `uses:` entries:
  # that would compile each one's recipe into this one and record its whole
  # dependency closure in repro.lock. `pinned:` only records the commit of
  # each checkout in repro.lock, and the job clones them at those commits.
  # The job also clones codetracer-trace-format and
  # codetracer-trace-format-nim, which `uses:` already pins.
  pinned:
    "codetracer"
    "codetracer-launcher"
    "codetracer-native-recorder"
    "nim-everywhere"
    "nim-acp"
    "nim-agent-harbor"
    "nim-agents"

  library codetracerRubyRecorder

  devEnv:
    when not defined(windows):
      useFlakeDevShell()
    activity "default"

  build:
    const root = "gems/codetracer-ruby-recorder/ext/native_tracer"
    const manifest = root / "Cargo.toml"
    const releaseRoot = root / "target/release"
    const rawBinary =
      when defined(windows): root / "target/x86_64-pc-windows-gnu/release/codetracer_ruby_recorder.dll"
      elif defined(macosx): releaseRoot / "libcodetracer_ruby_recorder.dylib"
      else: releaseRoot / "libcodetracer_ruby_recorder.so"
    # Actual Ruby platform ABI is checked below rather than silently falling
    # back to .so. Darwin's Ruby loader uses .bundle; Cargo emits .dylib.
    const dlext = (when defined(macosx): "bundle" else: "so")
    const extension = releaseRoot / ("codetracer_ruby_recorder." & dlext)
    const nimRoot = "../codetracer-trace-format-nim"
    let cargoInputs = @[manifest, root / "Cargo.lock", root / "src",
      root / "tests",
      "../codetracer-trace-format/Cargo.toml", "../codetracer-trace-format/src",
      "../codetracer-trace-format/codetracer_trace_writer_nim",
      "../codetracer-trace-format/codetracer_ctfs",
      nimRoot / "src", nimRoot / "include", nimRoot / "build_ffi.nims",
      nimRoot / "build_ffi_flags.nim"]
    let buildEnv =
      when defined(windows): @[("CARGO_BUILD_TARGET", "x86_64-pc-windows-gnu")]
      else: newSeq[(string, string)]()
    let extensionBuild = cargo.build(release = true, manifestPath = manifest,
      actionId = "codetracer-ruby-recorder.cargo-build",
      extraInputs = cargoInputs, extraOutputs = @[rawBinary], extraEnv = buildEnv)
    for action in [extensionBuild]:
      appendRegisteredActionToolIdentityRefs(action.id,
        ["cargo", "rustc", "ruby-recorder-sdk", "nim", "nimble", "git", "capnp", "zstd"])
      when defined(linux):
        appendRegisteredActionToolIdentityRefs(action.id, ["gcc", "clang", "libclang", "pkg-config", "openssl"])
      elif defined(macosx):
        appendRegisteredActionToolIdentityRefs(action.id, ["clang", "libclang", "pkg-config", "openssl"])
      else:
        appendRegisteredActionToolIdentityRefs(action.id, ["gcc"])
    let extensionCopy = fs.copyFile(source = rawBinary, output = extension,
      actionId = "codetracer-ruby-recorder.ruby-extension-artifact",
      after = @[extensionBuild])
    discard collect("default", @[extensionCopy])

    let testsBuild = cargo.test(noRun = true, manifestPath = manifest,
      actionId = "codetracer-ruby-recorder.cargo-test-build",
      after = @[extensionBuild], extraInputs = cargoInputs,
      extraOutputs = @[root / "target/debug/deps"])
    let testsRun = cargo.test(manifestPath = manifest,
      actionId = "codetracer-ruby-recorder.cargo-test-run",
      after = @[testsBuild.action],
      extraInputs = cargoInputs & @[root / "target/debug/deps"])
    for action in [testsBuild.action, testsRun.action]:
      appendRegisteredActionToolIdentityRefs(action.id,
        ["cargo", "rustc", "ruby-recorder-sdk", "nim", "nimble", "git", "capnp", "zstd"])
      when defined(linux):
        appendRegisteredActionToolIdentityRefs(action.id, ["gcc", "clang", "libclang", "pkg-config", "openssl"])
      elif defined(macosx):
        appendRegisteredActionToolIdentityRefs(action.id, ["clang", "libclang", "pkg-config", "openssl"])
      else:
        appendRegisteredActionToolIdentityRefs(action.id, ["gcc"])

    # Reprobuild runs every ``build:`` body once more while the provider
    # starts, with no request and so no project root
    # (``activeProviderProjectRoot()`` is empty). Only a real invocation
    # registers this package's graph: the startup pass's registrations are
    # reset before it. The decoder's dependency directories are absolute paths
    # under the project root, and ``buildCtPrint`` refuses any other, so in the
    # startup pass the decoder and the tests that need it are not constructed.
    # ``providerStartupBodyActive()`` says which pass this is; an empty root
    # during a real invocation is a planning fault, so it is not tested for.
    if not providerStartupBodyActive():
      # ct-print imports the trace-format-nim package's nimble ``requires``
      # (``stew``, ``results``). They are compiled from the pinned sibling
      # checkouts named here and from nowhere else: ``buildCtPrint`` passes
      # ``--noNimblePath`` with these directories, and Reprobuild compiles Nim on
      # a scratch HOME, so the user's ``~/.nimble`` (which the cargo build's
      # ``build.rs`` populates) is never visible to this edge. That is also why
      # the edge no longer needs ordering after the cargo build.
      const nimDependencyRoots = ["../nim-stew", "../nim-results"]
      var nimDependencyDirs: seq[string] = @[]
      for dependencyRoot in nimDependencyRoots:
        nimDependencyDirs.add(normalizedPath(activeProviderProjectRoot() / dependencyRoot))
      let decoder = buildCtPrint(nimRoot, nimDependencyDirs = nimDependencyDirs)
      let testInputs = @["test/*.rb", "test/programs", "test/fixtures",
        "gems/*/*.gemspec", "gems/*/lib", "gems/*/bin",
        "gems/*/README.md", "gems/codetracer-ruby-recorder/ext/native_tracer/extconf.rb",
        "tests", "Justfile", "version.txt",
        "Gemfile", "Gemfile.lock", extension, ctPrintPath(nimRoot)]
      let testEnv = @[("TMPDIR", activeProviderProjectRoot() / ".repro/build/ruby-test-tmp")]
      # This checks the actual supplied Ruby ABI; a mismatch is an explicit
      # provisioning failure, never an ambient Ruby fallback or skipped suite.
      let abi = rubyAction("ruby-recorder-sdk", "codetracer-ruby-recorder.ruby-abi", @[
        "-rrbconfig", "-e", "abort('Ruby version mismatch') unless RUBY_VERSION == '3.4.8'; abort('Ruby DLEXT mismatch') unless RbConfig::CONFIG.fetch('DLEXT') == '" & dlext & "'"],
        @[extensionCopy, decoder], @[extension, ctPrintPath(nimRoot)])
      let gemCompilerRefs =
        when defined(linux): @["gcc", "clang", "pkg-config", "openssl"]
        elif defined(macosx): @["clang", "pkg-config", "openssl"]
        else: @["gcc"]
      let gemInstall = rubyAction("ruby-recorder-sdk", "codetracer-ruby-recorder.gem-installation",
        @["-Itest", "test/gem_installation.rb"], @[abi, testsRun.action], testInputs,
        outputs = @["gems/codetracer-ruby-recorder/codetracer-ruby-recorder-" & gemVersion() & ".gem",
          "gems/codetracer-pure-ruby-recorder/codetracer-pure-ruby-recorder-" & gemVersion() & ".gem"],
        extraEnv = testEnv,
        refs = @["just", "cargo", "rustc", "nim", "nimble", "git", "bash",
          "capnp", "zstd", "cp", "mv", "rm", "readlink"] & gemCompilerRefs)
      let fullRuby = rubyAction("ruby-recorder-sdk", "codetracer-ruby-recorder.ruby-full-suite",
        @["-Itest", "-e", "Dir[\"test/test_*.rb\"].each { |f| require File.expand_path(f) }"],
        @[gemInstall], testInputs, extraEnv = testEnv)
      let guard = rubyAction("bash", "codetracer-ruby-recorder.cli-convention",
        @["tests/verify-cli-convention-no-silent-skip.sh"], @[fullRuby], testInputs,
        refs = @["ruby-recorder-sdk", "dirname", "grep"])
      discard collect("test", @[guard])
    # Preserve the previously published Cargo-only alias for existing callers.
    # The full canonical named collection remains .#test, unshadowed by test/.
    discard collect("cargo-test", @[testsRun.action])
