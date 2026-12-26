#!/bin/zsh
export EXUVIA_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-unit.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
mock_root="$temp/mock"
state="$temp/state"
results="$temp/results"
config="$temp/config"
repo="$temp/repo"
mkdir -p "$mock_root" "$state" "$results" "$config" "$repo"
print -r -- exuvia-tahoe-v1 > "$mock_root/vms"
print -r -- test-key > "$config/id_ed25519"
print -r -- test-key-pub > "$config/id_ed25519.pub"
source "$EXUVIA_HOME/config/pins.zsh"
export MOCK_PEEKABOO_VERSION="$EXUVIA_PEEKABOO_VERSION"
/usr/bin/jq -n --arg name "$EXUVIA_TEMPLATE_NAME" --arg tart "$EXUVIA_TART_VERSION" \
  --arg source "$EXUVIA_TAHOE_SOURCE" --arg version "$MOCK_PEEKABOO_VERSION" \
  --arg team "$EXUVIA_PEEKABOO_TEAM_ID" \
  '{template:$name,source:$source,tart_version:$tart,peekaboo_version:$version,
    peekaboo_team_id:$team,vision_proof:"passed"}' > "$state/template-manifest.json"

git -C "$repo" init -q
git -C "$repo" config user.email exuvia@example.invalid
git -C "$repo" config user.name exuvia
touch "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -qm initial

export MOCK_EXUVIA_ROOT="$mock_root"
export EXUVIA_STATE_DIR="$state"
export EXUVIA_RESULTS_DIR="$results"
export EXUVIA_CONFIG_DIR="$config"
export EXUVIA_SSH_KEY="$config/id_ed25519"
export EXUVIA_KNOWN_HOSTS="$config/known_hosts"
export EXUVIA_TART_BIN="$EXUVIA_HOME/tests/mocks/tart-platform"
export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh"
export EXUVIA_SCP_BIN="$EXUVIA_HOME/tests/mocks/scp-recording"
export EXUVIA_LAUNCHCTL_BIN="$EXUVIA_HOME/tests/mocks/launchctl"
export EXUVIA_SECURITY_BIN="$EXUVIA_HOME/tests/mocks/security"
export EXUVIA_VM_TIMEOUT_SECONDS=1
export EXUVIA_SSH_TIMEOUT_SECONDS=1
export EXUVIA_BRIDGE_TIMEOUT_SECONDS=1

exuvia() {
  "$EXUVIA_HOME/bin/exuvia" "$@"
}

new_run() {
  exuvia new-run --repo "$repo" | /usr/bin/sed -n 's/^RUN_ID=//p'
}

expect_exit() {
  local expected=$1
  shift
  set +e
  "$@" >/dev/null 2>&1
  local actual=$?
  set -e
  [[ "$actual" == "$expected" ]] || { print -u2 -r -- "expected exit $expected, got $actual: $*"; exit 1; }
}

# A new user can run the checkout without a separately installed Codex skill.
mkdir -p "$temp/empty-home"
HOME="$temp/empty-home" exuvia doctor >/dev/null
[[ ! -e "$temp/empty-home/.agents/skills/exuvia" ]]
# --host-only is the documented preflight and is usually chained with &&, so a
# passing check must exit 0 rather than inheriting a trailing conditional.
MOCK_TART_FAIL_LIST=1 exuvia doctor --host-only >/dev/null

sentinel='-exuvia snow-雪 spaces "quotes" $dollars \\n \\path'
export MOCK_EXUVIA_VALUE="$sentinel"
[[ "$(exuvia secret check --repo "$repo" --name fixture.password)" == PRESENT ]]
expect_exit 2 env MOCK_SECURITY_FAIL=1 "$EXUVIA_HOME/bin/exuvia" secret check --repo "$repo" --name fixture.password
expect_exit 2 exuvia secret set --repo "$repo" --name fixture.password
/usr/bin/script -q /dev/null "$EXUVIA_HOME/bin/exuvia" secret set --repo "$repo" --name fixture.password >/dev/null
/usr/bin/perl -0ne '$last = $_; END { $last =~ s/\0\z//; exit($last eq "-w" ? 0 : 1) }' "$mock_root/security-args"
expect_exit 64 exuvia secret check --repo "$repo" --name 'bad/name'

/bin/rm -f "$mock_root"/peekaboo-*.args(N) "$mock_root/peekaboo-count"
print -r -- "$sentinel" | "$EXUVIA_HOME/libexec/type-secret.zsh" type \
  "$EXUVIA_HOME/tests/mocks/peekaboo" /tmp/bridge.sock 'Exuvia Fixture' snapshot-1 elem-secure 'Exuvia Fixture' 100,200
escaped_sentinel=${sentinel//\\/\\\\}
/usr/bin/perl -0ne '$last = $_; END { $last =~ s/\0\z//; print $last }' "$mock_root/peekaboo-3.args" > "$mock_root/helper-typed-value"
print -rn -- "$escaped_sentinel" > "$mock_root/helper-expected-value"
/usr/bin/cmp -s "$mock_root/helper-typed-value" "$mock_root/helper-expected-value"

# The focus click must raise the window; without this it lands on whatever is
# frontmost, which for an app owning an invisible helper window is not the field.
/usr/bin/tr '\0' '\n' < "$mock_root/peekaboo-1.args" | /usr/bin/grep -Fxq -- --foreground

# An erase that reports failure before the value is typed is not fatal: the field
# is expected empty at that point, and aborting there used to strand the run by
# reading downstream as a field that could not be cleared.
/bin/rm -f "$mock_root"/peekaboo-*.args(N) "$mock_root/peekaboo-count"
print -r -- "$sentinel" | env MOCK_PEEKABOO_FAIL_CLEAR=1 "$EXUVIA_HOME/libexec/type-secret.zsh" type \
  "$EXUVIA_HOME/tests/mocks/peekaboo" /tmp/bridge.sock 'Exuvia Fixture' snapshot-1 elem-secure 'Exuvia Fixture' 100,200
/usr/bin/perl -0ne '$last = $_; END { $last =~ s/\0\z//; print $last }' "$mock_root/peekaboo-3.args" > "$mock_root/helper-typed-value"
/usr/bin/cmp -s "$mock_root/helper-typed-value" "$mock_root/helper-expected-value"

# The same tolerance must not extend to the cleanup direction, where the field may
# hold a real value and a tolerated failure would leave it on screen.
expect_exit 12 env MOCK_PEEKABOO_FAIL_CLEAR=1 "$EXUVIA_HOME/libexec/type-secret.zsh" clear \
  "$EXUVIA_HOME/tests/mocks/peekaboo" /tmp/bridge.sock 'Exuvia Fixture' snapshot-1 elem-secure 'Exuvia Fixture' 100,200

# A field that cannot be focused must stop the run before the secret is read, so
# the value is never typed into whatever else holds the caret.
/bin/rm -f "$mock_root"/peekaboo-*.args(N) "$mock_root/peekaboo-count"
expect_exit 10 env MOCK_PEEKABOO_FAIL_CLICK=1 "$EXUVIA_HOME/libexec/type-secret.zsh" type \
  "$EXUVIA_HOME/tests/mocks/peekaboo" /tmp/bridge.sock 'Exuvia Fixture' snapshot-1 elem-secure 'Exuvia Fixture' 100,200
[[ "$(<"$mock_root/peekaboo-count")" == 1 ]]

run_id=$(new_run)
result_dir=$(/usr/bin/jq -r .result_dir "$state/runs/$run_id/state.json")
[[ "$(/usr/bin/stat -f '%Lp' "$result_dir")" == 700 ]]
[[ -f "$result_dir/timeline.md" ]]
/usr/bin/grep -Fq '## 1. Run created' "$result_dir/timeline.md"
# An invalid manifest or a failed, incomplete or ambiguous inventory cannot
# authorize a clone. Each retry must take a fresh observation.
: > "$mock_root/tart-commands"
mv "$state/template-manifest.json" "$temp/verified"
/usr/bin/jq '.vision_proof = "pending"' "$temp/verified" > "$state/template-manifest.json"
expect_exit 2 exuvia up --run-id "$run_id"
mv "$temp/verified" "$state/template-manifest.json"
MOCK_TART_FAIL_LIST=1 expect_exit 2 exuvia up --run-id "$run_id"
MOCK_TART_INVALID_JSON=1 expect_exit 2 exuvia up --run-id "$run_id"
: > "$mock_root/vms"
expect_exit 2 exuvia up --run-id "$run_id"
print -rl -- exuvia-tahoe-v1 unrelated unrelated > "$mock_root/vms"
expect_exit 2 exuvia up --run-id "$run_id"
expect_exit 1 /usr/bin/grep -q '^clone ' "$mock_root/tart-commands"
print -r -- exuvia-tahoe-v1 > "$mock_root/vms"
: > "$mock_root/tart-commands"
: > "$mock_root/ssh-commands"
exuvia up --run-id "$run_id" >/dev/null
[[ $(/usr/bin/grep -c '^list --source local --format json$' "$mock_root/tart-commands") == 1 ]]
# A standalone doctor still checks the template when this run's clone exists.
[[ $(exuvia doctor --run-id "$run_id") == *$'\nTEMPLATE=exuvia-tahoe-v1' ]]
/usr/bin/jq -e --arg version "$MOCK_PEEKABOO_VERSION" \
  '.session.guest | .guest_version == "26.0" and .architecture == "arm64" and .ui_driver_version == $version' \
  "$state/runs/$run_id/state.json" >/dev/null
[[ $(/usr/bin/grep -Ec 'sw_vers|uname' "$mock_root/ssh-commands") == 1 ]]
(( $(/usr/bin/wc -l < "$mock_root/ssh-commands") == 3 ))
[[ $(/usr/bin/head -1 "$result_dir/guest-sw-vers.txt") == 'ProductName: macOS' ]]
expect_exit 124 env MOCK_SSH_SLEEP=2 "$EXUVIA_HOME/bin/exuvia" ui --run-id "$run_id" --timeout 1 -- bridge status --json
exuvia ui --run-id "$run_id" -- bridge status --json >/dev/null

locked_id=$(new_run)
expect_exit 2 exuvia up --run-id "$locked_id"

artifact="$temp/Exuvia-Fixture.zip"
print -r -- fixture > "$artifact"
expect_exit 2 env EXUVIA_SCP_BIN=/usr/bin/false "$EXUVIA_HOME/bin/exuvia" install --run-id "$run_id" --artifact "$artifact"
expect_exit 1 /usr/bin/grep -Fq 'install-artifact.zsh' "$mock_root/ssh-commands"
: > "$mock_root/scp-commands"
exuvia install --run-id "$run_id" --artifact "$artifact" --app-name 'Exuvia Fixture' >/dev/null
[[ $(wc -l < "$mock_root/scp-commands") -eq 1 ]]
[[ $(<"$mock_root/scp-commands") == *"/artifact.zip $EXUVIA_HOME/libexec/install-artifact.zsh "*":/tmp/exuvia-artifacts/"* ]]
[[ $(/usr/bin/grep -Ec '/bin/zsh /tmp/exuvia-artifacts/[a-f0-9]+/install-artifact\.zsh ' "$mock_root/ssh-commands") == 1 ]]
print -r -- mock-png > "$result_dir/evidence/state-changed.png"
print -r -- '{}' > "$result_dir/evidence/state-changed.json"
timeline=$(exuvia timeline add --run-id "$run_id" \
  --title 'Fixture state changed' \
  --description 'Activated the fixture control and visually confirmed the changed state.' \
  --status PASS_WITH_RETRY \
  --screenshot evidence/state-changed.png \
  --accessibility evidence/state-changed.json)
[[ "$timeline" == "$result_dir/timeline.md" ]]
expect_exit 64 exuvia timeline add --run-id "$run_id" --title invalid --description invalid --status PASS --screenshot ../outside.png
exuvia collect --run-id "$run_id" --app 'Exuvia Fixture' >/dev/null
[[ -f "$result_dir/logs/app-unified.log" ]]
[[ -f "$result_dir/logs/recent-crashes.txt" ]]
: > "$mock_root/tart-commands"
exuvia down --run-id "$run_id" >/dev/null
[[ $(/usr/bin/awk '{print $1}' "$mock_root/tart-commands") == $'list\nstop\nlist\ndelete\nlist' ]]

request="$temp/request.md"
details="$temp/details.md"
print -r -- '# Verify fixture state change' > "$request"
print -r -- '- PASS_WITH_RETRY: injected first locator attempt failed; fresh evidence succeeded.' > "$details"
report=$(exuvia report --run-id "$run_id" --status PASS_WITH_RETRY --summary 'Mock functional gate completed.' --request-file "$request" --details-file "$details")
[[ -f "$report" ]]
/usr/bin/grep -Fq '# Exuvia report: PASS_WITH_RETRY' "$report"
/usr/bin/grep -Fq 'Cleanup: `deleted`' "$report"
/usr/bin/grep -Fq '[Action timeline](timeline.md)' "$report"
/usr/bin/grep -Fq 'Fixture state changed' "$result_dir/timeline.md"
/usr/bin/grep -Fq '![Fixture state changed](./evidence/state-changed.png)' "$result_dir/timeline.md"
/usr/bin/grep -Fq '[Accessibility snapshot](./evidence/state-changed.json)' "$result_dir/timeline.md"
/usr/bin/grep -Fq '## 6. VM deleted' "$result_dir/timeline.md"
/bin/cp "$report" "$temp/first-report.md"
exuvia report --run-id "$run_id" --status PASS_WITH_RETRY --summary 'Mock functional gate completed.' \
  --request-file "$result_dir/executed-request.md" --details-file "$details" >/dev/null
/usr/bin/cmp "$temp/first-report.md" "$report"

secret_id=$(new_run)
secret_result=$(/usr/bin/jq -r .result_dir "$state/runs/$secret_id/state.json")
exuvia up --run-id "$secret_id" >/dev/null
exuvia ui --run-id "$secret_id" -- see --app 'Exuvia Fixture' --json --path /tmp/login-form.png > "$secret_result/evidence/login-form.json"
print -r -- '{malformed' > "$secret_result/evidence/malformed.json"

type_base=(secret type --run-id "$secret_id" --name fixture.password --app 'Exuvia Fixture')
type_args=("${type_base[@]}" --snapshot evidence/login-form.json --element-id elem-secure)
/bin/rm -f "$mock_root/security-args"
expect_exit 2 exuvia "${type_base[@]}" --snapshot evidence/login-form.json --element-id elem-plain
expect_exit 2 exuvia "${type_base[@]}" --snapshot evidence/login-form.json --element-id elem-disabled
expect_exit 2 exuvia "${type_base[@]}" --snapshot evidence/malformed.json --element-id elem-secure
expect_exit 64 exuvia "${type_base[@]}" --snapshot ../outside.json --element-id elem-secure
# A second match with a different role makes the ID ambiguous.
jq '.data.ui_elements[1].id = "elem-secure"' "$secret_result/evidence/login-form.json" > "$secret_result/evidence/ambiguous.json"
expect_exit 2 exuvia "${type_base[@]}" --snapshot evidence/ambiguous.json --element-id elem-secure
# A missing video flag cannot authorize entry with recording data still present.
mkdir "$secret_result/.video"
expect_exit 2 exuvia "${type_args[@]}"
rmdir "$secret_result/.video"
# A conflicting platform reservation would prevent emergency teardown.
owner="$state/active/macos/owner"
mv "$owner" "$owner.saved"
print -r -- run:another-owner > "$owner"
expect_exit 2 exuvia "${type_args[@]}"
mv "$owner.saved" "$owner"
[[ ! -e "$mock_root/security-args" ]]

MOCK_SECURITY_FAIL=1 expect_exit 2 exuvia "${type_args[@]}"
MOCK_EXUVIA_VALUE=$'line one\nline two' expect_exit 2 exuvia "${type_args[@]}"
oversized=$(/usr/bin/perl -e 'print "x" x 4097')
MOCK_EXUVIA_VALUE="$oversized" expect_exit 2 exuvia "${type_args[@]}"
# Even a valid-looking value on stdout cannot be used if the lookup failed.
cat > "$temp/failed-security" <<'MOCK'
#!/bin/zsh
print -r -- "$MOCK_EXUVIA_VALUE"
print -ru2 -- "$MOCK_EXUVIA_VALUE"
exit 1
MOCK
chmod +x "$temp/failed-security"
rc=0
output=$(EXUVIA_SECURITY_BIN="$temp/failed-security" exuvia "${type_args[@]}" 2>&1) || rc=$?
[[ $rc == 2 && "$output" != *"$sentinel"* && ! -e "$mock_root/secret-stdin" ]]
jq -e '.credentials == {status:"unused"}' "$state/runs/$secret_id/state.json" >/dev/null

# Pause a mock transport at delivery. The omission policy and purge must
# already be in force. An interrupt without confirmation requires deletion.
mkdir -p "$secret_result/logs" "$secret_result/crashes"
touch "$secret_result/logs/app-unified.log" "$secret_result/logs/processes.txt" "$secret_result/crashes/fixture"
cat > "$temp/secret-ssh" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'exuvia-type-secret.zsh type '* ]]; then
  if [[ ${MOCK_SECRET_TYPE_FAIL:-0} == 1 ]]; then
    IFS= read -r line
    print -r -- "$line"
    print -ru2 -- "$line"
    exit 70
  fi
  jq -e '.credentials.status == "entering" and .credentials.uses[0].alias == "fixture.password"' "$record" >/dev/null
  [[ ! -e "$result/logs/app-unified.log" && ! -e "$result/logs/processes.txt" && ! -e "$result/crashes/fixture" ]]
  /bin/cat >/dev/null
  touch "$MOCK_EXUVIA_ROOT/entered"
  exec /bin/sleep 10
fi
exec "$original_ssh" "$@"
MOCK
chmod +x "$temp/secret-ssh"
env record="$state/runs/$secret_id/state.json" result="$secret_result" original_ssh="$EXUVIA_SSH_BIN" \
  EXUVIA_SSH_BIN="$temp/secret-ssh" "$EXUVIA_HOME/bin/exuvia" "${type_args[@]}" >/dev/null 2>&1 &
controller=$!
for attempt in {1..250}; do
  [[ ! -e "$mock_root/entered" ]] || break
  /bin/sleep 0.02
done
[[ -e "$mock_root/entered" ]]
expect_exit 2 exuvia collect --run-id "$secret_id"
kill -TERM "$controller"
rc=0
wait "$controller" || rc=$?
[[ $rc == 143 && ! -s "$mock_root/secret-clear-argv" ]]
jq -e '.credentials.status == "unsafe" and .status == "deleted"' "$state/runs/$secret_id/state.json" >/dev/null

next_secret_run() {
  secret_id=$(new_run)
  secret_result=$(jq -r .result_dir "$state/runs/$secret_id/state.json")
  exuvia up --run-id "$secret_id" >/dev/null
  exuvia ui --run-id "$secret_id" -- see --app 'Exuvia Fixture' --json --path /tmp/login-form.png > "$secret_result/evidence/login-form.json"
  type_args=(secret type --run-id "$secret_id" --name fixture.password --app 'Exuvia Fixture'
    --snapshot evidence/login-form.json --element-id elem-secure)
}

# Suppress both streams even if a failed guest helper echoes its input.
next_secret_run
rc=0
output=$(original_ssh="$EXUVIA_SSH_BIN" EXUVIA_SSH_BIN="$temp/secret-ssh" MOCK_SECRET_TYPE_FAIL=1 \
  exuvia "${type_args[@]}" 2>&1) || rc=$?
[[ $rc == 2 && "$output" != *"$sentinel"* && ! -s "$mock_root/secret-clear-argv" ]]
jq -e '.credentials.status == "unsafe" and .credentials.reason and .status == "deleted"' "$state/runs/$secret_id/state.json" >/dev/null

next_secret_run
secret_output=$(exuvia "${type_args[@]}")
[[ "$secret_output" == PASS ]]
print -r -- "$sentinel" > "$mock_root/expected-secret-stdin"
/usr/bin/cmp -s "$mock_root/expected-secret-stdin" "$mock_root/secret-stdin"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/secret-argv"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/security-args"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/ssh-commands"
jq -e '.credentials.status == "pending" and .credentials.uses[0].alias == "fixture.password"' "$state/runs/$secret_id/state.json" >/dev/null
expect_exit 1 /usr/bin/grep -R -Fq -- "$sentinel" "$secret_result"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$state/runs/$secret_id/state.json"

[[ "$(exuvia secret clear --run-id "$secret_id" --app 'Exuvia Fixture' --snapshot evidence/login-form.json --element-id elem-secure)" == PASS ]]
[[ "$(/usr/bin/jq -r .credentials.status "$state/runs/$secret_id/state.json")" == cleared ]]
: > "$mock_root/ssh-commands"
exuvia collect --run-id "$secret_id" --app 'Exuvia Fixture' >/dev/null
expect_exit 1 /usr/bin/grep -Eq '/usr/bin/log show|DiagnosticReports|/bin/ps auxww' "$mock_root/ssh-commands"
/usr/bin/grep -Fq '/bin/ps -axo user,pid,ppid,stat,comm' "$mock_root/ssh-commands"
[[ -f "$secret_result/logs/sensitive-evidence-skipped.txt" ]]
[[ ! -e "$secret_result/logs/app-unified.log" ]]
[[ ! -e "$secret_result/logs/recent-crashes.txt" ]]
[[ ! -e "$secret_result/crashes/diagnostic-reports.tar.gz" ]]
exuvia down --run-id "$secret_id" >/dev/null
secret_report=$(exuvia report --run-id "$secret_id" --status PASS --summary 'Mock authorized authentication completed.')
/usr/bin/grep -Fq 'Secret-bearing: `true`' "$secret_report"
/usr/bin/grep -Fq 'Keychain aliases: `fixture.password` (values omitted)' "$secret_report"
/usr/bin/grep -Fq 'Entered an explicitly authorized Keychain credential into a verified secure field; value omitted.' "$secret_result/timeline.md"
expect_exit 1 /usr/bin/grep -R -Fq -- "$sentinel" "$secret_result"

unsafe_id=$(new_run)
unsafe_result=$(/usr/bin/jq -r .result_dir "$state/runs/$unsafe_id/state.json")
exuvia up --run-id "$unsafe_id" >/dev/null
exuvia ui --run-id "$unsafe_id" -- see --app 'Exuvia Fixture' --json --path /tmp/login-form.png > "$unsafe_result/evidence/login-form.json"
expect_exit 2 env MOCK_SECRET_TYPE_FAIL=1 MOCK_SECRET_CLEAR_FAIL=1 "$EXUVIA_HOME/bin/exuvia" secret type --run-id "$unsafe_id" --name fixture.password --app 'Exuvia Fixture' --snapshot evidence/login-form.json --element-id elem-secure
[[ "$(/usr/bin/jq -r .status "$state/runs/$unsafe_id/state.json")" == deleted ]]
expect_exit 1 /usr/bin/grep -Fxq "$(/usr/bin/jq -r .vm_name "$state/runs/$unsafe_id/state.json")" "$mock_root/vms"

boot_id=$(new_run)
expect_exit 2 env MOCK_TART_FAIL_IP=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$boot_id"
[[ "$(/usr/bin/jq -r .blocked_reason "$state/runs/$boot_id/state.json")" == *'receive an IP'* ]]

ssh_id=$(new_run)
expect_exit 2 env MOCK_SSH_FAIL=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$ssh_id"
[[ "$(/usr/bin/jq -r .blocked_reason "$state/runs/$ssh_id/state.json")" == *'SSH did not become ready'* ]]

bridge_id=$(new_run)
expect_exit 2 env MOCK_BRIDGE_FAIL=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$bridge_id"
[[ "$(/usr/bin/jq -r .blocked_reason "$state/runs/$bridge_id/state.json")" == *'app-owned Bridge'* ]]

drift_id=$(new_run)
expect_exit 2 env MOCK_PEEKABOO_VERSION=0.0.0 "$EXUVIA_HOME/bin/exuvia" up --run-id "$drift_id"
jq -e '.status == "deleted" and (.blocked_reason | contains("app-owned Bridge"))' \
  "$state/runs/$drift_id/state.json" >/dev/null

cpu_id=$(new_run)
: > "$mock_root/ssh-commands"
expect_exit 2 env MOCK_MACOS_ARCHITECTURE=x86_64 "$EXUVIA_HOME/bin/exuvia" up --run-id "$cpu_id"
jq -e '.status == "deleted" and (.blocked_reason | contains("ARM64"))' "$state/runs/$cpu_id/state.json" >/dev/null
expect_exit 1 /usr/bin/grep -q 'bridge status' "$mock_root/ssh-commands"

permission_id=$(new_run)
expect_exit 2 env MOCK_DUPLICATE_PERMISSION=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$permission_id"
jq -e '.status == "deleted" and (.blocked_reason | contains("Peekaboo permissions"))' \
  "$state/runs/$permission_id/state.json" >/dev/null
[[ ! -e "$state/active/macos" ]]

# The staging check must agree with the clone on the same captured grants.
source "$EXUVIA_HOME/libexec/template/tart.zsh"
grants="$result_dir/peekaboo-permissions-ready.json"
tart_macos_permissions "$grants"
unproved=$(jq -er .result_dir "$state/runs/$permission_id/state.json")
expect_exit 1 tart_macos_permissions "$unproved/peekaboo-permissions-ready.json"
for change in '.success=false' '.data.permissions[1].isGranted=false' '.data.permissions[0].name="Other"'; do
  jq "$change" "$grants" > "$temp/denied"
  expect_exit 1 tart_macos_permissions "$temp/denied"
done

print -r -- '{"success":true,"data":{"bundle_id":"com.apple.TextEdit"}}' > "$temp/textedit-launch.json"
print -r -- '{"success":true,"data":{"success":true,"typedText":"EXUVIA-VM-42"}}' > "$temp/textedit-type.json"
print -r -- '{"success":true,"data":{"success":true,"application_name":"TextEdit","capture_mode":"window","is_dialog":false,
  "window_title":"Untitled","ui_elements":[{"role":"textField","identifier":"First Text View","label":"EXUVIA-VM-42"}],
  "screenshot_raw":"/tmp/exuvia-template-textedit.png","snapshot_id":"fixture"}}' > "$temp/textedit-see.json"
tart_macos_textedit "$temp"
for step in launch type see; do
  cp "$temp/textedit-$step.json" "$temp/intact"
  jq '.success=false' "$temp/intact" > "$temp/textedit-$step.json"
  expect_exit 1 tart_macos_textedit "$temp"
  mv "$temp/intact" "$temp/textedit-$step.json"
done
mkdir "$temp/misplaced"
cat "$temp"/textedit-{launch,type}.json > "$temp/misplaced/textedit-launch.json"
: > "$temp/misplaced/textedit-type.json"
cp "$temp/textedit-see.json" "$temp/misplaced/"
expect_exit 1 tart_macos_textedit "$temp/misplaced"
cp "$temp/textedit-see.json" "$temp/intact"
for change in '.data.is_dialog=true' '.data.window_title="Other"' '.data.ui_elements=[]' \
  '.data.ui_elements[0].label="draft EXUVIA-VM-42"' '.data.ui_elements += .data.ui_elements'; do
  jq "$change" "$temp/intact" > "$temp/textedit-see.json"
  expect_exit 1 tart_macos_textedit "$temp"
done

print -r -- personal-vm >> "$mock_root/vms"
cleanup_id=$(new_run)
exuvia cleanup --run-id "$cleanup_id" >/dev/null
/usr/bin/grep -Fxq personal-vm "$mock_root/vms"

print -r -- 'PASS: Exuvia lifecycle, secrets, leak controls, timeline, report, retry status, failure classification, and cleanup safety'
