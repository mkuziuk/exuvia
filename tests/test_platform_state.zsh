#!/bin/zsh
unset MACLAB_TARGETS_FILE
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-platform-state.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# No authentication fields or query data in run state, paths or reports.
git -C "$repo" remote add origin 'https://redact-me:demo@example.invalid/team/app.git?token=redact-me#redact-me'
new_run_for linux https-origin >/dev/null
exuvia report --run-id https-origin --status SKIPPED --summary 'Metadata only' >/dev/null
jq -e '.origin == "https://example.invalid/team/app.git" and .repo_slug == "team-app"' \
  "$(state_path https-origin)" >/dev/null
if grep -R -Fq 'redact-me' "$(state_path https-origin)" "$(result_for https-origin)"; then
  print -ru2 'Remote authentication material leaked into run metadata'
  exit 1
fi
git -C "$repo" remote set-url origin 'git@example.invalid:team/app.git'
new_run_for linux ssh-origin >/dev/null
scope=$(print -rn -- 'example.invalid/team/app' | /usr/bin/shasum -a 256 | cut -c1-24)
jq -e --arg scope "$scope" '.origin == "ssh://example.invalid/team/app.git" and
  .repo_slug == "team-app" and .secret_scope == $scope' \
  "$(state_path ssh-origin)" >/dev/null
git -C "$repo" remote set-url origin 'https://other:redact-me@example.invalid/team/app.git'
new_run_for linux https-auth >/dev/null
[[ $(jq -r .secret_scope "$(state_path https-auth)") == "$scope" ]]
git -C "$repo" remote remove origin

# macOS remains the exact compatibility default.
exuvia new-run --repo "$repo" --run-id default-platform >/dev/null
default_state=$(state_path default-platform)
[[ $(/usr/bin/jq -r .platform "$default_state") == macos ]]
[[ $(/usr/bin/jq -r .identity_schema "$default_state") == 2 ]]
[[ $(/usr/bin/jq -r .hypervisor "$default_state") == tart ]]
[[ $(/usr/bin/jq -r .vm_name "$default_state") == maclab2-run-macos-default-platform ]]
[[ $(/usr/bin/jq -r .launch_label "$default_state") == com.maclab.run.macos.default-platform ]]
jq -e '.dirty == false and (.revision | endswith("-dirty") | not) and .runner_lease_seconds == 900' "$default_state" >/dev/null
[[ $(<"$(result_for default-platform)/git-head.txt") == $(git -C "$repo" rev-parse HEAD) ]]
[[ $(jq -r .revision "$default_state") == $(git -C "$repo" rev-parse --short=12 HEAD) ]]

# Linked worktrees without a remote share the original checkout's Keychain
# scope. Result directories still identify the individual checkout.
git -C "$repo" worktree add -q --detach "$temp/linked"
exuvia new-run --repo "$temp/linked" --run-id linked >/dev/null
scope=$(print -rn -- "${repo:A}/.git" | /usr/bin/shasum -a 256 | cut -c1-24)
[[ $(jq -r .secret_scope "$default_state") == "$scope" ]]
[[ $(jq -r .secret_scope "$(state_path linked)") == "$scope" ]]
[[ $(jq -r .repo_slug "$(state_path linked)") != $(jq -r .repo_slug "$default_state") ]]

# A report alone cannot certify a guest that has never been deleted.
expect_exit 2 exuvia report --run-id default-platform --status PASS --summary premature
jq -e '.status == "created" and .outcome == "BLOCKED"' "$default_state" >/dev/null
assert_file_contains "$(result_for default-platform)/report.md" '# Exuvia report: BLOCKED'

new_run_for linux linux-platform >/dev/null
linux_state=$(state_path linux-platform)
[[ $(/usr/bin/jq -r .platform "$linux_state") == linux ]]
[[ $(/usr/bin/jq -r .hypervisor "$linux_state") == tart ]]
[[ $(/usr/bin/jq -r .identity_schema "$linux_state") == 2 ]]
[[ $(/usr/bin/jq -r .vm_name "$linux_state") == maclab2-run-linux-linux-platform ]]
[[ $(/usr/bin/jq -r .launch_label "$linux_state") == com.maclab.run.linux.linux-platform ]]

new_run_for windows windows-platform >/dev/null
windows_state=$(state_path windows-platform)
[[ $(/usr/bin/jq -r .platform "$windows_state") == windows ]]
[[ $(/usr/bin/jq -r .hypervisor "$windows_state") == fusion ]]
[[ $(/usr/bin/jq -r .identity_schema "$windows_state") == 2 ]]
[[ $(/usr/bin/jq -r .vm_name "$windows_state") == maclab-run-windows-windows-platform ]]
[[ $(/usr/bin/jq -r .launch_label "$windows_state") == '' ]]
[[ $(/usr/bin/jq -r .vmx_path "$windows_state") == "${state:A}/vms/windows/windows-platform/maclab-run-windows-windows-platform.vmx" ]]
[[ $(/usr/bin/jq -r .template_vmx "$windows_state") == "${MACLAB_WINDOWS_TEMPLATE_VMX:A}" ]]
[[ $(/usr/bin/jq -r .fusion_snapshot "$windows_state") == "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT" ]]

# Without test overrides, run state points at the pinned bootstrap-template
# location and snapshot rather than leaving the golden-template identity empty.
env -u MACLAB_WINDOWS_TEMPLATE_VMX -u MACLAB_WINDOWS_FUSION_SNAPSHOT \
  "$MACLAB_HOME/bin/exuvia" new-run --platform windows --repo "$repo" --run-id windows-default-template >/dev/null
windows_default_state=$(state_path windows-default-template)
[[ $(/usr/bin/jq -r .template_vmx "$windows_default_state") == "${state:A}/$MACLAB_WINDOWS_TEMPLATE_RELATIVE_VMX" ]]
[[ $(/usr/bin/jq -r .fusion_snapshot "$windows_default_state") == "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT" ]]

# Label derivation is injective: underscores are not rewritten into hyphens.
new_run_for linux label_underscore >/dev/null
new_run_for linux label-underscore >/dev/null
underscore_label=$(/usr/bin/jq -r .launch_label "$(state_path label_underscore)")
hyphen_label=$(/usr/bin/jq -r .launch_label "$(state_path label-underscore)")
[[ "$underscore_label" == com.maclab.run.linux.label_underscore ]]
[[ "$hyphen_label" == com.maclab.run.linux.label-underscore ]]
[[ "$underscore_label" != "$hyphen_label" ]]

# Schema-v2 identities are injective across platforms even for run IDs that
# previously produced the same Tart/Fusion destination, and cannot equal a
# protected template identity.
new_run_for macos linux-collision >/dev/null
new_run_for linux collision >/dev/null
new_run_for macos windows-collision-w >/dev/null
new_run_for windows collision-w >/dev/null
cross_platform_vms=(
  "$(/usr/bin/jq -r .vm_name "$(state_path linux-collision)")"
  "$(/usr/bin/jq -r .vm_name "$(state_path collision)")"
  "$(/usr/bin/jq -r .vm_name "$(state_path windows-collision-w)")"
  "$(/usr/bin/jq -r .vm_name "$(state_path collision-w)")"
)
[[ ${#${(u)cross_platform_vms}} == 4 ]]
new_run_for macos tahoe-v1 >/dev/null
[[ $(/usr/bin/jq -r .vm_name "$(state_path tahoe-v1)") != "$MACLAB_TEMPLATE_NAME" ]]

for id in default-platform linux-platform windows-platform; do
  known_hosts=$(/usr/bin/jq -r .known_hosts "$(state_path "$id")")
  [[ "$known_hosts" == "$(result_for "$id")/known_hosts" ]]
  [[ -f "$known_hosts" ]]
  [[ $(/usr/bin/stat -f '%Lp' "$state/runs/$id") == 700 ]]
  [[ $(/usr/bin/stat -f '%Lp' "${known_hosts:h}") == 700 ]]
  [[ $(/usr/bin/stat -f '%Lp' "$known_hosts") == 600 ]]
done
[[ $(/usr/bin/jq -r .known_hosts "$default_state") != $(/usr/bin/jq -r .known_hosts "$linux_state") ]]
[[ $(/usr/bin/jq -r .known_hosts "$linux_state") != $(/usr/bin/jq -r .known_hosts "$windows_state") ]]
[[ ! -e "$MACLAB_KNOWN_HOSTS" ]]

# Enum validation happens before atomic run reservation or result creation.
expect_exit 64 exuvia new-run --platform solaris --repo "$repo" --run-id invalid-platform
[[ ! -e "$state/runs/invalid-platform" ]]
[[ -z "$(/usr/bin/find "$results" -type d -name invalid-platform -print -quit)" ]]

overlong_id=$(/usr/bin/perl -e 'print "x" x 129')
expect_exit 64 exuvia new-run --repo "$repo" --run-id "$overlong_id"
[[ ! -e "$state/runs/$overlong_id" ]]
for leading in .leading -leading _leading; do
  expect_exit 64 exuvia new-run --repo "$repo" --run-id "$leading"
  [[ ! -e "$state/runs/$leading" ]]
done
boundary_id=$(/usr/bin/perl -e 'print "b" x 128')
exuvia new-run --repo "$repo" --run-id "$boundary_id" >/dev/null
[[ -f "$(state_path "$boundary_id")" ]]
[[ $(/usr/bin/jq -r .run_id "$(state_path "$boundary_id")") == "$boundary_id" ]]

# A late reservation failure rolls back only the fresh run record and never
# consumes or removes a pre-existing destination result directory.
atomic_failure_id=failure-atomic
default_result=$(result_for default-platform)
atomic_failure_result="${default_result:h}/$atomic_failure_id"
mkdir "$atomic_failure_result"
print -r -- keep > "$atomic_failure_result/pre-existing"
expect_exit 64 exuvia new-run --repo "$repo" --run-id "$atomic_failure_id"
[[ ! -e "$state/runs/$atomic_failure_id" ]]
[[ -f "$atomic_failure_result/pre-existing" ]]

# Deliver TERM from the final Git evidence command during private staging.
# State must remain unpublished until the evidence is complete. An interrupted
# controller must roll back only its own directories and permit the ID to retry.
owned_failure_id=owned-result-rollback
owned_failure_result="${default_result:h}/$owned_failure_id"
mkdir "$temp/interrupt"
cat > "$temp/interrupt/git" <<'GIT'
#!/bin/zsh
set -eu
if [[ ${3:-} == diff && ${4:-} == --stat ]]; then
  [[ ! -e "$result" && -d "$reservation" && ! -e "$reservation/state.json" ]]
  if [[ ${race:-} == yes ]]; then
    mkdir -p "$result/logs"
    print -r -- keep > "$result/logs/foreign"
  fi
  touch "$marker"
  kill -TERM "$PPID"
  exit 0
fi
exec "$real_git" "$@"
GIT
chmod +x "$temp/interrupt/git"
expect_exit 143 env real_git="$(command -v git)" PATH="$temp/interrupt:$PATH" \
  result="$owned_failure_result" reservation="$state/runs/$owned_failure_id" \
  marker="$temp/interrupted" "$MACLAB_HOME/bin/exuvia" new-run \
  --repo "$repo" --run-id "$owned_failure_id"
[[ -f "$temp/interrupted" ]]
[[ ! -e "$state/runs/$owned_failure_id" ]]
[[ ! -e "$owned_failure_result" ]]
[[ $(new_run_for macos "$owned_failure_id") == "$owned_failure_id" ]]

# A destination that appears before publication belongs to somebody else.
foreign="${default_result:h}/late-result"
expect_exit 143 env real_git="$(command -v git)" PATH="$temp/interrupt:$PATH" \
  race=yes result="$foreign" reservation="$state/runs/late-result" \
  marker="$temp/interrupted" "$MACLAB_HOME/bin/exuvia" new-run --repo "$repo" --run-id late-result
[[ $(<"$foreign/logs/foreign") == keep && ! -e "$state/runs/late-result" ]]

# Persisted state is authoritative. Every run-scoped command must reject an
# attempt to select a second platform.
expect_exit 64 exuvia status --run-id linux-platform --platform macos
expect_exit 64 exuvia up --run-id linux-platform --platform macos
expect_exit 64 exuvia cleanup --run-id linux-platform --platform macos

# Existing records lacking platform/identity schema retain their historical
# identities and top-level lock, and remain recoverable through macOS cleanup.
legacy_id=legacy-state
exuvia new-run --repo "$repo" --run-id "$legacy_id" >/dev/null
legacy_file=$(state_path "$legacy_id")
legacy_tmp="$legacy_file.tmp"
/usr/bin/jq --arg id "$legacy_id" '
  del(.state_schema,.recovery_only,.platform,.identity_schema)
  | .status = "running"
  | .ready_at = .started_at
  | .vm_name = ("maclab-" + $id)
  | .launch_label = ("com.maclab.vm." + $id)
' "$legacy_file" > "$legacy_tmp"
/bin/mv "$legacy_tmp" "$legacy_file"
print -r -- "maclab-$legacy_id" >> "$mock_root/vms"
mkdir -p "$state/active"
print -r -- "$legacy_id" > "$state/active/owner"

blocked_by_legacy=blocked-by-legacy
new_run_for macos "$blocked_by_legacy" >/dev/null
: > "$mock_root/tart-commands"
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$blocked_by_legacy"
expect_exit 1 /usr/bin/grep -Fq -- "clone $MACLAB_TEMPLATE_NAME" "$mock_root/tart-commands"
[[ $(<"$state/active/owner") == "$legacy_id" ]]
exuvia cleanup --run-id "$legacy_id" >/dev/null
[[ $(/usr/bin/jq -r .status "$legacy_file") == deleted ]]
expect_exit 1 /usr/bin/grep -Fxq "maclab-$legacy_id" "$mock_root/vms"
assert_file_contains "$mock_root/tart-commands" "delete maclab-$legacy_id"
[[ ! -e "$state/active/owner" ]]
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia up --run-id "$blocked_by_legacy" >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia down --run-id "$blocked_by_legacy" >/dev/null

# A conflicting route or identity cannot be repaired by consulting the
# current target map. Reject it before probing either local hypervisor.
new_run_for linux invalid-route >/dev/null
route=$(state_path invalid-route)
cp "$route" "$temp/route"
for change in '.run_id = "someone-else"' '.hypervisor = "fusion"' '.execution_host = "elsewhere"' \
    '.platform = false' '.linux_x64 = "true"' '.launch_label += "-other"' '.vm_name += "-other"'; do
  jq "$change" "$temp/route" > "$route"
  : > "$mock_root/tart-commands"
  : > "$mock_root/vmcli-commands"
  expect_exit 2 exuvia up --run-id invalid-route
  expect_exit 2 exuvia cleanup --run-id invalid-route
  [[ ! -s "$mock_root/tart-commands" && ! -s "$mock_root/vmcli-commands" ]]
  [[ ! -e "$state/active/linux" ]]
done
cat "$temp/route" "$temp/route" > "$route"
expect_exit 2 exuvia up --run-id invalid-route
[[ ! -s "$mock_root/tart-commands" ]]
cp "$temp/route" "$route"

# Existing destination identity is a preflight conflict, never an implicit
# overwrite/delete. No clone is attempted and the foreign destination stays.
destination_id=destination-exists
new_run_for linux "$destination_id" >/dev/null
destination_vm=$(/usr/bin/jq -r .vm_name "$(state_path "$destination_id")")
print -r -- "$destination_vm" >> "$mock_root/vms"
: > "$mock_root/tart-commands"
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$destination_id"
for attempt in 1 2; do
  expect_exit 2 exuvia cleanup --run-id "$destination_id"
  [[ $(jq -r .status "$(state_path "$destination_id")") == created ]]
  /usr/bin/grep -Fxq "$destination_vm" "$mock_root/vms"
done
expect_exit 1 /usr/bin/grep -Fq -- "clone $MACLAB_LINUX_TEMPLATE_NAME $destination_vm" "$mock_root/tart-commands"
expect_exit 1 /usr/bin/grep -Fq -- "delete $destination_vm" "$mock_root/tart-commands"

# Concurrent reservation of one caller-supplied ID has exactly one winner.
duplicate=atomic-duplicate
set +e
exuvia new-run --platform linux --repo "$repo" --run-id "$duplicate" >"$temp/one.out" 2>"$temp/one.err" &
pid_one=$!
exuvia new-run --platform linux --repo "$repo" --run-id "$duplicate" >"$temp/two.out" 2>"$temp/two.err" &
pid_two=$!
wait "$pid_one"; one_status=$?
wait "$pid_two"; two_status=$?
set -e
(( (one_status == 0 && two_status == 64) || (one_status == 64 && two_status == 0) ))
/usr/bin/jq -e '.run_id == "atomic-duplicate" and .platform == "linux"' "$(state_path "$duplicate")" >/dev/null
[[ $(/usr/bin/wc -l < "$(result_for "$duplicate")/timeline.jsonl" | tr -d ' ') == 1 ]]

# One Git status snapshot supplies both the result label and saved evidence.
touch "$repo/untracked"
exuvia new-run --repo "$repo" --run-id dirty --lease-seconds 120 >/dev/null
jq -e '.dirty and (.revision | endswith("-dirty")) and .runner_lease_seconds == 120' "$(state_path dirty)" >/dev/null
assert_file_contains "$(result_for dirty)/git-status.txt" '?? untracked'
mkdir "$temp/no-repo"
exuvia new-run --repo "$temp/no-repo" --run-id no-git >/dev/null
jq -e '.dirty == false and .revision == "no-git"' "$(state_path no-git)" >/dev/null

print -r -- 'PASS: persisted platform state, legacy fallback, per-run known_hosts, and atomic run reservation'
