#!/bin/zsh
set -euo pipefail
unset EXUVIA_TARGETS_FILE
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-workflow.XXXXXX)
# The executor pins physical state paths. Keep the CI fixture's mock root
# beside that exact path even on macOS, where /tmp points to /private/tmp.
temp=${temp:A}
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
# The initial Codex and Tart version probes use the VM startup timeout.
export EXUVIA_VM_TIMEOUT_SECONDS=5 EXUVIA_UI_TIMEOUT_SECONDS=5 EXUVIA_SSH_TIMEOUT_SECONDS=5
touch "$temp/fixture.zip"
for arch in all amd64; do
  print -r -- "Architecture: $arch" > "$temp/control"
  /usr/bin/tar -czf "$temp/control.tar.gz" -C "$temp" control
  /usr/bin/tar -cf "$temp/$arch.deb" -C "$temp" control.tar.gz
done

exuvia doctor --all > "$temp/doctor"
for platform in macos linux windows; do
  assert_file_contains "$temp/doctor" "$platform"
done

if [[ ${EXUVIA_TEST_MODE:-} == --ci-fixtures ]]; then
  # The Intel fixture build must reject a missing sandbox or a real host tool.
  for platform in macos windows; do
    fixture=$(new_run_for "$platform" "guard-$platform")
    check=("$EXUVIA_HOME/bin/exuvia" doctor --run-id "$fixture" --host-only)
    "${check[@]}" >/dev/null
    expect_exit 2 env -u MOCK_EXUVIA_ROOT "${check[@]}"
    expect_exit 2 env EXUVIA_SECURITY_BIN=/usr/bin/true "${check[@]}"
  done
fi

id=$(new_run_for linux local-linux)
[[ $(jq -r '.hypervisor' "$(state_path "$id")") == tart ]]
expect_exit 2 exuvia ui --run-id "$id" -- windows --json
expect_exit 2 exuvia observe --run-id "$id" --name early --app Demo
expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/amd64.deb"
ln -s "$temp/all.deb" "$temp/alias.deb"
expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/alias.deb"
jq -e '.status == "created" and (has("session") | not) and .application == {status:"idle"}' "$(state_path "$id")" >/dev/null
exuvia start --run-id "$id" --artifact "$temp/all.deb" >/dev/null
result=$(result_for "$id")
jq -e '.desktop_uid == 1000 and .status == "running" and .session.vm_start_at and .session.guest.ready_at
  and (.application | .status == "launched" and .setup.status == "confirmed"
    and .setup.requested_at and .setup.completed_at and .launch.launched_at
    and .launch.app == "Exuvia Fixture" and .launch.token == .installation.token)' "$(state_path "$id")" >/dev/null
# Refusing a duplicate start must leave the completed workflow intact.
cp "$(state_path "$id")" "$temp/after-start"
expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/all.deb"
cmp "$temp/after-start" "$(state_path "$id")"
# A separate run refused before acquiring this slot can still use the
# individual commands after the current owner releases the platform.
waiting=$(new_run_for linux busy-start)
expect_exit 2 exuvia start --run-id "$waiting" --artifact "$temp/all.deb"
jq -e '.status == "created" and (has("session") | not) and .application == {status:"idle"}' "$(state_path "$waiting")" >/dev/null
summary=$(exuvia observe --run-id "$id" --name ready --window-title 'Exuvia Fixture')
jq -e '.window_id == "atspi:0/1" and .controls[0].id == "atspi:0/1/4" and .remaining == 0' <<< "$summary" >/dev/null
jq -e --arg dir "$result/evidence" '.screenshot == ($dir + "/ready.png") and
  .desktop_screenshot == ($dir + "/ready.desktop.png")' <<< "$summary" >/dev/null
[[ -s "$result/evidence/ready.png" && -s "$result/evidence/ready.desktop.png" && -s "$result/evidence/ready.json" ]]
assert_file_contains "$mock_root/ssh-commands" "/usr/bin/scrot --overwrite /tmp/exuvia-$id-ready.desktop.png"
assert_file_contains "$mock_root/scp-commands" ":/tmp/exuvia-$id-ready.desktop.png"
print -r -- previous > "$result/evidence/used.desktop.png"
before=$(wc -l < "$mock_root/ssh-commands")
expect_exit 2 exuvia observe --run-id "$id" --name used
[[ $(wc -l < "$mock_root/ssh-commands") == "$before" && $(<"$result/evidence/used.desktop.png") == previous ]]
MOCK_LINUX_FAIL_CAPTURE=1 expect_exit 2 exuvia observe --run-id "$id" --name no-desktop
[[ ! -e "$result/evidence/no-desktop.png" && ! -e "$result/evidence/no-desktop.desktop.png" ]]
jq -e '.checkpoint_rejected and (.success | not)' "$result/evidence/no-desktop.json" >/dev/null
MOCK_WRONG_DESKTOP_SIZE=1 expect_exit 2 exuvia observe --run-id "$id" --name cropped
[[ ! -e "$result/evidence/cropped.png" && ! -e "$result/evidence/cropped.desktop.png" ]]
expect_exit 64 exuvia timeline add --run-id "$id" --name cropped --title Cropped --description Failed --status PASS

# Delay these changes until after the window arrives. A complete image in
# the original descriptor cannot vouch for a substitute or a retired policy.
cat > "$temp/changed-scp" <<'MOCK'
#!/bin/zsh
set -eu
"$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
[[ "${@[-2]}" == *.desktop.png ]] && exit 0
if [[ $change == policy ]]; then
  jq '.video = {status:"omitted"} | .credentials = {status:"omitted"}' "$record" > "$record.changed"
  mv "$record.changed" "$record"
else
  mv "${@[-1]}" "${@[-1]}.original"
  print -r -- replacement > "${@[-1]}"
fi
MOCK
chmod +x "$temp/changed-scp"
for change in policy window; do
  record=$(state_path "$id")
  cp "$record" "$temp/unchanged"
  expect_exit 2 env change="$change" record="$record" EXUVIA_SCP_BIN="$temp/changed-scp" \
    "$EXUVIA_HOME/bin/exuvia" observe --run-id "$id" --name "changed-$change"
  [[ ! -e "$result/evidence/changed-$change.png" && ! -e "$result/evidence/changed-$change.desktop.png" ]]
  jq -e '.checkpoint_rejected and (.success | not)' "$result/evidence/changed-$change.json" >/dev/null
  cp "$temp/unchanged" "$record"
done

expect_exit 2 exuvia observe --run-id "$id" --name other-app --app Unrelated
jq -e '.success == false and .checkpoint_rejected' "$result/evidence/other-app.json" >/dev/null
[[ ! -e "$result/evidence/other-app.png" ]]
[[ $(grep -c '/usr/bin/id -u admin' "$mock_root/ssh-commands") == 1 ]]

# A nested UIA group uses two JSON containers per level. Keep the whole
# vendor tree on disk and omit nested data and passwords from the summary.
cat > "$temp/controls-ssh" <<'MOCK'
#!/bin/zsh
set -euo pipefail
"$EXUVIA_HOME/tests/mocks/ssh-linux" "$@" | jq -c '.data.ui_elements = [
  {id:"menu-skip",label:"Menu"},
  {id:"field",raw:{value:"accepted",children:(reduce range(70) as $i ("deep-child"; [{children:.}]))}},
  {id:"secure",raw:{value:"omit-me",isPassword:true}},
  {id:"mac",role_description:"secure text field",value:"omit-me"},
  {id:"linux",role:"password text",role_description:"text",value:"omit-me"},
  (range(32) | {id:("item-" + tostring)})
]'
MOCK
chmod +x "$temp/controls-ssh"
summary=$(EXUVIA_SSH_BIN="$temp/controls-ssh" exuvia observe --run-id "$id" --name controls --window-id atspi:0/1)
jq -e '(.controls | length) == 32 and .remaining == 4 and .controls[0].value == "accepted"
  and (.controls[1:4] | all(has("value") | not))' <<< "$summary" >/dev/null
[[ "$summary" != *omit-me* && "$summary" != *deep-child* ]]
assert_file_contains "$result/evidence/controls.json" omit-me
assert_file_contains "$result/evidence/controls.json" deep-child
expect_exit 2 exuvia observe --run-id "$id" --name ready
expect_exit 64 exuvia observe --run-id "$id" --name ../escape
expect_exit 2 exuvia observe --run-id "$id" --name wrong --window-title 'Another app'
MOCK_FAIL_PULL=1 expect_exit 2 exuvia observe --run-id "$id" --name failed-pull
ln -s "$temp/not-ours" "$result/evidence/unsafe.json"
expect_exit 2 exuvia observe --run-id "$id" --name unsafe
[[ ! -e "$temp/not-ours" ]]

# A truncated transfer is never published as a usable checkpoint. Retain the
# matching accessibility evidence for diagnosing the failure.
cat > "$temp/partial-scp" <<'MOCK'
#!/bin/zsh
printf '\211PNG\r\n\032\n' > "${@[-1]}"
MOCK
chmod +x "$temp/partial-scp"
EXUVIA_SCP_BIN="$temp/partial-scp" expect_exit 2 exuvia observe --run-id "$id" --name partial
[[ ! -e "$result/evidence/partial.png" && -s "$result/evidence/partial.json" ]]
jq -e '.success == false and .checkpoint_rejected and .data.snapshot_id' "$result/evidence/partial.json" >/dev/null

# Rename the public evidence directory while SCP is writing. Verify both
# symlinks and ordinary directories fail without receiving the transfer.
cat > "$temp/redirect-scp" <<'MOCK'
#!/bin/zsh
set -eu
[[ "${@[-2]}" == *.desktop.png ]] || exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
mv "$root/evidence" "$root/old"
if [[ "$swap" == link ]]; then
  ln -s "$outside" "$root/evidence"
else
  mkdir "$root/evidence"
fi
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
chmod +x "$temp/redirect-scp"
mkdir "$temp/outside"
for swap in link directory; do
  expect_exit 2 env root="$result" swap="$swap" outside="$temp/outside" EXUVIA_SCP_BIN="$temp/redirect-scp" \
    "$EXUVIA_HOME/bin/exuvia" observe --run-id "$id" --name "swap-$swap"
  [[ -d "$result/old" && -z $(ls -A "$result/evidence/") && -z $(ls -A "$temp/outside") ]]
  [[ ! -e "$result/old/swap-$swap.png" && ! -e "$result/old/swap-$swap.desktop.png" ]]
  if [[ $swap == link ]]; then unlink "$result/evidence"; else rmdir "$result/evidence"; fi
  mv "$result/old" "$result/evidence"
done

# Exchanging the staging file is also rejected even when its replacement
# contains a well-formed image.
cat > "$temp/replace-png" <<'MOCK'
#!/bin/zsh
set -eu
mv "${@[-1]}" "$MOCK_EXUVIA_ROOT/original-png"
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
chmod +x "$temp/replace-png"
EXUVIA_SCP_BIN="$temp/replace-png" expect_exit 2 exuvia observe --run-id "$id" --name replaced-file
[[ ! -e "$result/evidence/replaced-file.png" ]]
exuvia timeline add --run-id "$id" --name ready --title 'Ready [1]' --description 'Proved *visible* <ready>' --status PASS >/dev/null
assert_file_contains "$result/timeline.md" '![Ready \[1\]](./evidence/ready.desktop.png)'
assert_file_contains "$result/timeline.md" '[App window](./evidence/ready.png)'
assert_file_contains "$result/timeline.md" '[Accessibility snapshot](./evidence/ready.json)'
jq -es 'last | .screenshot == "evidence/ready.desktop.png" and .window_screenshot == "evidence/ready.png"' "$result/timeline.jsonl" >/dev/null
mv "$result/evidence/controls.desktop.png" "$temp/controls.desktop.png"
expect_exit 64 exuvia timeline add --run-id "$id" --name controls --title Control --description Missing --status PASS
ln -s "$temp/controls.desktop.png" "$result/evidence/controls.desktop.png"
expect_exit 64 exuvia timeline add --run-id "$id" --name controls --title Control --description Unsafe --status PASS
unlink "$result/evidence/controls.desktop.png"
mv "$temp/controls.desktop.png" "$result/evidence/controls.desktop.png"
cp "$mock_root/ssh-commands" "$temp/before-timeline"
exuvia timeline add --run-id "$id" --name controls --title Control --description Inspected --status PASS >/dev/null
cmp "$mock_root/ssh-commands" "$temp/before-timeline"
assert_file_contains "$result/timeline.md" 'Proved \*visible\* \<ready\>'
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null
assert_file_contains "$result/timeline.md" '![Ready \[1\]](./evidence/ready.desktop.png)'
assert_file_contains "$mock_root/tart-commands" "stop exuvia-run-linux-$id --timeout 5"
jq -e '.status == "deleted" and .outcome == "PASS" and .collected_at' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia observe --run-id "$id" --name late

# Feed a real controller record through both executor commands. Only Codex
# and the guest tools are stubs. No test code constructs the run receipts.
cat > "$temp/fixture-codex" <<'MOCK'
#!/bin/zsh
set -euo pipefail
[[ -d "$MOCK_EXUVIA_ROOT" && "$EXUVIA_TART_BIN" == "$EXUVIA_HOME/tests/mocks/tart-platform" ]]
while [[ $1 != -o ]]; do shift; done
output=$2
launch="${output:h}/launch.json"
id=$(jq -er .run_id "$launch")
cli="$EXUVIA_HOME/bin/exuvia"
"$cli" new-run --repo "$PWD" --platform linux --run-id "$id" >/dev/null
trap '"$cli" cleanup --run-id "$id" >/dev/null' EXIT
"$cli" start --run-id "$id" --artifact "$(jq -er .artifact "$launch")" >/dev/null
"$cli" observe --run-id "$id" --name ready >/dev/null
"$cli" timeline add --run-id "$id" --name ready --title Ready --description Fixture --status PASS >/dev/null
"$cli" finish --run-id "$id" --status PASS --summary Done >/dev/null
trap - EXIT
"$cli" status --run-id "$id" | jq '{
  run_id, platform, status: .outcome, summary: "Done",
  report_path: (.result_dir + "/report.md"), timeline_path: (.result_dir + "/timeline.md"),
  artifact: (.application.installation | {path: .artifact, sha256, architecture})
}' > "$output"
MOCK
chmod +x "$temp/fixture-codex"
exuvia executor launch --foreground --codex-bin "$temp/fixture-codex" --repo "$repo" \
  --platform linux --artifact "$temp/all.deb" > "$temp/launch"
executor_dir=$(jq -er .output_dir "$temp/launch")
exuvia executor status "$executor_dir" | jq -e '
  .state == "completed" and .result.status == "PASS" and .result.run_id == .run_id and
  .run.status == "deleted" and .run.architecture == "aarch64" and .run.artifact_architecture == "all"
' >/dev/null
[[ ! -e "$state/active/linux" ]]

exuvia up --run-id "$waiting" >/dev/null
record=$(state_path "$waiting")
cp "$record" "$temp/actual-stamps"
for patch in '.application = ["installing", .started_at, true]' '.result_directory |= [.dev, .ino]' \
             'del(.application)' '.application = {status:"installed", installation:{}, setup:{status:"manual"}}' \
             'del(.session.guest)' 'del(.session.vm_start_at)' '.session.guest.ready_at = "yesterday"'; do
  jq "$patch" "$temp/actual-stamps" > "$record"
  expect_exit 2 exuvia install --run-id "$waiting" --artifact "$temp/all.deb"
  expect_exit 2 exuvia exec --run-id "$waiting" -- hostname
done
cp "$temp/actual-stamps" "$record"
# An unresolved installer that appears during transfer must not be overwritten
# when the staged artifact is about to be passed to the guest installer.
cat > "$temp/changed-install" <<'MOCK'
#!/bin/zsh
set -eu
"$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
jq '.application = {status:"installing", started_at:.started_at,
  installer_exited:false, setup:{status:"manual"}}' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
MOCK
chmod +x "$temp/changed-install"
: > "$mock_root/ssh-commands"
record="$record" EXUVIA_SCP_BIN="$temp/changed-install" expect_exit 2 exuvia install --run-id "$waiting" --artifact "$temp/all.deb"
jq -e '.application == {status:"installing", started_at:.started_at,
  installer_exited:false, setup:{status:"manual"}}' "$record" >/dev/null
expect_exit 1 /usr/bin/grep -q 'install-artifact.sh' "$mock_root/ssh-commands"
mv "$temp/actual-stamps" "$record"
token=$(exuvia install --run-id "$waiting" --artifact "$temp/all.deb" | sed -n 's/^INSTALLED_APP=//p')
exuvia ui --run-id "$waiting" -- app launch "$token" --json >/dev/null
# Dropping the installer proof cannot turn this launch into a standalone app.
cp "$record" "$temp/installed-launch"
jq 'del(.application.installation)' "$temp/installed-launch" > "$record"
expect_exit 2 exuvia exec --run-id "$waiting" -- hostname
mv "$temp/installed-launch" "$record"
exuvia finish --run-id "$waiting" --status PASS --summary Done >/dev/null
jq -e '.status == "deleted" and .outcome == "PASS"' "$(state_path "$waiting")" >/dev/null

# A zero exit from SSH with a negative JSON reply cannot mark the app
# launched. Leave an ordinary launch failure available for inspection.
id=$(new_run_for linux missing-details)
cat > "$temp/start-ssh" <<'MOCK'
#!/bin/zsh
set -euo pipefail
if [[ ${MOCK_INTERRUPT_AT:-} == install && "$*" == *'install-artifact.sh '* ||
      ${MOCK_INTERRUPT_AT:-} == launch && "$*" == *' app launch '* ]]; then
  # This is the controller's direct SSH subprocess.
  kill -s "$MOCK_INTERRUPT_SIGNAL" "$PPID"
  exit 1
elif [[ "$*" == *'peekaboo app launch '* && "$*" != *'--json'* ]]; then
  print -r -- 'Opened Exuvia Fixture'
elif [[ "$*" == *' app launch '* && ${MOCK_NO_APP_ID:-0} == 1 ]]; then
  print -r -- '{"success":true,"data":{}}'
elif [[ "$*" == *' app launch '* ]]; then
  print -r -- '{"success":false,"error":{"message":"launch refused"}}'
else
  exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
fi
MOCK
chmod +x "$temp/start-ssh"
EXUVIA_SSH_BIN="$temp/start-ssh" expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/all.deb"
jq -e '.status == "running" and (.application | .status == "launching"
  and .token == .installation.token and .installation.installed_at and (has("launch") | not))' "$(state_path "$id")" >/dev/null
assert_file_contains "$(result_for "$id")/evidence/launch.json" 'launch refused'
# Cleanup must still happen if the caller supplied a bad report path.
expect_exit 64 exuvia finish --run-id "$id" --status BLOCKED --summary Missing --details-file "$temp/missing"
[[ $(jq -r '.status' "$(state_path "$id")") == deleted && ! -e "$state/active/linux" ]]

# The driver must identify the launched app even when SSH and the JSON
# success flag agree. Preserve the reply without publishing a launch proof.
id=$(new_run_for linux missing-launch-identity)
MOCK_NO_APP_ID=1 EXUVIA_SSH_BIN="$temp/start-ssh" expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/all.deb"
token=$(jq -er .application.installation.token "$(state_path "$id")")
MOCK_NO_APP_ID=1 EXUVIA_SSH_BIN="$temp/start-ssh" expect_exit 2 exuvia ui --run-id "$id" -- app launch "$token" --json
MOCK_NO_APP_ID=1 EXUVIA_SSH_BIN="$temp/start-ssh" expect_exit 2 exuvia ui --run-id "$id" -- app launch "$token"
jq -e '.status == "running" and (.application | .status == "launching" and .token == .installation.token
  and .setup.status == "requested" and .setup.requested_at and .setup.completed_at == null and (has("launch") | not))' \
  "$(state_path "$id")" >/dev/null
jq -e '.success and .data == {}' "$(result_for "$id")/evidence/launch.json" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Unconfirmed
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia report --run-id "$id" --status PASS_WITH_RETRY --summary Unconfirmed

# A valid native CPU token is not proof of this package. The staged DEB
# declares "all". A contradictory installer reply cannot authorize launch.
id=$(new_run_for linux inconsistent-deb)
MOCK_LINUX_INSTALL_ARCH=arm64 expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/all.deb"
jq -e '.application | .status == "installing" and .installer_exited
  and .setup.status == "requested" and (has("previous") or has("installation") or has("launch") | not)' \
  "$(state_path "$id")" >/dev/null
[[ ! -e "$(result_for "$id")/install/artifact.sha256" ]]
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Unconfirmed
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null

# A signal while installing or launching must tear down the acquired guest.
# Preserve the signal status even when deletion fails and requires recovery.
for stage signal code in install TERM 143 launch INT 130 launch HUP 129; do
  id=$(new_run_for linux "interrupted-$signal")
  fail_delete=0
  [[ $signal != HUP ]] || fail_delete=1
  MOCK_INTERRUPT_AT="$stage" MOCK_INTERRUPT_SIGNAL="$signal" MOCK_TART_DELETE_FAIL="$fail_delete" \
    EXUVIA_SSH_BIN="$temp/start-ssh" expect_exit "$code" exuvia start --run-id "$id" --artifact "$temp/all.deb"
  if (( fail_delete )); then
    [[ $(jq -r '.status' "$(state_path "$id")") == cleanup_failed && $(<"$state/active/linux/owner") == "run:$id" ]]
    exuvia cleanup --run-id "$id" >/dev/null
  fi
  jq -e --arg stage "$stage" '.status == "deleted" and .blocked_reason and .session.finished_at
    and (.application | .status == ($stage + "ing") and .setup.status == "requested"
      and .setup.requested_at and .setup.completed_at == null and (has("launch") | not))' "$(state_path "$id")" >/dev/null
  [[ ! -e "$state/active/linux" ]]
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Interrupted
  jq -e '.outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null
done

# SIGKILL gives the controller no chance to write a failure marker. A
# successful VM recovery still cannot turn incomplete app setup into a pass.
id=$(new_run_for linux hard-crash)
MOCK_INTERRUPT_AT=install MOCK_INTERRUPT_SIGNAL=KILL EXUVIA_SSH_BIN="$temp/start-ssh" \
  expect_exit 137 exuvia start --run-id "$id" --artifact "$temp/all.deb"
jq -e '.status == "running" and .session.guest.ready_at and (.blocked_reason | not)
  and (.application | .status == "installing" and .installer_exited == false
    and .setup.status == "requested" and .setup.requested_at and .setup.completed_at == null)' "$(state_path "$id")" >/dev/null
: > "$mock_root/scp-commands"
expect_exit 2 exuvia install --run-id "$id" --artifact "$temp/all.deb"
[[ ! -s "$mock_root/scp-commands" ]]
exuvia cleanup --run-id "$id" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS_WITH_RETRY --summary Recovered
expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Recovered
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null
assert_file_contains "$(result_for "$id")/report.md" 'The last guest installation was never confirmed.'

# Read the startup confirmation, then disconnect before the launch reply.
# Hold the mock installer until the reader has actually closed the pipe.
id=$(new_run_for linux launch-disconnected)
cat > "$temp/paused-install" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'install-artifact.sh '* ]]; then
  for attempt in {1..250}; do
    [[ -e "$MOCK_EXUVIA_ROOT/disconnected" ]] && break
    /bin/sleep 0.02
  done
  [[ -e "$MOCK_EXUVIA_ROOT/disconnected" ]] || exit 1
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/paused-install"
EXUVIA_SSH_BIN="$temp/paused-install" python3 - "$EXUVIA_HOME/bin/exuvia" "$id" "$temp/all.deb" <<'PY'
import os, subprocess, sys
from pathlib import Path

with subprocess.Popen([sys.argv[1], "start", "--run-id", sys.argv[2], "--artifact", sys.argv[3]],
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
    for key in [b"RUN_ID", b"VM_NAME", b"IP", b"RESULT_DIR"]:
        assert proc.stdout.readline().startswith(key + b"=")
    proc.stdout.close()
    Path(os.environ["MOCK_EXUVIA_ROOT"], "disconnected").touch()
    assert proc.wait(timeout=15) == 2 and b"panicked" not in proc.stderr.read()
PY
jq -e '.status == "deleted" and .blocked_reason and (.application | .status == "launched"
  and .launch.app and .setup.status == "requested" and .setup.requested_at and .setup.completed_at == null)' "$(state_path "$id")" >/dev/null
[[ ! -e "$state/active/linux" ]]
expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Interrupted

# A failed deletion must never leave a successful report or release ownership.
id=$(new_run_for linux retry-delete)
exuvia start --run-id "$id" --artifact "$temp/all.deb" >/dev/null
MOCK_TART_DELETE_FAIL=1 expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
jq -e '.outcome == "BLOCKED" and .status == "cleanup_failed"' "$(state_path "$id")" >/dev/null
[[ $(<"$state/active/linux/owner") == "run:$id" ]]
exuvia cleanup --run-id "$id" >/dev/null
[[ ! -e "$state/active/linux" ]]

id=$(new_run_for linux retain-grace)
exuvia up --run-id "$id" >/dev/null
exuvia ui --run-id "$id" -- app launch exec:/usr/local/libexec/exuvia/l3afpad --json >/dev/null
exuvia down --run-id "$id" --keep-on-failure >/dev/null
assert_file_contains "$mock_root/tart-commands" "stop exuvia-run-linux-$id --timeout 30"
jq -e '.status == "kept" and .session.finished_at and .session.guest.ready_at and
  (.application | .status == "standalone" and .setup == {status:"manual"}
    and .launch.app == "l3afpad" and (has("installation") | not))' "$(state_path "$id")" >/dev/null
exuvia cleanup --run-id "$id" >/dev/null

# Replacing a build output between hashing and upload must not change the
# installed bytes. Replacing the install itself invalidates old launch proof.
id=$(new_run_for linux replaced-artifact)
cp "$temp/all.deb" "$temp/build.deb"
cat > "$temp/replace-build" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'/bin/mkdir -p /tmp/exuvia-artifacts'* ]]; then
  cp "$work/amd64.deb" "$work/replacement"
  mv "$work/replacement" "$work/build.deb"
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/replace-build"
work="$temp" EXUVIA_SSH_BIN="$temp/replace-build" exuvia start --run-id "$id" --artifact "$temp/build.deb" >/dev/null
cmp "$temp/amd64.deb" "$temp/build.deb"
cmp "$temp/all.deb" "$mock_root/linux-upload"
hash=$(shasum -a 256 "$mock_root/linux-upload" | cut -d' ' -f1)
jq -e --arg hash "$hash" '.application | .installation.sha256 == $hash and .status == "launched" and .launch.app' "$(state_path "$id")" >/dev/null
exuvia install --run-id "$id" --artifact "$temp/all.deb" >/dev/null
jq -e '.application | .status == "installed" and .installation.token and (has("launch") or has("token") | not)' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Stale

# The individual commands carry the same obligation once a launch has
# occurred. A replacement can reuse the same token without being launched.
id=$(new_run_for linux manual-replacement)
exuvia up --run-id "$id" >/dev/null
exuvia install --run-id "$id" --artifact "$temp/all.deb" >/dev/null
token=$(jq -er .application.installation.token "$(state_path "$id")")
exuvia ui --run-id "$id" -- app launch "$token" --json >/dev/null
exuvia observe --run-id "$id" --name first >/dev/null
exuvia install --run-id "$id" --artifact "$temp/all.deb" >/dev/null
jq -e --arg token "$token" '.application | .status == "installed" and .installation.token == $token
  and .setup == {status:"relaunch_required"} and (has("launch") | not)' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS_WITH_RETRY --summary Stale
jq -e '.outcome == "BLOCKED" and .status == "deleted"' "$(state_path "$id")" >/dev/null

# A launch that loses its reply cannot inherit an old launch receipt or
# turn a manual installation into an install-only pass.
cat > "$temp/lost-launch" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *" app launch "* ]]; then
  "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@" > "$MOCK_EXUVIA_ROOT/launch-reply"
  exit 255
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/lost-launch"
for kind in first again; do
  id=$(new_run_for linux "launch-lost-$kind")
  if [[ $kind == first ]]; then
    exuvia up --run-id "$id" >/dev/null
    exuvia install --run-id "$id" --artifact "$temp/all.deb" >/dev/null
  else
    exuvia start --run-id "$id" --artifact "$temp/all.deb" >/dev/null
  fi
  token=$(jq -er .application.installation.token "$(state_path "$id")")
  EXUVIA_SSH_BIN="$temp/lost-launch" expect_exit 255 exuvia ui --run-id "$id" -- app launch "$token" --json
  jq -e '.success' "$mock_root/launch-reply" >/dev/null
  jq -e --arg token "$token" '.application | .status == "launching" and .token == $token and (has("launch") | not)' \
    "$(state_path "$id")" >/dev/null
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Unconfirmed
  jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null
done

# A dropped reply is different from a transfer failure. The installer
# already ran, so even a new launch of the old token proves no checksum.
id=$(new_run_for linux dropped-receipt)
exuvia start --run-id "$id" --artifact "$temp/all.deb" >/dev/null
exuvia observe --run-id "$id" --name before-install >/dev/null
cat > "$temp/lost-receipt" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'install-artifact.sh '* ]]; then
  "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@" > "$work/receipt"
  exit 255
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/lost-receipt"
cp "$temp/all.deb" "$temp/second.deb"
print v2 >> "$temp/second.deb"
work="$temp" EXUVIA_SSH_BIN="$temp/lost-receipt" expect_exit 255 exuvia install --run-id "$id" --artifact "$temp/second.deb"
cmp "$mock_root/linux-upload" "$temp/second.deb"
assert_file_contains "$temp/receipt" INSTALLED_APP=
jq -e '.application | .status == "installing" and .installer_exited == false
  and (has("installation") or has("launch") | not) and (.previous.artifact | endswith("/all.deb"))' "$(state_path "$id")" >/dev/null
: > "$mock_root/security-args"
expect_exit 2 exuvia secret type --run-id "$id" --name fixture.password --app 'Exuvia Fixture' \
  --snapshot evidence/before-install.json --element-id atspi:0/1/4
[[ ! -s "$mock_root/security-args" ]]
expect_exit 2 exuvia ui --run-id "$id" -- app launch "$(jq -er .application.previous.token "$(state_path "$id")")" --json
: > "$mock_root/scp-commands"
expect_exit 2 exuvia install --run-id "$id" --artifact "$temp/all.deb"
[[ ! -s "$mock_root/scp-commands" ]]
cmp "$mock_root/linux-upload" "$temp/second.deb"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Unconfirmed
assert_file_contains "$(result_for "$id")/report.md" 'last guest installation was never confirmed'

# A manual capture can return a complete JSON document before SSH fails.
# The failed output must not authorize lookup. Reinstall and relaunch can
# also return the very same driver snapshot ID for a different process.
id=$(new_run_for linux retired-form)
exuvia start --run-id "$id" --artifact "$temp/all.deb" >/dev/null
result=$(result_for "$id")
cat > "$temp/lost-form" <<'MOCK'
#!/bin/zsh
"$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
[[ "$*" != *' see '* ]] || exit 255
MOCK
chmod +x "$temp/lost-form"
field=(--run-id "$id" --app 'Exuvia Fixture' --element-id atspi:0/1/4)
enter=(secret type --name fixture.password "${field[@]}")
rc=0
EXUVIA_SSH_BIN="$temp/lost-form" exuvia ui --run-id "$id" -- see --app 'Exuvia Fixture' --json --path /tmp/form.png \
  > "$result/evidence/failed.json" 2>/dev/null || rc=$?
[[ $rc == 255 ]]
jq -e '.success == false and .checkpoint_rejected and .data.snapshot_id' "$result/evidence/failed.json" >/dev/null
expect_exit 2 exuvia "${enter[@]}" --snapshot evidence/failed.json
exuvia observe --run-id "$id" --name first-form >/dev/null
exuvia install --run-id "$id" --artifact "$temp/second.deb" >/dev/null
token=$(jq -er .application.installation.token "$(state_path "$id")")
expect_exit 2 exuvia "${enter[@]}" --snapshot evidence/first-form.json
exuvia ui --run-id "$id" -- app launch "$token" --json >/dev/null
expect_exit 2 exuvia "${enter[@]}" --snapshot evidence/first-form.json
exuvia observe --run-id "$id" --name fresh-form >/dev/null
expect_exit 2 exuvia "${enter[@]}" --snapshot evidence/first-form.json
[[ ! -s "$mock_root/security-args" && ! -s "$mock_root/secret-stdin" ]]
exuvia "${enter[@]}" --snapshot evidence/fresh-form.json >/dev/null
exuvia ui --run-id "$id" -- app launch "$token" --json >/dev/null
expect_exit 2 exuvia secret clear "${field[@]}" --snapshot evidence/fresh-form.json
[[ ! -s "$mock_root/secret-clear-argv" && ! -e "$state/active/linux" ]]
jq -e '.status == "deleted" and .credentials.status == "unsafe"' "$(state_path "$id")" >/dev/null

# A refused destination is not owned, even when it matches the run identity.
id=$(new_run_for linux collision)
print -r -- exuvia-run-linux-collision >> "$mock_root/vms"
expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/all.deb"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Invalid
assert_file_contains "$mock_root/vms" exuvia-run-linux-collision
jq -e '.outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null

export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh"
# Plain Peekaboo output remains available for diagnosis. It cannot confirm
# the process that was launched or preserve a previous launch receipt.
id=$(new_run_for macos manual-launch)
exuvia up --run-id "$id" >/dev/null
token=$(exuvia install --run-id "$id" --artifact "$temp/fixture.zip" | sed -n 's/^INSTALLED_APP=//p')
plain=$(EXUVIA_SSH_BIN="$temp/start-ssh" exuvia ui --run-id "$id" -- app launch "$token")
[[ "$plain" == 'Opened Exuvia Fixture' ]]
jq -e '.application | .status == "launching" and .setup == {status:"manual"}
  and .token == .installation.token and (has("launch") | not)' \
  "$(state_path "$id")" >/dev/null
exuvia ui --run-id "$id" -- app launch "$token" --json >/dev/null
jq -e '.application | .status == "launched" and .launch.token == .installation.token and .launch.launched_at' "$(state_path "$id")" >/dev/null
# A manual launch and observation have no automatic setup-desktop.png.
exuvia observe --run-id "$id" --name manual --window-title 'Exuvia Fixture' >/dev/null
[[ ! -e "$(result_for "$id")/evidence/setup-desktop.png" ]]
exuvia ui --run-id "$id" -- swipe --from-coords 20,30 --to-coords 180,30 --app 'Exuvia Fixture' \
  --window-title 'Exuvia Fixture' --window-id 49 --foreground --no-auto-focus --json >/dev/null
[[ $(wc -l < "$mock_root/gestures") -eq 1 ]]
/bin/rm "$mock_root/gestures" "$mock_root/moved"
EXUVIA_SSH_BIN="$temp/start-ssh" exuvia ui --run-id "$id" -- app launch "$token" >/dev/null
jq -e --arg token "$token" '.application | .status == "launching" and .token == $token and (has("launch") | not)' \
  "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Stale
jq -e '.outcome == "BLOCKED" and .status == "deleted"' "$(state_path "$id")" >/dev/null

# Tahoe can leave AccessibilityUIServer active with no application window.
# A Finder setup action must not become the product launch or suppress consent.
id=$(new_run_for macos desktop-login)
MOCK_MAC_LOGIN=accessibility exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
result=$(result_for "$id")
[[ -s "$result/evidence/setup-desktop.png" && -e "$mock_root/finder-open" ]]
assert_file_contains "$result/timeline.md" "Opened the guest Finder"
jq -e '.data.pid == 396 and .data.bundle_id == "com.apple.finder"' "$result/evidence/setup-finder.json" >/dev/null
jq -e '.application | .status == "launched" and .launch.app == "Exuvia Fixture"
  and .launch.token == .installation.token and .setup.status == "confirmed"' "$(state_path "$id")" >/dev/null
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null
for fault in wrong-pid lost-focus other-dialog; do
  /bin/rm "$mock_root/finder-open"
  id=$(new_run_for macos "desktop-$fault")
  consent=none
  [[ $fault != other-dialog ]] || consent=other
  : > "$mock_root/ssh-commands"
  : > "$mock_root/scp-commands"
  MOCK_MAC_LOGIN=$fault MOCK_CONSENT=$consent expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
  # A completed upload does not authorize installation after failed setup.
  assert_file_contains "$mock_root/scp-commands" "install-artifact.zsh"
  if grep -Fq 'install-artifact.zsh' "$mock_root/ssh-commands"; then exit 1; fi
  [[ -e "$mock_root/finder-open" && ! -e "$mock_root/consent-clicked" ]]
  jq -e '.application | .status == "preparing" and .requested_at and (has("installation") or has("launch") | not)' "$(state_path "$id")" >/dev/null
  exuvia finish --run-id "$id" --status BLOCKED --summary "Desktop unavailable" >/dev/null
done
/bin/rm "$mock_root/finder-open"

cat > "$temp/reject-upload" <<'MOCK'
#!/bin/zsh
[[ "$*" != *install-artifact.zsh* ]] || exit 1
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
chmod +x "$temp/reject-upload"
id=$(new_run_for macos upload-failed)
EXUVIA_SCP_BIN="$temp/reject-upload" expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
[[ -s "$(result_for "$id")/evidence/setup-desktop.png" ]]
jq -e '.application.status == "preparing"' "$(state_path "$id")" >/dev/null
exuvia finish --run-id "$id" --status BLOCKED --summary "Upload unavailable" >/dev/null

# Clearing the two stock macOS notices must not click an unrelated banner,
# turn a setup action into an app launch, or act again at prelaunch.
id=$(new_run_for macos desktop-banners)
MOCK_MAC_BANNERS=1 exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
[[ -s "$mock_root/closed-banners" && $(<"$mock_root/closed-banners") == $'tips\nlogin' ]]
jq -e '.application.launch.app == "Exuvia Fixture"' "$(state_path "$id")" >/dev/null
exuvia finish --run-id "$id" --status PASS --summary "Desktop ready" >/dev/null

for consent in other duplicate known; do
  export MOCK_CONSENT=$consent
  id=$(new_run_for macos "consent-$consent")
  if [[ "$consent" != known ]]; then
    expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
    [[ ! -e "$mock_root/consent-clicked" ]]
    exuvia finish --run-id "$id" --status BLOCKED --summary "Unexpected dialog" >/dev/null
    continue
  fi
  exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
  [[ -e "$mock_root/consent-clicked" ]]
  jq -e '.application | .installation.architecture == "arm64" and .setup.status == "confirmed" and .setup.completed_at' "$(state_path "$id")" >/dev/null
  summary=$(exuvia observe --run-id "$id" --name fixture)
  jq -e '.window_id == 49 and .controls[0].label == "Change state"' <<< "$summary" >/dev/null
  assert_file_contains "$mock_root/ssh-commands" "peekaboo image --mode screen --screen-index 0 --format png --path /tmp/exuvia-$id-fixture.desktop.png"
  MOCK_MAC_DESKTOP_FAIL=1 expect_exit 2 exuvia observe --run-id "$id" --name no-screen
  MOCK_WRONG_DESKTOP_SIZE=1 expect_exit 2 exuvia observe --run-id "$id" --name cropped
  [[ ! -e "$(result_for "$id")/evidence/no-screen.desktop.png" ]]
  exuvia timeline add --run-id "$id" --name fixture --title Mac --description Verified --status PASS >/dev/null
  exuvia observe --run-id "$id" --name titled --window-title 'Exuvia Fixture' >/dev/null
  expect_exit 2 exuvia observe --run-id "$id" --name missing --window-title 'No such window'
  MOCK_MACOS_DUPLICATE_WINDOW=1 expect_exit 2 exuvia observe --run-id "$id" --name duplicate --window-title 'Exuvia Fixture'
  MOCK_MACOS_DUPLICATE_WINDOW=1 exuvia observe --run-id "$id" --name exact --window-title 'Exuvia Fixture' --window-id 49 >/dev/null
  exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null
  assert_file_contains "$mock_root/tart-commands" "stop exuvia-run-macos-$id --timeout 5"
  assert_file_contains "$(result_for "$id")/timeline.md" 'consent-after.png'
  assert_file_contains "$(result_for "$id")/timeline.md" '![Mac](./evidence/fixture.desktop.png)'
done
[[ ! -e "$mock_root/finder-open" ]]

# A delayed renewal can arrive during installation. Clear it once before
# launch so the new app never has to compete with Finder for activation.
/bin/rm "$mock_root/consent-clicked"
id=$(new_run_for macos install-consent)
MOCK_CONSENT=install exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
result=$(result_for "$id")
[[ -s "$result/evidence/setup-prelaunch.png" && -s "$result/evidence/consent-after.png" ]]
[[ ! -e "$result/evidence/reactivate.json" ]]
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null

# A delayed permission renewal may take focus after activation. Check the
# recipient independently on click and again before keyboard delivery.
/bin/rm "$mock_root/consent-clicked"
id=$(new_run_for macos late-consent)
MOCK_CONSENT=none exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
MOCK_CONSENT=known exuvia observe --run-id "$id" --name ready --window-title 'Exuvia Fixture' >/dev/null
[[ -s "$(result_for "$id")/evidence/reactivate.json" && -e "$mock_root/consent-clicked" ]]
flags=(--app 'Exuvia Fixture' --window-title 'Exuvia Fixture' --window-id 49 --foreground --no-auto-focus --json)
# A transition warning must preserve both original captures. No automatic
# second observation or repeat of the action is allowed.
for view in aligned transition blank; do
  summary=$(MOCK_MAC_CAPTURE="$view" exuvia observe --run-id "$id" --name "$view")
  jq -e --arg view "$view" 'if $view == "aligned" then .capture_warnings == []
    elif $view == "transition" then .capture_warnings[0] | contains("differ")
    else .capture_warnings[0] | contains("uniform") end' <<< "$summary" >/dev/null
  [[ -s "$(jq -r .screenshot <<< "$summary")" && -s "$(jq -r .desktop_screenshot <<< "$summary")" ]]
  [[ $(grep -c "peekaboo see .*$id-$view.png" "$mock_root/ssh-commands") == 1 ]]
done
MOCK_MACOS_CLICK_TARGET=UserNotificationCenter expect_exit 2 exuvia ui --run-id "$id" -- click --on elem_2 "${flags[@]}"
exuvia ui --run-id "$id" -- click --on elem_2 "${flags[@]}" >/dev/null
MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia ui --run-id "$id" -- type accepted "${flags[@]}"
MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia ui --run-id "$id" -- hotkey cmd+comma "${flags[@]}"
MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia ui --run-id "$id" -- press return "${flags[@]}"
[[ ! -e "$mock_root/mac-typed" && ! -e "$mock_root/mac-key" ]]
points=(--from-coords 20,30 --to-coords 180,30)
for gesture in drag swipe; do
  MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]}"
  MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]:#--foreground}"
  expect_exit 64 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" --foreground --no-auto-focus --json
  expect_exit 64 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]}" --window-id 50
  expect_exit 64 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]}" --duration 5000
  expect_exit 64 exuvia ui --run-id "$id" -- "$gesture" --from-coords 1,1 --to-coords 320,5 "${flags[@]}"
  MOCK_MAC_ORIGIN_X=1220 expect_exit 2 exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]}"
done
[[ ! -e "$mock_root/moved" && ! -e "$mock_root/gestures" ]]
MOCK_MAC_HOVER_PANEL=1 expect_exit 2 exuvia ui --run-id "$id" -- drag "${points[@]}" "${flags[@]}"
[[ -e "$mock_root/moved" && ! -e "$mock_root/gestures" ]]
/bin/rm "$mock_root/moved"
MOCK_MAC_MOVED=1 expect_exit 2 exuvia ui --run-id "$id" -- drag "${points[@]}" "${flags[@]}"
MOCK_MOVE_X=50 expect_exit 2 exuvia ui --run-id "$id" -- drag "${points[@]}" "${flags[@]}"
MOCK_MAC_POINTER_X=90 expect_exit 2 exuvia ui --run-id "$id" -- swipe "${points[@]}" "${flags[@]}"
EXUVIA_UI_TIMEOUT_SECONDS=1 MOCK_MOVE_DELAY=0.36 expect_exit 124 exuvia ui --run-id "$id" -- drag \
  "${points[@]}" "${flags[@]}" --duration 800
[[ -e "$mock_root/moved" && ! -e "$mock_root/gestures" ]]
# Even when the driver reports the right endpoints, a focus change after
# dispatch must block the action without sending a second gesture.
MOCK_MAC_LOST_FOCUS=1 expect_exit 2 exuvia ui --run-id "$id" -- swipe "${points[@]}" "${flags[@]}"
[[ $(wc -l < "$mock_root/gestures") -eq 1 ]]
if MOCK_GESTURE_DISCONNECT=1 exuvia ui --run-id "$id" -- drag "${points[@]}" "${flags[@]}" 2>"$temp/disconnect"; then
  exit 1
else
  [[ $? == 255 ]]
fi
assert_file_contains "$temp/disconnect" "gesture may have been delivered"
[[ $(wc -l < "$mock_root/gestures") -eq 2 ]]
MOCK_DRAG_X=250 expect_exit 2 exuvia ui --run-id "$id" -- drag "${points[@]}" "${flags[@]}"
for gesture in drag swipe; do
  receipt=$(exuvia ui --run-id "$id" -- "$gesture" "${points[@]}" "${flags[@]}")
  jq -e '.success and .exuvia.window_id == 49 and .exuvia.delivery == "unverified"' <<< "$receipt" >/dev/null
done
[[ $(wc -l < "$mock_root/gestures") -eq 5 ]]
exuvia ui --run-id "$id" -- hotkey cmd+comma "${flags[@]}" >/dev/null
[[ -e "$mock_root/mac-key" ]]
exuvia ui --run-id "$id" -- type accepted "${flags[@]}" >/dev/null
[[ -e "$mock_root/mac-typed" ]]
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null

# A prompt can also arrive after the screenshot but before the first click.
# Resolve it before delivering the action. Never replay a click.
/bin/rm "$mock_root/consent-clicked"
id=$(new_run_for macos late-click)
MOCK_CONSENT=none exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
MOCK_CONSENT=none exuvia observe --run-id "$id" --name ready --window-title 'Exuvia Fixture' >/dev/null
# A reused checkpoint must be refused before it can interact with the guest.
MOCK_CONSENT=known expect_exit 2 exuvia observe --run-id "$id" --name ready
[[ ! -e "$mock_root/consent-clicked" ]]
MOCK_CONSENT=known exuvia ui --run-id "$id" -- click --on elem_2 "${flags[@]}" >/dev/null
[[ -s "$(result_for "$id")/evidence/reactivate.json" && -e "$mock_root/consent-clicked" ]]
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null

# A late renewal must not redirect a pending click or a focus retry to
# a replacement window, even if it appeared before the first focus probe.
cat > "$temp/replaced-window" <<'MOCK'
#!/bin/zsh
set -euo pipefail
if [[ "$*" == *'peekaboo list windows '* && -e "$MOCK_EXUVIA_ROOT/consent-clicked" ]]; then
  "$EXUVIA_HOME/tests/mocks/ssh" "$@" | jq -c '(.data.windows[] | select(.window_id == 49).window_id) = 50'
else
  exec "$EXUVIA_HOME/tests/mocks/ssh" "$@"
fi
MOCK
chmod +x "$temp/replaced-window"
/bin/rm "$mock_root/consent-clicked"
id=$(new_run_for macos late-replacement)
MOCK_CONSENT=none exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
touch "$mock_root/activation-attempted"
EXUVIA_SSH_BIN="$temp/replaced-window" MOCK_CONSENT=activation MOCK_MACOS_BACKGROUND=1 \
  expect_exit 2 exuvia ui --run-id "$id" -- click --on elem_2 "${flags[@]}"
result=$(result_for "$id")
[[ -s "$result/evidence/reactivate.json" && ! -e "$result/evidence/focus-retry.json" ]]
exuvia finish --run-id "$id" --status BLOCKED --summary Replaced >/dev/null
/bin/rm "$mock_root/activation-attempted"

# A slower installation can leave the prompt in front of the first activation.
# A transient Finder response requires positive proof that the app took focus.
/bin/rm "$mock_root/consent-clicked"
id=$(new_run_for macos activation-consent)
MOCK_CONSENT=activation exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
result=$(result_for "$id")
jq -e '.id == 49 and .front' "$result/evidence/focus-confirmed.json" >/dev/null
[[ -s "$result/evidence/consent-before.png" && -s "$result/evidence/consent-after.png" ]]
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null
/bin/rm "$mock_root/consent-clicked" "$mock_root/activation-attempted"
id=$(new_run_for macos unfocused)
MOCK_CONSENT=activation MOCK_MACOS_BACKGROUND=1 expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
[[ ! -s "$(result_for "$id")/evidence/focus-confirmed.json" ]]
jq -e '.application | .status == "launched" and .launch.app
  and .setup.status == "requested" and .setup.completed_at == null' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Unfocused
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$(state_path "$id")" >/dev/null

# A Finder takeover after the known consent may get one activation retry.
# A replacement window with the same title still cannot receive input.
for next_id in 49 50; do
  /bin/rm -f "$mock_root"/{consent-clicked,activation-attempted,activation-finder,activation-retry}
  id=$(new_run_for macos "finder-retry-$next_id")
  result=$(result_for "$id")
  export MOCK_CONSENT=activation MOCK_MACOS_BACKGROUND=1 MOCK_FINDER_RETRY=$next_id
  if [[ "$next_id" == 49 ]]; then
    exuvia start --run-id "$id" --artifact "$temp/fixture.zip" >/dev/null
    jq -e '.id == 49 and .front' "$result/evidence/focus-confirmed.json" >/dev/null
    assert_file_contains "$result/timeline.md" "PASS_WITH_RETRY"
    exuvia finish --run-id "$id" --status PASS_WITH_RETRY --summary Retried >/dev/null
  else
    expect_exit 2 exuvia start --run-id "$id" --artifact "$temp/fixture.zip"
    [[ ! -s "$result/evidence/focus-confirmed.json" ]]
    exuvia finish --run-id "$id" --status BLOCKED --summary Replaced >/dev/null
  fi
  [[ -s "$result/evidence/focus-retry.json" && -s "$result/evidence/focus-before-retry.png" ]]
  unset MOCK_CONSENT MOCK_MACOS_BACKGROUND MOCK_FINDER_RETRY
done

# Exercise the full Windows wrapper with the real CRLF guest-output contract.
export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-windows"
id=$(new_run_for windows local-windows)
touch "$temp/fixture.msi"
exuvia start --run-id "$id" --artifact "$temp/fixture.msi" >/dev/null
jq -e '.application | .status == "launched" and .setup.status == "confirmed"
  and .setup.completed_at and .launch.app == "5150" and .launch.token == .installation.token
  and (.installation.token | endswith("ExuviaFixture.exe"))' "$(state_path "$id")" >/dev/null
summary=$(exuvia observe --run-id "$id" --name ready --window-title 'Exuvia Fixture')
jq -e '.window_id == "0x00123456" and .controls[0].selector == "PasswordInput"' <<< "$summary" >/dev/null
jq -e '.arguments[0] == "5150" and .arguments[1] == "title=Exuvia Fixture" and
  .arguments[3] == "--desktop"' "$mock_root/see-requests" >/dev/null
exuvia timeline add --run-id "$id" --name ready --title Windows --description Verified --status PASS >/dev/null
assert_file_contains "$(result_for "$id")/timeline.md" '![Windows](./evidence/ready.desktop.png)'
MOCK_DESKTOP_PATH='C:\Windows\Temp\unrelated.png' expect_exit 2 exuvia observe --run-id "$id" --name wrong-desktop
MOCK_WRONG_DESKTOP_SIZE=1 expect_exit 2 exuvia observe --run-id "$id" --name small-desktop
[[ ! -e "$(result_for "$id")/evidence/small-desktop.desktop.png" ]]
expect_exit 2 exuvia observe --run-id "$id" --name wrong-process --app 4242
MOCK_WRONG_PNG_SIZE=1 expect_exit 2 exuvia observe --run-id "$id" --name wrong-size
[[ ! -e "$(result_for "$id")/evidence/wrong-size.png" ]]
# Neither a rejected snapshot of the existing window nor a new HWND with a
# rejected screenshot can authorize lookup or change the Windows target.
cat > "$temp/other-window" <<'MOCK'
#!/bin/zsh
set -euo pipefail
"$EXUVIA_HOME/tests/mocks/ssh-windows" "$@" | sed 's/0x00123456/0x00ABCDEF/g'
MOCK
chmod +x "$temp/other-window"
EXUVIA_SSH_BIN="$temp/other-window" MOCK_WRONG_PNG_SIZE=1 \
  expect_exit 2 exuvia observe --run-id "$id" --name other-window
jq -e '.windows_hwnd == "0x00123456"' "$(state_path "$id")" >/dev/null
rm -f "$mock_root/security-args"
: > "$mock_root/windows-bridge-requests"
for rejected in wrong-size other-window wrong-desktop small-desktop; do
  jq -e '.success == false and .checkpoint_rejected and .data.ui_elements' \
    "$(result_for "$id")/evidence/$rejected.json" >/dev/null
  expect_exit 2 exuvia secret type --run-id "$id" --name fixture.password --app 5150 \
    --snapshot "evidence/$rejected.json" --element-id PasswordInput
done
[[ ! -e "$mock_root/security-args" && ! -s "$mock_root/windows-bridge-requests" ]]
MOCK_INVALID_PNG_DATA=1 expect_exit 2 exuvia observe --run-id "$id" --name broken-stream
[[ ! -e "$(result_for "$id")/evidence/broken-stream.png" ]]
exuvia finish --run-id "$id" --status PASS --summary Done >/dev/null
jq -e '.status == "deleted" and .outcome == "PASS"' "$(state_path "$id")" >/dev/null

# A lost launch reply must never commit a window, even if the guest did
# start the app. A replacement file must remain untouched.
id=$(new_run_for windows replaced-launch)
cat > "$temp/replace-launch" <<'MOCK'
#!/bin/zsh
set -euo pipefail
if [[ -f "$receipt" && ! -e "$receipt.original" ]]; then
  mv "$receipt" "$receipt.original"
  print -r -- replacement > "$receipt"
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-windows" "$@"
MOCK
chmod +x "$temp/replace-launch"
receipt="$(result_for "$id")/evidence/launch.json"
expect_exit 2 env receipt="$receipt" EXUVIA_SSH_BIN="$temp/replace-launch" \
  "$EXUVIA_HOME/bin/exuvia" start --run-id "$id" --artifact "$temp/fixture.msi"
[[ $(<"$receipt") == replacement && -f "$receipt.original" && ! -s "$receipt.original" ]]
jq -e '(.application | .status == "launching" and .installation.token == .token and (has("launch") | not))
    and .windows_hwnd == null and .windows_app == null and .windows_window_title == null' "$(state_path "$id")" >/dev/null
expect_exit 2 exuvia ui --run-id "$id" -- invoke SubmitButton --json
exuvia down --run-id "$id" >/dev/null

# After a Windows reinstall, neither an implicit HWND nor a stale installer
# token can route input to the previous instance.
id=$(new_run_for windows windows-reinstall)
exuvia start --run-id "$id" --artifact "$temp/fixture.msi" >/dev/null
old=$(jq -er .application.installation.token "$(state_path "$id")")
mock_pe "$temp/Other.exe" arm64
exuvia install --run-id "$id" --artifact "$temp/Other.exe" --app-name Other >/dev/null
expect_exit 2 exuvia ui --run-id "$id" -- invoke SubmitButton --json
exuvia ui --run-id "$id" -- list-windows --json >/dev/null
expect_exit 2 exuvia ui --run-id "$id" -- see --app 5150 --path 'C:\Temp\old.png' --json
jq -e 'has("windows_hwnd") and .windows_hwnd == null' "$(state_path "$id")" >/dev/null
: > "$mock_root/windows-bridge-requests"
expect_exit 2 exuvia ui --run-id "$id" -- invoke SubmitButton --json
expect_exit 2 exuvia ui --run-id "$id" -- app launch "$old" --wait-until-ready --json
[[ ! -s "$mock_root/windows-bridge-requests" ]]
token=$(jq -er .application.installation.token "$(state_path "$id")")
exuvia ui --run-id "$id" -- app launch "$token" --wait-until-ready --json >/dev/null
exuvia ui --run-id "$id" -- invoke SubmitButton --json >/dev/null
exuvia finish --run-id "$id" --status PASS --summary Relaunched >/dev/null
print -r -- 'workflow tests passed'
