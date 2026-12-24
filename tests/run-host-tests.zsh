#!/bin/zsh
# Run only the deterministic host suites. Live acceptance uses separate protocols.
set -euo pipefail
cd "${0:A:h:h}"

[[ $(uname -sm) == 'Darwin arm64' ]] || {
  print -u2 'Host tests require an Apple Silicon Mac.'
  exit 2
}
for tool in /usr/bin/jq git python3 ffmpeg ffprobe; do
  command -v "$tool" >/dev/null || { print -u2 "Missing host test dependency: $tool"; exit 2; }
done
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else "Python 3.9 or newer is required")'
ffmpeg -nostdin -v error -f lavfi -i color=size=16x16 -frames:v 1 -c:v libx264 -f null - || {
  print -u2 'Video tests require FFmpeg with libx264.'
  exit 2
}
case "$#:${1:-}" in
  0:) zsh tests/build-controller.zsh ;;
  1:--prebuilt) ;; # The disposable Mac verified both binaries before handoff.
  *) print -u2 'usage: run-host-tests.zsh [--prebuilt]'; exit 64 ;;
esac

# Keep user credentials, Git preferences and harness overrides out of tests.
# Only the version stub belongs on PATH. The suites select other mocks explicitly.
scratch=$(mktemp -d /tmp/host-tests.XXXXXXXX)
trap '/bin/rm -rf "$scratch"' EXIT
mkdir "$scratch/home" "$scratch/bin"
ln -s "$PWD/tests/mocks/codex" "$scratch/bin/codex"

print -r -- 'Running Rust controller tests'
/usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
  target/release/exuvia-tests

suites=(
  test_host_checks.py
  test_ci_guest.py
  test_controller.zsh
  test_kvm_runner.py
  test_kvm_controller.zsh
  test_workflow.zsh
  test_collect.zsh
  test_secret.zsh
  test_video.zsh
  test_video_worker.py
  test_exuvia.zsh
  test_platform_state.zsh
  test_concurrency.zsh
  test_teardown_dispatch.zsh
  test_linux_exuvia.zsh
  test_linux_x64.zsh
  test_windows_transport.zsh
  test_windows_exuvia.zsh
  test_linux_ui.py
  test_windows_ui.py
  test_exuvia_launcher.py
)

for suite in "${suites[@]}"; do
  print -r -- "Running tests/$suite"
  case ${suite:e} in
    py) runner=python3 ;;
    zsh) runner=/bin/zsh ;;
    *) exit 2 ;;
  esac
  /usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
    PYTHONDONTWRITEBYTECODE=1 "$runner" "tests/$suite"
done
print -r -- "Replaying public screenshots"
/usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
  PYTHONDONTWRITEBYTECODE=1 python3 docs/example/replay.py
print -r -- "Passed all ${#suites} host suites and the screenshot replay."
