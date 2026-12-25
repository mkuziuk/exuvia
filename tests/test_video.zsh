#!/bin/zsh
# Real media pipeline, simulated guests. Never use a host screen or microphone.
set -euo pipefail
unset MACLAB_TARGETS_FILE MACLAB_FFMPEG_BIN MACLAB_FFPROBE_BIN MOCK_MACLAB_VALUE
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-capture.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/video-ssh"
export MACLAB_RUNNER_SSH_BIN=/usr/bin/false
export MACLAB_UI_TIMEOUT_SECONDS=5 MACLAB_SSH_TIMEOUT_SECONDS=5

# Close a background recorder even if a later assertion fails.
cleanup_video_test() {
  if [[ -n ${id:-} && -f "$MOCK_VIDEO_RECORD" ]] &&
      jq -e '.status == "running" or .status == "starting"' "$MOCK_VIDEO_RECORD" >/dev/null; then
    exuvia cleanup --run-id "$id" >/dev/null 2>&1 || true
  fi
  /bin/rm -rf "$temp"
}
trap cleanup_video_test EXIT
trap 'exit 130' INT TERM
trap 'if [[ -o errexit ]]; then print -ru2 -- "failed at $0:$LINENO for ${id:-init}"; fi' ZERR

new_case() {
  id=$2
  export MOCK_VIDEO_PLATFORM=$1 MOCK_VIDEO_DIR="$temp/$id" MOCK_VIDEO_RECORD="$(state_path "$id")"
  mkdir "$MOCK_VIDEO_DIR"
  exuvia new-run --repo "$repo" --platform "$1" --run-id "$id" "${@:3}" >/dev/null
  result=$(result_for "$id")
  clip="$result/evidence/recording.mp4"
  if (( $# > 2 )); then
    jq -e '.video.status == "requested"' "$MOCK_VIDEO_RECORD" >/dev/null
  fi
}

wait_for_capture() {
  local attempt
  for attempt in {1..200}; do
    [[ ! -f "$MOCK_VIDEO_DIR/$1" ]] || return 0
    /bin/sleep 0.05
  done
  print -ru2 -- "Timed out waiting for $id capture event $1"
  return 1
}

start_capture() {
  exuvia up --run-id "$id" >/dev/null
  jq -e '.status == "running" and .ready_at and .video.status == "recording"' "$MOCK_VIDEO_RECORD" >/dev/null
  wait_for_capture ready
}

assert_deleted() {
  jq -e '.status == "deleted"' "$MOCK_VIDEO_RECORD" >/dev/null
  [[ ! -e "$state/active/$MOCK_VIDEO_PLATFORM" ]]
  if [[ "$MOCK_VIDEO_PLATFORM" == windows ]]; then
    [[ ! -e "$MOCK_WINDOWS_VM_ROOT/$id" ]]
  elif grep -Fxq -- "$(jq -er .vm_name "$MOCK_VIDEO_RECORD")" "$mock_root/vms"; then
    print -ru2 -- "Clone for $id survived cleanup"
    exit 1
  fi
  if [[ -s "$MOCK_VIDEO_DIR/connection" ]]; then
    # One persistent key-only stream for the whole recording.
    (( $(wc -l < "$MOCK_VIDEO_DIR/connection") == 1 ))
    if kill -0 "$(<"$MOCK_VIDEO_DIR/connection")" 2>/dev/null; then
      print -ru2 -- "Guest capture for $id was left running"
      exit 1
    fi
  fi
}

assert_no_media() {
  local media
  for media in "$clip" "$result/.video/partial.mp4" "$result/.video/frame.png"; do
    [[ ! -e "$media" && ! -L "$media" ]]
  done
}

assert_report_blocked() {
  expect_exit 2 exuvia report --run-id "$id" --status "$1" --summary Repeat
  jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$MOCK_VIDEO_RECORD" >/dev/null
  assert_file_contains "$result/report.md" '# Exuvia report: BLOCKED'
  if grep -Fq '](evidence/recording.mp4)' "$result/report.md"; then
    print -ru2 -- "Report for $id linked unverified video"
    exit 1
  fi
}

# Keep ordinary runs independent of multimedia tools.
export MACLAB_FFMPEG_BIN=/nonexistent
new_case linux disabled
exuvia up --run-id "$id" >/dev/null
exuvia down --run-id "$id" >/dev/null
assert_deleted
jq -e 'has("video") | not' "$MOCK_VIDEO_RECORD" >/dev/null
[[ ! -e "$clip" && ! -e "$MOCK_VIDEO_DIR/connection" ]]

new_case linux no-encoder --record-video
: > "$mock_root/tart-commands"
expect_exit 2 exuvia up --run-id "$id"
[[ ! -e "$state/active/linux" && ! -e "$MOCK_VIDEO_DIR/connection" ]]
if grep -q '^clone ' "$mock_root/tart-commands"; then
  print -ru2 -- 'Missing encoder must block before cloning'
  exit 1
fi
unset MACLAB_FFMPEG_BIN
if ! command -v ffmpeg >/dev/null || ! command -v ffprobe >/dev/null; then
  print -r -- 'SKIP: video encoding and capture cases require ffmpeg and ffprobe. Opt-in and preflight checks passed.'
  exit 0
fi

# Two distinct synthetic frames exercise all guest streams.
for color in red blue; do
  ffmpeg -nostdin -v error -f lavfi -i "color=${color}:size=640x360,drawbox=x=20:y=20:w=80:h=80:color=white:t=fill" \
    -frames:v 1 -update 1 "$mock_root/$color.jpg" -frames:v 1 -update 1 "$mock_root/$color.png"
done

# Both active and already saved captures can cross the one-time migration.
# Cleanup may finish the local recorder but can never reopen the guest.
for phase in running kept; do
  new_case linux "migrate-$phase" --record-video
  start_capture
  if [[ $phase == kept ]]; then
    exuvia down --run-id "$id" --keep-on-failure >/dev/null
    jq -ce '.video | select(.status == "saved")' "$MOCK_VIDEO_RECORD" > "$temp/kept-receipt"
  fi
  jq 'del(.state_schema, .recovery_only)' "$MOCK_VIDEO_RECORD" > "$temp/older.json"
  mv "$temp/older.json" "$MOCK_VIDEO_RECORD"
  : > "$mock_root/ssh-commands"
  exuvia cleanup --run-id "$id" >/dev/null
  assert_deleted
  [[ -s "$clip" && ! -e "$result/.video/discard" && ! -s "$mock_root/ssh-commands" ]]
  jq -e --arg digest "$(shasum -a 256 "$clip" | awk '{print $1}')" '
    .recovery_only and .video.status == "saved" and .video.sha256 == $digest' "$MOCK_VIDEO_RECORD" >/dev/null
  if [[ $phase == kept ]]; then
    jq -c .video "$MOCK_VIDEO_RECORD" | cmp "$temp/kept-receipt" -
  fi
done

# An interrupted state migration must not turn a live recording into an
# opt-out. Cleanup stops the stream and reports the missing proof even if
# the video field disappears again before a report is regenerated.
new_case linux lost-video --record-video
start_capture
jq 'del(.video)' "$MOCK_VIDEO_RECORD" > "$temp/lost.json"
mv "$temp/lost.json" "$MOCK_VIDEO_RECORD"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Mock
assert_deleted
assert_no_media
[[ -f "$result/.video/stopped" ]]
jq -e '.outcome == "BLOCKED" and .video.status == "failed"' "$MOCK_VIDEO_RECORD" >/dev/null
jq 'del(.video)' "$MOCK_VIDEO_RECORD" > "$temp/lost.json"
mv "$temp/lost.json" "$MOCK_VIDEO_RECORD"
assert_report_blocked PASS_WITH_RETRY

# A damaged capture receipt still has a live worker and a guest to remove.
new_case linux broken-receipt --record-video
start_capture
jq '.video.console = {"id":"bad","pid":1.25}' "$MOCK_VIDEO_RECORD" > "$temp/broken.json"
mv "$temp/broken.json" "$MOCK_VIDEO_RECORD"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Mock
assert_deleted
assert_no_media
[[ -f "$result/.video/stopped" ]]
jq -e '.outcome == "BLOCKED" and .video.status == "failed"' "$MOCK_VIDEO_RECORD" >/dev/null

# A stale completion entry must never block cleanup waiting for a writer.
new_case linux broken-complete --record-video
start_capture
touch "$result/.video/stop"
for i in {1..300}; do [[ ! -s "$result/.video/complete" ]] || break; sleep .02; done
[[ -s "$result/.video/complete" ]]
mv "$result/.video/complete" "$temp/actual-receipt"
mkfifo "$result/.video/complete"
python3 - "$MACLAB_HOME/bin/exuvia" "$id" <<'PY'
import subprocess, sys
subprocess.run([sys.argv[1], 'down', '--run-id', sys.argv[2]], check=True, timeout=10)
PY
assert_deleted
assert_report_blocked PASS

for platform in macos linux linux-x64 windows; do
  if [[ "$platform" == linux-x64 ]]; then
    print -r -- "$MACLAB_LINUX_X64_TEMPLATE_NAME" >> "$mock_root/vms"
    jq --arg template "$MACLAB_LINUX_X64_TEMPLATE_NAME" '
      .template = $template | .translation = "rosetta" | .x64_proof = "passed" | .fixture_sha256 = ("a" * 64)
    ' "$state/template-manifest-linux.json" > "$state/template-manifest-linux-x64.json"
    new_case linux "capture-$platform" --linux-x64 --record-video
    # Delay the first blue frame across several sample intervals. A slow
    # response must not shift a freshly observed screen back in time.
    touch "$MOCK_VIDEO_DIR/delay"
  else
    new_case "$platform" "capture-$platform" --record-video
  fi
  start_capture
  [[ -s "$MOCK_VIDEO_DIR/connection" ]]
  if [[ "$platform" == linux ]]; then
    exuvia down --run-id "$id" >/dev/null
    exuvia report --run-id "$id" --status PASS --summary Mock >/dev/null
  else
    exuvia finish --run-id "$id" --status PASS --summary Mock >/dev/null
  fi
  assert_deleted
  [[ -f "$clip" && -s "$clip" && ! -L "$clip" ]]
  jq -e --argjson bytes "$(wc -c < "$clip")" --arg digest "$(shasum -a 256 "$clip" | awk '{print $1}')" '
    .outcome == "PASS" and .video.status == "saved" and .video.bytes == $bytes
    and .video.sha256 == $digest and .video.path == "evidence/recording.mp4"' "$MOCK_VIDEO_RECORD" >/dev/null
  assert_file_contains "$result/report.md" '](evidence/recording.mp4)'
  ffprobe -v error -show_entries stream=codec_type,codec_name -of json "$clip" |
    jq -e '.streams == [{"codec_type":"video","codec_name":"h264"}]' >/dev/null
  # Decode every frame and look for both dominant colors. A frozen first
  # frame with a valid container and correct reported size must still fail.
  ffmpeg -nostdin -v error -xerror -i "$clip" -vf scale=1:1,format=rgb24 -f rawvideo - |
    python3 -c 'import sys
pixels = sys.stdin.buffer.read()
assert len(pixels) % 3 == 0
deltas = [r-b for r,b in zip(pixels[::3], pixels[2::3])]
assert min(deltas) < -100 and max(deltas) > 100, deltas[:10]
if sys.argv[1] == "linux-x64":
    assert len(deltas) >= 5 and min(deltas[:4]) > 100, deltas[:10]' "$platform"

  # Rerendering must recheck the recording. The macOS fixture stays a valid
  # H.264 movie, but its frame rate and duration differ from Linux's.
  case "$platform" in
    macos)
      mv "$clip" "$temp/other.mp4"
      assert_report_blocked PASS ;;
    linux)
      cp "$temp/other.mp4" "$clip"
      assert_report_blocked PASS_WITH_RETRY ;;
    linux-x64)
      mv "$clip" "$MOCK_VIDEO_DIR/original.mp4"
      ln -s "$MOCK_VIDEO_DIR/original.mp4" "$clip"
      assert_report_blocked PASS ;;
    windows)
      exuvia report --run-id "$id" --status PASS --summary Repeat >/dev/null
      assert_file_contains "$result/report.md" '](evidence/recording.mp4)'
      # Flip one minor-version bit in the MP4 ftyp box. All video samples,
      # stream metadata and the byte count remain intact.
      python3 - "$clip" <<'PY'
import sys
with open(sys.argv[1], 'r+b') as movie:
    assert movie.read(8)[4:] == b'ftyp'
    movie.seek(15)
    version = movie.read(1)[0]
    movie.seek(15)
    movie.write(bytes([version ^ 1]))
PY
      ffprobe -v error -show_entries stream=codec_name -of json "$clip" |
        jq -e '.streams[0].codec_name == "h264"' >/dev/null
      jq -e --argjson bytes "$(wc -c < "$clip")" '.video.bytes == $bytes' "$MOCK_VIDEO_RECORD" >/dev/null
      assert_report_blocked PASS ;;
  esac
done

# Never deliver even the mock value while the recorder can still read frames.
cat > "$temp/check-before-lookup" <<'ZSH'
#!/bin/zsh
set -euo pipefail
jq -e '.secret_bearing == true and .video.status == "omitted"' "$MOCK_VIDEO_RECORD" >/dev/null
work=$(jq -er .result_dir "$MOCK_VIDEO_RECORD")
[[ -f "$work/.video/stopped" && -f "$work/.video/discard" ]]
[[ ! -e "$work/evidence/recording.mp4" && ! -e "$work/.video/partial.mp4" ]]
if kill -0 "$(<"$MOCK_VIDEO_DIR/connection")" 2>/dev/null; then exit 1; fi
exec "$MACLAB_HOME/tests/mocks/security" "$@"
ZSH
chmod 700 "$temp/check-before-lookup"
export MACLAB_SECURITY_BIN="$temp/check-before-lookup"
for platform in macos windows; do
  new_case "$platform" "credential-$platform" --record-video
  start_capture
  if [[ "$platform" == windows ]]; then
    app=MaclabFixture element=PasswordInput
    console_id=$(jq -er '.video.console | select(.pid == 4242) | .id | select(test("^[a-f0-9]{32}$"))' "$MOCK_VIDEO_RECORD")
    [[ -e "$MOCK_VIDEO_DIR/session-$console_id" ]]
    : > "$mock_root/windows-argv-lines"
    exuvia ui --run-id "$id" -- see --app "$app" --window-title 'Maclab Fixture' --path 'C:\Temp\fixture.png' --json \
      > "$result/evidence/login-form.json"
    assert_file_contains "$mock_root/windows-argv-lines" "$console_id"
    assert_file_contains "$mock_root/windows-argv-lines" '-ConsolePid'
    : > "$mock_root/windows-argv-lines"
  else
    app='Maclab Fixture' element=elem-secure
    exuvia ui --run-id "$id" -- see --app 'Maclab Fixture' --json --path /tmp/login-form.png > "$result/evidence/login-form.json"
  fi
  exuvia secret type --run-id "$id" --name fixture.password --app "$app" \
    --snapshot evidence/login-form.json --element-id "$element" >/dev/null
  if [[ "$platform" == windows ]]; then
    expect_exit 1 /usr/bin/grep -Eq -- '^-Console(Id|Pid)$' "$mock_root/windows-argv-lines"
    [[ ! -e "$result/.video/console" ]]
    jq -e '.video == {"status":"omitted"}' "$MOCK_VIDEO_RECORD" >/dev/null
  fi
  assert_no_media
  exuvia finish --run-id "$id" --status PASS --summary Mock >/dev/null
  assert_deleted
  assert_no_media
done

new_case linux credential --record-video
start_capture
exuvia ui --run-id "$id" -- see --app 'Maclab Fixture' --json --path /tmp/login-form.png > "$result/evidence/login-form.json"
type_args=(secret type --run-id "$id" --name fixture.password --app 'Maclab Fixture'
  --snapshot evidence/login-form.json --element-id atspi:0/1/4)
# A failed lookup cannot undo omission or restart recording. Allow a retry
# only after proving the stopped stream again, without recording a false use.
/bin/rm -f "$mock_root/security-args" "$mock_root/secret-stdin"
MOCK_SECURITY_FAIL=1 expect_exit 2 exuvia "${type_args[@]}"
[[ -s "$mock_root/security-args" && ! -e "$mock_root/secret-stdin" ]]
jq -e '.secret_bearing and .video == {"status":"omitted"} and .secret_uses == []' "$MOCK_VIDEO_RECORD" >/dev/null
assert_no_media
exuvia "${type_args[@]}" >/dev/null
[[ -s "$mock_root/secret-stdin" && ! -e "$MOCK_VIDEO_DIR/unsafe" ]]
assert_no_media
jq -e '.secret_bearing == true and .video.status == "omitted"' "$MOCK_VIDEO_RECORD" >/dev/null
exuvia finish --run-id "$id" --status PASS --summary Mock >/dev/null
assert_deleted
jq -e '.outcome == "PASS" and .video.status == "omitted"' "$MOCK_VIDEO_RECORD" >/dev/null
assert_no_media
if grep -Fq '](evidence/recording.mp4)' "$result/report.md"; then exit 1; fi
# A single retained frame or unfinalized movie invalidates an omission, even
# if there is no evidence link in the published report.
for residue in "$clip" "$result/.video/partial.mp4" "$result/.video/frame.png"; do
  if [[ "$residue" == *.png ]]; then
    cp "$mock_root/red.png" "$residue"
  else
    cp "$temp/other.mp4" "$residue"
  fi
  assert_report_blocked PASS
  /bin/rm -f "$residue"
done
assert_no_media

# An SSH exit status of zero without a stop acknowledgement must not
# authorize even a mock credential lookup.
new_case linux lost-ack --record-video
start_capture
touch "$MOCK_VIDEO_DIR/no-ack"
/bin/rm -f "$mock_root/security-args" "$mock_root/secret-stdin"
exuvia ui --run-id "$id" -- see --app 'Maclab Fixture' --json --path /tmp/login-form.png > "$result/evidence/login-form.json"
expect_exit 2 exuvia secret type --run-id "$id" --name fixture.password --app 'Maclab Fixture' \
  --snapshot evidence/login-form.json --element-id atspi:0/1/4
[[ ! -e "$mock_root/security-args" && ! -e "$mock_root/secret-stdin" ]]
jq -e '.reason == "ssh-stop-unconfirmed"' "$result/.video/failure.json" >/dev/null
exuvia down --run-id "$id" >/dev/null 2>&1
assert_deleted
assert_no_media
assert_report_blocked PASS

# The first frame is part of startup. A later transport failure must also
# prevent a false passing report while still tearing the clone down.
new_case linux first-frame-failed --record-video
touch "$MOCK_VIDEO_DIR/drop"
expect_exit 2 exuvia up --run-id "$id"
assert_deleted
jq -e '.video.status == "failed"' "$MOCK_VIDEO_RECORD" >/dev/null
jq -e '.platform == "linux" and .first_frame == false and .frames_received == 0 and .reason == "ssh-disconnected-exit-255"' \
  "$result/.video/failure.json" >/dev/null
assert_no_media

new_case linux stream-failed --record-video
start_capture
touch "$MOCK_VIDEO_DIR/drop"
wait_for_capture dropped
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Mock
assert_deleted
jq -e '.video.status == "failed" and .outcome == "BLOCKED"' "$MOCK_VIDEO_RECORD" >/dev/null
jq -e '.platform == "linux" and .first_frame == true and .frames_received >= 3 and .reason == "ssh-disconnected-exit-255"' \
  "$result/.video/failure.json" >/dev/null
assert_file_contains "$result/report.md" '# Exuvia report: BLOCKED'
assert_no_media
print -r -- 'PASS: guest-only silent video, moving frames, omission, failure and teardown'
