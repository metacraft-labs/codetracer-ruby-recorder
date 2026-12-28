alias t := test

cargo_build_target_opt := if os_family() == "windows" { "--target x86_64-pc-windows-gnu" } else { "" }

# Primary build target: every repo exposes `just build` as its one
# entry point for building the project. Builds the native extension
# via `build-extension`; the packaged gem is produced separately by
# `build-gem`.
build: build-extension

test: ensure-ct-print cargo-test
    ruby -Itest test/gem_installation.rb
    ruby -Itest -e 'Dir["test/test_*.rb"].each { |f| require File.expand_path(f) }'
    just verify-cli-convention
    just verify-no-private-spec-references
    bash tests/test_build_extension_target_dir.sh
    bash tests/test_recipe_reads_project_files_from_its_root.sh

# Full native Rust tests also belong to both test surfaces.
cargo-test:
    cargo test --manifest-path gems/codetracer-ruby-recorder/ext/native_tracer/Cargo.toml

ensure-ct-print:
    @if ! command -v ct-print >/dev/null 2>&1 && [ ! -x ../codetracer-trace-format-nim/ct-print ]; then \
        cd ../codetracer-trace-format-nim && nimble buildCtPrint -y; \
    fi

# Verify the recorder CLI complies with the recorder CLI convention
# (CTFS-only output, `--out-dir` / `--version`, the env-var fallbacks).
# See tests/verify-cli-convention-no-silent-skip.sh for the assertion list.
verify-cli-convention:
    bash tests/verify-cli-convention-no-silent-skip.sh

# Verify no tracked file cites the private repositories that hold CodeTracer's
# specifications, policies and milestone plans, or an internal milestone ID:
# this repository is public, so such rules are stated in place instead.
# See tests/verify-no-private-spec-references.sh for the patterns.
verify-no-private-spec-references:
    bash tests/verify-no-private-spec-references.sh

bench pattern="*" write_report="console":
    ruby test/benchmarks/run_benchmarks.rb '{{pattern}}' --write-report={{write_report}}

# The directory the gem's loader (`load_extension!` in
# gems/codetracer-ruby-recorder/lib/codetracer/native.rb), the gemspec and every
# consumer read the extension from. `build-extension` passes it to cargo as
# `--target-dir`, which outranks CARGO_TARGET_DIR / CARGO_BUILD_TARGET_DIR
# (https://doc.rust-lang.org/cargo/reference/config.html#buildtarget-dir):
# runners that export a shared target directory must not move the build to a
# place nothing reads.
ext_target_dir := "gems/codetracer-ruby-recorder/ext/native_tracer/target"

build-extension:
    cargo build {{ cargo_build_target_opt }} --release --target-dir {{ ext_target_dir }} --manifest-path gems/codetracer-ruby-recorder/ext/native_tracer/Cargo.toml
    # Only a Windows build promotes the x86_64-pc-windows-gnu output. On Linux
    # and macOS a leftover cross-target directory (an earlier Windows cross
    # build) must not replace the host build.
    if [ "{{ cargo_build_target_opt }}" = "--target x86_64-pc-windows-gnu" ] && [ -d "{{ ext_target_dir }}/x86_64-pc-windows-gnu/release" ]; then \
        rm -rf {{ ext_target_dir }}/release; \
        cp -r {{ ext_target_dir }}/x86_64-pc-windows-gnu/release {{ ext_target_dir }}; \
        mv {{ ext_target_dir }}/release/codetracer_ruby_recorder.dll {{ ext_target_dir }}/release/codetracer_ruby_recorder.so; \
    fi
    # Ensure the name `require` wants exists as a real file (not an absolute
    # symlink) so that gem build/install works correctly. The copy keeps the
    # link target's mtime, so a newer cargo output still replaces it below.
    # cargo names the cdylib `libcodetracer_ruby_recorder.<so|dylib>`; Ruby's
    # DLEXT is `so` on Linux and `bundle` on macOS. A build that leaves no
    # such file fails here rather than exiting 0 with nothing for the loader
    # to load.
    @release_dir="{{ ext_target_dir }}/release"; \
    dlext=$(ruby -e 'print RbConfig::CONFIG["DLEXT"]' 2>/dev/null || echo "so"); \
    target="$release_dir/codetracer_ruby_recorder.$dlext"; \
    if [ -L "$target" ]; then \
        real=$(readlink -f "$target"); \
        rm "$target"; \
        cp -p "$real" "$target"; \
    fi; \
    for src in "$release_dir/libcodetracer_ruby_recorder.$dlext" "$release_dir/libcodetracer_ruby_recorder.dylib"; do \
        if [ -f "$src" ] && { [ ! -f "$target" ] || [ "$src" -nt "$target" ]; }; then cp "$src" "$target"; break; fi; \
    done; \
    if [ ! -f "$target" ]; then \
        echo "error: cargo reported success but $target does not exist; $release_dir holds: $(ls -A "$release_dir" 2>/dev/null | tr '\n' ' ')" >&2; \
        exit 1; \
    fi

format-rust:
    cargo fmt --manifest-path gems/codetracer-ruby-recorder/ext/native_tracer/Cargo.toml

# nixfmt comes from the dev shell's pinned nixpkgs; a missing one is an error,
# so the verdict does not depend on the caller's ambient PATH.
format-nix:
    command -v nixfmt >/dev/null || { echo "nixfmt not found: run inside the dev shell (nix develop)" >&2; exit 1; }
    find . -name '*.nix' -not -path './.git/*' -print0 | xargs -0 nixfmt

format-ruby:
    if command -v bundle >/dev/null && bundle exec rubocop -v >/dev/null 2>&1; then bundle exec rubocop -A; else echo "Ruby formatter not available; skipping"; fi

format:
    just format-rust
    just format-ruby
    just format-nix

lint-rust:
    cargo fmt --check --manifest-path gems/codetracer-ruby-recorder/ext/native_tracer/Cargo.toml

lint-nix:
    command -v nixfmt >/dev/null || { echo "nixfmt not found: run inside the dev shell (nix develop)" >&2; exit 1; }
    find . -name '*.nix' -not -path './.git/*' -print0 | xargs -0 nixfmt --check

lint-ruby:
    if command -v bundle >/dev/null && bundle exec rubocop -v >/dev/null 2>&1; then bundle exec rubocop; else echo "rubocop not available; skipping"; fi

lint:
    just lint-rust
    just lint-ruby
    just lint-nix
    just verify-cli-convention
    just verify-no-private-spec-references

alias fmt := format

# Bump version in version.txt (usage: just bump-version 0.2.0, or patch/minor/major)
bump-version version:
    #!/usr/bin/env python3
    import pathlib, re
    raw = "{{version}}"
    cur_file = pathlib.Path("version.txt")
    cur = cur_file.read_text().strip() if cur_file.exists() else "0.1.0"
    if re.match(r"^\d+\.\d+\.\d+$", raw):
        new = raw
    else:
        a, b, p = map(int, cur.split("."))
        if raw == "major": new = f"{a+1}.0.0"
        elif raw == "minor": new = f"{a}.{b+1}.0"
        elif raw == "patch": new = f"{a}.{b}.{p+1}"
        else: raise SystemExit(f"unknown bump component: {raw!r}")
    cur_file.write_text(new + "\n")
    # Each CLI gem ships its own copy so `--version` works after `gem install`.
    for gem_version in (
        pathlib.Path("gems/codetracer-ruby-recorder/version.txt"),
        pathlib.Path("gems/codetracer-pure-ruby-recorder/version.txt"),
    ):
        gem_version.write_text(new + "\n")
    print(f"version.txt: {cur} -> {new}")

# --- Packaging UX ---
# The standard `build-package` / `verify-package <channel>` packaging
# recipes, for the Ruby language-ecosystem recorder. Single channel:
# rubygems.

# Build a release artifact for the given channel.
# Supported channels: rubygems
build-package channel:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{channel}}" in
        rubygems)
            just build-extension
            cd gems/codetracer-ruby-recorder && gem build *.gemspec
            ;;
        *)
            echo "::error::unknown channel '{{channel}}'. Ruby recorder only supports 'rubygems'." >&2
            exit 1
            ;;
    esac

# Verify the artifact produced by `build-package <channel>`.
verify-package channel:
    #!/usr/bin/env python3
    import os, shutil, subprocess, sys
    from pathlib import Path
    ch = "{{channel}}"
    strict = os.environ.get("CT_VERIFY_STRICT") == "1"
    if ch != "rubygems":
        print(f"::error::unknown channel {ch!r}; Ruby recorder only supports 'rubygems'")
        sys.exit(1)
    gem_dir = Path("gems/codetracer-ruby-recorder")
    gems = list(gem_dir.glob("*.gem"))
    if not gems:
        print(f"[verify] no .gem in {gem_dir} — run `just build-package rubygems` first")
        sys.exit(0 if not strict else 1)
    if shutil.which("gem"):
        for g in gems:
            subprocess.run(["gem", "specification", str(g)], check=True, capture_output=True)
            print(f"[verify] gem {g.name} OK")
    else:
        if strict:
            print("::error::gem required in strict mode"); sys.exit(1)
        print("[verify] SKIP: gem not on PATH")

# Per-channel shortcut.
build-gem:
    just build-package rubygems

verify-gem:
    just verify-package rubygems

# --- Request Panel demo and fixture --------------------------------------

# Record the Ruby web demo app under the recorder and open the recorded
# session in the CodeTracer GUI with its Request Panel populated.
#
# This is the Ruby row of the `just demo-request-panel <lang>` convention
# established by codetracer's own Request Panel demo recipe.  The
# container-production half lives here (only this repo can record Ruby); the
# GUI half is codetracer's, so
# `direnv exec ../codetracer just demo-request-panel ruby` calls back into this
# recipe with `CODETRACER_DEMO_DIR` set and then opens the result.
#
# What is real: a real Sinatra (or Rails) app served over real HTTP by a real
# recorded process, and real `web-request` span records in the container's
# `spans.dat` (meta.dat bit 13, set by the writer because spans were
# registered).  Nothing is synthesised — that was the earlier, synthetic
# Request Panel demo, which this replaces for Ruby.
#
# FRAMEWORK selects the demo app: sinatra (default) or rails.
demo-request-panel-ruby FRAMEWORK="sinatra":
    #!/usr/bin/env bash
    set -euo pipefail
    demo_dir="${CODETRACER_DEMO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/codetracer/demos/request-panel-ruby}"
    echo "=== Request Panel demo (recorded web session) — ruby/{{FRAMEWORK}} ==="
    just build-extension
    rm -rf "$demo_dir"
    mkdir -p "$demo_dir"
    ruby test-programs/web/session_driver.rb \
        --framework {{FRAMEWORK}} --trace-dir "$demo_dir" --print-spans
    echo "[demo] recorded session in $demo_dir"
    if [ -n "${CODETRACER_DEMO_RECORD_ONLY:-}" ]; then
      # Invoked as the container-production half of codetracer's
      # `just demo-request-panel ruby`, which opens the GUI itself.
      exit 0
    fi
    if command -v ct >/dev/null 2>&1; then
      echo "[demo] launching the GUI; the REQUESTS panel docks itself once the"
      echo "[demo] first delta arrives (bottom edge strip if you close it)."
      exec ct replay -t "$demo_dir"
    fi
    echo "[demo] no 'ct' on PATH — open it by hand with:"
    echo "         ct replay -t $demo_dir"
    echo "[demo] (or run this through codetracer's recipe, which supplies ct:"
    echo "         direnv exec ../codetracer just demo-request-panel ruby)"

# Regenerate the committed Ruby request-panel fixture consumed by codetracer's
# `vm_ruby_request_panel_rows` ViewModel test.
#
# OUT is a directory in the codetracer checkout; the recorded trace folder (the
# `.ct` container plus the recorded app sources) is written there.  Run this
# whenever the demo app or the span metadata changes, then commit the result in
# codetracer — the fixture is checked in so the ViewModel test needs no Ruby
# toolchain.
record-request-panel-fixture OUT FRAMEWORK="sinatra":
    #!/usr/bin/env bash
    set -euo pipefail
    just build-extension
    rm -rf "{{OUT}}"
    mkdir -p "{{OUT}}"
    ruby test-programs/web/session_driver.rb \
        --framework {{FRAMEWORK}} --trace-dir "{{OUT}}" --print-spans
    # The bundled sources are keyed by the recording machine's ABSOLUTE paths,
    # so they are pure churn in a checked-in fixture and the ViewModel test
    # reads only the container.  `demo-request-panel-ruby` keeps them, because
    # opening that session in the GUI does want the code.
    rm -rf "{{OUT}}/meta_dat"
    echo "[fixture] wrote {{OUT}}"

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh

# lint-nix must not depend on an ambient nixfmt. Runs `nix develop`.
test-lint-nix:
    bash tests/test_lint_nix_requires_pinned_nixfmt.sh
