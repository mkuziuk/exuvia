#!/bin/zsh
# Compile the controller and its unit tests from the same locked sources.
# The disposable CI Mac can run both binaries without a Rust installation.
set -euo pipefail
cd "${0:A:h:h}"
build_flags=()
case "$#:${1:-}" in
  0:) ;;
  1:--ci-fixtures)
    # Keep release assertions and overflow settings. Skip LLVM optimization
    # only for the two disposable fixture binaries. Dependencies stay cached.
    build_flags=(--features ci-fixtures --config profile.release.package.exuvia.opt-level=0) ;;
  *) print -u2 'usage: build-controller.zsh [--ci-fixtures]'; exit 64 ;;
esac
unit_tests=$(cargo build --locked --release --all-targets --target-dir target "${build_flags[@]}" \
  --message-format=json-render-diagnostics | /usr/bin/jq -ser '
    [ .[] | select(.reason == "compiler-artifact" and .target.name == "exuvia"
                   and .profile.test and .executable != null) | .executable ]
    | if length == 1 then .[0] else error("missing or ambiguous Rust test binary") end')
/usr/bin/install -m 755 "$unit_tests" target/release/exuvia-tests
