#!/bin/zsh
# Run only the deterministic host suites. Live acceptance uses separate protocols.
set -euo pipefail
cd "${0:A:h:h}"

case "$#:${1:-}" in
  0:|1:--prebuilt) [[ $(uname -sm) == 'Darwin arm64' ]] || {
    print -u2 'Host tests require an Apple silicon Mac.'
    exit 2
  } ;;
  1:--ci-fixtures) [[ $(uname -s) == Darwin ]] || { print -u2 'CI fixtures require macOS.'; exit 2; } ;;
  *) print -u2 'usage: run-host-tests.zsh [--prebuilt|--ci-fixtures]'; exit 64 ;;
esac
for tool in /usr/bin/jq git python3 ffmpeg ffprobe; do
  command -v "$tool" >/dev/null || { print -u2 "Missing host test dependency: $tool"; exit 2; }
done
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else "Python 3.9 or newer is required")'
scratch=$(mktemp -d /tmp/host-tests.XXXXXXXX)
trap '/bin/rm -rf "$scratch"' EXIT
# Start both media tools before the recorder's deadline applies.
if ! ffmpeg -nostdin -v error -f lavfi -i color=size=16x16 -frames:v 1 -c:v libx264 "$scratch/probe.mp4" ||
   [[ $(ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "$scratch/probe.mp4") != h264 ]]; then
  print -u2 'Video tests require FFmpeg with libx264 and a working ffprobe.'
  exit 2
fi
# The disposable Mac has already verified both prebuilt binaries.
if [[ ${1:-} != --prebuilt ]]; then
  zsh tests/build-controller.zsh "$@"
fi

# The target check uses its own build directory. Limit it to one worker
# while the Intel fixtures run against the two finished release binaries.
check_pid=
if [[ ${1:-} == --ci-fixtures ]]; then
  cargo check --locked --all-targets --target aarch64-apple-darwin --jobs 1 &
  check_pid=$!
fi

# Keep user credentials, Git preferences and harness overrides out of tests.
# Only the version stub belongs on PATH. The suites select other mocks explicitly.
mkdir "$scratch/home" "$scratch/bin"
ln -s "$PWD/tests/mocks/codex" "$scratch/bin/codex"

print -r -- 'Running Rust controller tests'
/usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
  target/release/exuvia-tests

suites=(
  # Start the longest suites first to avoid one long tail on the hosted Mac.
  test_windows_exuvia.zsh
  test_workflow.zsh
  test_linux_exuvia.zsh
  test_secret.zsh
  # Avoid competing with the target check during recorder startup.
  test_video.zsh
  test_teardown_dispatch.zsh
  test_controller.zsh
  test_kvm_controller.zsh
  test_exuvia_launcher.py
  test_linux_x64.zsh
  test_windows_ui.py
  test_host_checks.py
  test_ci_guest.py
  test_kvm_runner.py
  test_collect.zsh
  test_video_worker.py
  test_exuvia.zsh
  test_platform_state.zsh
  test_concurrency.zsh
  test_windows_transport.zsh
  test_linux_ui.py
)

/usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
  PYTHONDONTWRITEBYTECODE=1 EXUVIA_TEST_MODE="${1:-}" python3 tests/run-suites.py "${suites[@]}"
print -r -- "Replaying public screenshots"
/usr/bin/env -i HOME="$scratch/home" PATH="$scratch/bin:$PATH" LANG=en_US.UTF-8 \
  PYTHONDONTWRITEBYTECODE=1 python3 docs/example/replay.py
if [[ -n $check_pid ]]; then
  wait "$check_pid"
fi
print -r -- "Passed all ${#suites} host suites and the screenshot replay."
