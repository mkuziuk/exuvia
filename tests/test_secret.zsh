#!/bin/zsh
# Synthetic entries only. Exercise the field binding across controller invocations.
set -euo pipefail
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-secret.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
trap 'if [[ -o errexit ]]; then print -ru2 -- "Credential test failed for ${id:-setup}"; fi' ZERR
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
# Allow version probes and mock SSH helpers time to start on a busy CI runner.
# The lost-delivery and stalled-clear cases set their own shorter deadlines.
export EXUVIA_VM_TIMEOUT_SECONDS=5 EXUVIA_SSH_TIMEOUT_SECONDS=5
export EXUVIA_TARGETS_FILE="$EXUVIA_HOME/config/targets.local.json"

new_form() {
  platform=$1
  id=$(new_run_for "$platform" "$2")
  record=$(state_path "$id")
  result=$(result_for "$id")
  case "$platform" in
    macos) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh" ;;
    linux) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-linux" ;;
    windows) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-windows" ;;
  esac
  exuvia up --run-id "$id" >/dev/null
  if [[ "$platform" == windows ]]; then
    jq '.windows_app="Fixture" | .windows_hwnd="42" | .windows_window_title="Fixture"' "$record" > "$record.tmp"
    mv "$record.tmp" "$record"
  fi
  snapshot="$result/evidence/form.json"
  jq -cj -n '
    def field($name; $x):
      {id:$name, automation_id:$name, is_actionable:true, role_description:"secure text field",
       window_hwnd:42, bounds:{x:$x,y:200,width:60,height:30}};
    {success:true, exuvia_capture_id:"mock", data:{snapshot_id:"form-id", app:"Fixture", application_name:"Fixture", window_title:"Fixture",
      windows:[{hwnd:42,title:"Fixture"}], ui_elements:[field("ControlA";10),field("ControlB";110)]}}' > "$snapshot"
  # These synthetic two-field forms bypass the UI mocks. Supply the same
  # receipt that an accepted observation would have recorded.
  jq --arg hash "$(shasum -a 256 "$snapshot" | cut -d' ' -f1)" '.secure_snapshot_sha256=$hash' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  field_args=(--run-id "$id" --app Fixture --snapshot evidence/form.json)
  : > "$mock_root/secret-clear-argv"
}

enter_field() {
  exuvia secret type --name fixture.password "${field_args[@]}" --element-id "$1" >/dev/null
}

clear_field() {
  exuvia secret clear "${field_args[@]}" --element-id "$1" >/dev/null
}

assert_unsafe_deletion() {
  jq -e '.credentials.status == "unsafe" and .credentials.reason and .status == "deleted"' "$record" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
  expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Unsafe
}

for platform in macos linux windows; do
  new_form "$platform" "wrong-recipient-$platform"
  : > "$mock_root/security-args"
  expect_exit 2 exuvia secret type --run-id "$id" --name fixture.password --app Other \
    --snapshot evidence/form.json --element-id ControlA
  [[ ! -s "$mock_root/security-args" ]]
  enter_field ControlA
  expect_exit 2 exuvia secret clear --run-id "$id" --app Other --snapshot evidence/form.json --element-id ControlA
  assert_unsafe_deletion
done

# An invalid snapshot receipt must enter the safety path even when normal
# run decoding fails. Never capture again or send an unbound clear.
new_form linux invalid-snapshot-receipt
enter_field ControlA
jq '.secure_snapshot_sha256=42' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
: > "$mock_root/ssh-commands"
: > "$mock_root/security-args"
expect_exit 2 clear_field ControlA
jq -e '.credentials.status == "unsafe" and .credentials.uses[0].alias == "fixture.password" and .status == "deleted"
  and .outcome == "BLOCKED" and .secure_snapshot_sha256 == 42' "$record" >/dev/null
[[ ! -e "$state/active/$platform" ]]
expect_exit 1 exuvia report --run-id "$id" --status PASS --summary Unsafe
[[ ! -s "$mock_root/security-args" && ! -s "$mock_root/ssh-commands" ]]

# Losing the readiness receipt also withdraws access. A guarded clear
# must still delete the owned guest without making another SSH connection.
new_form linux invalid-session-receipt
enter_field ControlA
jq 'del(.session.guest.ready_at)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
: > "$mock_root/ssh-commands"
expect_exit 2 clear_field ControlA
jq -e '.credentials.status == "unsafe" and .credentials.uses[0].alias == "fixture.password"
  and .status == "deleted" and .outcome == "BLOCKED" and .damaged_session.guest
  and .session.guest == null' "$record" >/dev/null
[[ ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" ]]

# The guest can acknowledge typing before the controller can record it.
# A broken timeline must leave no guest or unbound clear behind.
new_form linux invalid-credential-log
print -r -- '{}' >> "$result/timeline.jsonl"
expect_exit 1 enter_field ControlA
[[ ! -s "$mock_root/secret-clear-argv" && ! -e "$state/active/linux" ]]
jq -e '.status == "deleted" and .credentials.status == "unsafe" and
       .credentials.uses[0].alias == "fixture.password"' "$record" >/dev/null

# A valid second password element cannot attest to clearing the first.
new_form macos other-field
enter_field ControlA
expect_exit 2 clear_field ControlB
[[ ! -s "$mock_root/secret-clear-argv" ]]
assert_unsafe_deletion

# Replacing the target's coordinates under the same ID is also unsafe.
new_form linux moved-field
enter_field ControlA
jq '.data.ui_elements[0].bounds.x = 110' "$snapshot" > "$snapshot.tmp"
mv "$snapshot.tmp" "$snapshot"
expect_exit 2 clear_field ControlA
[[ ! -s "$mock_root/secret-clear-argv" ]]
assert_unsafe_deletion

# Multiple entries in one target still leave one field to clear. A clear
# can address any populated field, but cannot certify the entire form early.
new_form macos multiple-fields
enter_field ControlA
enter_field ControlA
enter_field ControlB
jq -e '.credentials.status == "pending" and (.credentials.uses | length) == 3 and
       ([.credentials.uses[].field] | unique | length) == 2 and
       all(.credentials.uses[]; (.field | test("^[0-9a-f]{64}$")) and (has("cleared_at") | not))' "$record" >/dev/null
expect_exit 1 grep -E 'ControlA|ControlB|form-id' "$record"
clear_field ControlA
jq -e '.credentials.status == "pending" and (.credentials.uses |
       .[0].cleared_at and .[0].cleared_at == .[1].cleared_at and (.[2] | has("cleared_at") | not))' "$record" >/dev/null
clear_field ControlB
jq -e '.credentials.status == "cleared" and (.credentials.uses | length) == 3 and
       all(.credentials.uses[]; .cleared_at)' "$record" >/dev/null
# Once a credential has been used, even an explicitly requested inspection
# of a cleared form must not widen to the rest of the guest desktop.
: > "$mock_root/ssh-commands"
summary=$(MOCK_MAC_CAPTURE=blank exuvia observe --run-id "$id" --name cleared --app 'Exuvia Fixture')
jq -e '.desktop_screenshot == null and .capture_warnings == [] and .window_id == 49' <<< "$summary" >/dev/null
[[ -s "$result/evidence/cleared.png" && ! -e "$result/evidence/cleared.desktop.png" ]]
expect_exit 1 grep -F 'image --mode screen' "$mock_root/ssh-commands"
exuvia timeline add --run-id "$id" --name cleared --title Cleared --description Inspected --status PASS >/dev/null
assert_file_contains "$result/timeline.md" '[App window](./evidence/cleared.png)'
expect_exit 1 grep -F '![Cleared]' "$result/timeline.md"
exuvia down --run-id "$id" >/dev/null

# Losing a populated field identity must block new input and retention,
# even if a stale receipt describes the form as cleared.
new_form linux missing-field-receipts
enter_field ControlA
jq 'del(.credentials.uses[0].field)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
: > "$mock_root/security-args"
expect_exit 2 enter_field ControlB
[[ ! -s "$mock_root/security-args" ]]
jq '.credentials.status="cleared" | .credentials.uses[0].cleared_at=.started_at' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
exuvia cleanup --run-id "$id" >/dev/null

# SSH accepted the input, but the operation may still be pending in the
# guest after the timeout. A clear would race it and cannot prove safety.
new_form linux lost-delivery
cat > "$temp/lost-delivery" <<'MOCK'
#!/bin/zsh
set -eu
[[ $1 != --check ]] || exit 0
if [[ "$*" == *'type-secret.sh type '* ]]; then
  /bin/cat >/dev/null
  touch "$MOCK_EXUVIA_ROOT/input-received"
  exec /bin/sleep 5
fi
exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/lost-delivery"
# Run the new script once before timing the missing acknowledgement.
"$temp/lost-delivery" --check
EXUVIA_SSH_TIMEOUT_SECONDS=1 EXUVIA_SSH_BIN="$temp/lost-delivery" expect_exit 2 enter_field ControlA
[[ -e "$mock_root/input-received" && ! -s "$mock_root/secret-clear-argv" ]]
assert_unsafe_deletion

# Kill only the controller under test after its final SSH request arrives,
# before the helper confirms either action. SIGKILL skips signal recovery.
cat > "$temp/unacknowledged" <<'MOCK'
#!/bin/zsh
set -eu
case "$*" in
  *'type-secret.sh type'*) /bin/cat >/dev/null ;;
  *'type-secret.sh clear'*) ;;
  *) exec "$EXUVIA_HOME/tests/mocks/ssh-linux" "$@" ;;
esac
[[ $PPID == "$MOCK_CONTROLLER_PID" ]] || exit 1
kill -KILL "$MOCK_CONTROLLER_PID"
MOCK
chmod +x "$temp/unacknowledged"
for operation in type clear; do
  new_form linux "interrupted-$operation"
  args=(--name fixture.password)
  if [[ "$operation" == clear ]]; then
    enter_field ControlA
    args=()
  fi
  rc=0
  EXUVIA_SSH_BIN="$temp/unacknowledged" /bin/zsh -c 'export MOCK_CONTROLLER_PID=$$; exec "$@"' test \
    "$EXUVIA_HOME/bin/exuvia" secret "$operation" "${args[@]}" "${field_args[@]}" --element-id ControlA >/dev/null || rc=$?
  [[ $rc == 137 ]]
  jq -e --arg op "$operation" '.credentials | (.uses[-1].field | test("^[0-9a-f]{64}$")) and
       (if $op == "type" then .status == "entering" else .status == "clearing" and .field == .uses[-1].field end)' "$record" >/dev/null
  expect_exit 2 exuvia exec --run-id "$id" -- /usr/bin/true
  expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Interrupted
  jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$record" >/dev/null
  [[ ! -e "$state/active/linux" ]]
  expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Retry
done

# An interrupted or timed-out recovery cannot retain a populated guest.
# Each individual macOS helper would fit in two seconds. The pair must
# share one budget. Linux and Windows stall inside the final SSH command.
cat > "$temp/slow-copy" <<'MOCK'
#!/bin/zsh
[[ $1 != --check ]] || exit 0
/bin/sleep 0.9
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
cat > "$temp/slow-command" <<'MOCK'
#!/bin/zsh
set -eu
[[ $1 != --check ]] || exit 0
case "$*" in
  *'/bin/chmod 700 /tmp/exuvia-type-secret.zsh'*) delay=1.4 ;;
  *'type-secret.sh clear'*|*'-EncodedCommand'*) delay=4 ;;
  *) exec "$original_ssh" "$@" ;;
esac
# Let teardown's independent requests through immediately.
if [[ ! -e "$bank/started" ]]; then
  print -r -- $$ > "$bank/started"
  /bin/sleep "$delay"
  touch "$bank/returned"
fi
exec "$original_ssh" "$@"
MOCK
chmod +x "$temp/slow-copy" "$temp/slow-command"
# Let macOS check both new executables before starting the deadline test.
"$temp/slow-copy" --check
"$temp/slow-command" --check
for platform in macos linux windows; do
  new_form "$platform" "stalled-clear-$platform"
  enter_field ControlA
  export bank="$temp/$platform"
  mkdir "$bank"
  original_ssh="$EXUVIA_SSH_BIN" EXUVIA_SSH_BIN="$temp/slow-command" EXUVIA_SCP_BIN="$temp/slow-copy" \
    EXUVIA_SSH_TIMEOUT_SECONDS=2 expect_exit 2 clear_field ControlA
  [[ -s "$bank/started" && ! -e "$bank/returned" ]]
  if kill -0 "$(<"$bank/started")" 2>/dev/null; then
    print -ru2 -- "Leaked a stalled $platform clear process"
    exit 1
  fi
  assert_unsafe_deletion
done
print -r -- 'PASS: secure field binding, multiple entries, bounded clearing and unsafe deletion'
