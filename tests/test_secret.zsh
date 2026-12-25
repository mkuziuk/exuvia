#!/bin/zsh
# Synthetic entries only. Exercise the field binding across controller invocations.
set -euo pipefail
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-secret.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_TARGETS_FILE="$MACLAB_HOME/config/targets.local.json"

new_form() {
  platform=$1
  id=$(new_run_for "$platform" "$2")
  record=$(state_path "$id")
  result=$(result_for "$id")
  case "$platform" in
    macos) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" ;;
    linux) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" ;;
    windows) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" ;;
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
  jq -e '.secret_bearing and .secret_cleanup == "unsafe" and .status == "deleted"' "$record" >/dev/null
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
jq -e '.secret_bearing and .secret_cleanup == "unsafe" and .status == "deleted"
  and .outcome == "BLOCKED" and .secure_snapshot_sha256 == 42' "$record" >/dev/null
[[ ! -e "$state/active/$platform" ]]
expect_exit 1 exuvia report --run-id "$id" --status PASS --summary Unsafe
[[ ! -s "$mock_root/security-args" && ! -s "$mock_root/ssh-commands" ]]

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
jq -e '(.secret_uses | length) == 3 and (.secret_pending_fields | length) == 2 and
       all(.secret_pending_fields[]; test("^[0-9a-f]{64}$"))' "$record" >/dev/null
expect_exit 1 grep -E 'ControlA|ControlB|form-id' "$record"
clear_field ControlA
jq -e '(.secret_pending_fields | length) == 1 and .secret_cleanup != "safe" and
       .secret_field_cleared_at == null' "$record" >/dev/null
clear_field ControlB
jq -e '.secret_pending_fields == [] and .secret_cleanup == "safe" and .secret_field_cleared_at' "$record" >/dev/null
exuvia down --run-id "$id" >/dev/null

# A shell run has no way to identify all previously populated fields.
# Never reset that history to an empty form or trust a legacy safe flag.
new_form linux upgraded
enter_field ControlA
jq 'del(.secret_pending_fields)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
: > "$mock_root/security-args"
expect_exit 2 enter_field ControlB
[[ ! -s "$mock_root/security-args" ]]
jq '.secret_cleanup="safe"' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
exuvia cleanup --run-id "$id" >/dev/null

# SSH accepted the input, but the operation may still be pending in the
# guest after the timeout. A clear would race it and cannot prove safety.
new_form linux lost-delivery
cat > "$temp/lost-delivery" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'type-secret.sh type '* ]]; then
  /bin/cat >/dev/null
  touch "$MOCK_MACLAB_ROOT/input-received"
  exec /bin/sleep 5
fi
exec "$MACLAB_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/lost-delivery"
MACLAB_SSH_TIMEOUT_SECONDS=1 MACLAB_SSH_BIN="$temp/lost-delivery" expect_exit 2 enter_field ControlA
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
  *) exec "$MACLAB_HOME/tests/mocks/ssh-linux" "$@" ;;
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
  MACLAB_SSH_BIN="$temp/unacknowledged" /bin/zsh -c 'export MOCK_CONTROLLER_PID=$$; exec "$@"' test \
    "$MACLAB_HOME/bin/exuvia" secret "$operation" "${args[@]}" "${field_args[@]}" --element-id ControlA >/dev/null || rc=$?
  [[ $rc == 137 ]]
  jq -e '.secret_bearing and .secret_cleanup == "unconfirmed"' "$record" >/dev/null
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
exec "$MACLAB_HOME/tests/mocks/scp-recording" "$@"
MOCK
cat > "$temp/slow-command" <<'MOCK'
#!/bin/zsh
set -eu
[[ $1 != --check ]] || exit 0
case "$*" in
  *'/bin/chmod 700 /tmp/maclab-type-secret.zsh'*) delay=1.4 ;;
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
  original_ssh="$MACLAB_SSH_BIN" MACLAB_SSH_BIN="$temp/slow-command" MACLAB_SCP_BIN="$temp/slow-copy" \
    MACLAB_SSH_TIMEOUT_SECONDS=2 expect_exit 2 clear_field ControlA
  [[ -s "$bank/started" && ! -e "$bank/returned" ]]
  if kill -0 "$(<"$bank/started")" 2>/dev/null; then
    print -ru2 -- "Leaked a stalled $platform clear process"
    exit 1
  fi
  assert_unsafe_deletion
done
print -r -- 'PASS: secure field binding, multiple entries, bounded clearing and unsafe deletion'
