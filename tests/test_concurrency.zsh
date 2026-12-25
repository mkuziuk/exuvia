#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-concurrency.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# Read the whole inventory, even when the first row is a match. A failed
# producer, duplicate names or an ambiguous power state cannot prove absence.
(
  source "$MACLAB_HOME/libexec/template/tart.zsh"
  vm="$MACLAB_TEMPLATE_NAME"
  [[ $(tart_template_power "$MACLAB_TART_BIN" "$vm") == stopped ]]
  [[ $(MOCK_TART_RUNNING_VM="$vm" tart_template_power "$MACLAB_TART_BIN" "$vm") == running ]]
  [[ $(tart_template_power "$MACLAB_TART_BIN" "$vm-other") == absent ]]
  expect_exit 1 tart_template_wait_stopped "$MACLAB_TART_BIN" "$vm-other"
  tart_template_wait_stopped "$MACLAB_TART_BIN" "$vm-other" allow-absent
  mock_inventory() { print -r -- "$inventory_fixture"; return ${inventory_code:-0}; }
  for inventory_fixture in '' '[] []' '[{}]' '[{"Name":"x","Running":1}]' \
      '[{"Name":"x","Running":false},{"Name":"x","Running":true}]'; do
    expect_exit 2 tart_template_power mock_inventory "$vm"
  done
  inventory_fixture='[]' inventory_code=1 expect_exit 2 tart_template_power mock_inventory "$vm"
)

# Host bootstrap is the one globally serialized maintenance mutation.
mkdir -p "$state/setup"
print -r -- bootstrap-host:other > "$state/setup/owner"
expect_exit 2 "$MACLAB_HOME/bin/bootstrap-host"
[[ $(<"$state/setup/owner") == bootstrap-host:other ]]
/bin/rm "$state/setup/owner"
/bin/rmdir "$state/setup"

new_run_for macos concurrent-macos >/dev/null
new_run_for linux concurrent-linux >/dev/null
new_run_for linux concurrent-linux-two >/dev/null
new_run_for windows concurrent-windows >/dev/null
new_run_for windows concurrent-windows-two >/dev/null

# Real hypervisors are never invoked: these starts exercise only adapters and
# file-backed mocks. Different platform owners may coexist.
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia up --run-id concurrent-macos >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" exuvia up --run-id concurrent-linux >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" exuvia up --run-id concurrent-windows >/dev/null
[[ $(<"$state/active/macos/owner") == run:concurrent-macos ]]
[[ $(<"$state/active/linux/owner") == run:concurrent-linux ]]
[[ $(<"$state/active/windows/owner") == run:concurrent-windows ]]

# Re-entering the same running run cannot bypass platform serialization.
clone_count_reentry=$(/usr/bin/grep -c '^clone ' "$mock_root/tart-commands" || true)
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" \
  "$MACLAB_HOME/bin/exuvia" up --run-id concurrent-macos
[[ $(/usr/bin/grep -c '^clone ' "$mock_root/tart-commands" || true) == "$clone_count_reentry" ]]
[[ $(<"$state/active/macos/owner") == run:concurrent-macos ]]

# A second Linux run cannot clone or boot while the first owns Linux.
clone_count_before=$(/usr/bin/grep -c '^clone ' "$mock_root/tart-commands" || true)
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" \
  "$MACLAB_HOME/bin/exuvia" up --run-id concurrent-linux-two
clone_count_after=$(/usr/bin/grep -c '^clone ' "$mock_root/tart-commands" || true)
[[ "$clone_count_before" == "$clone_count_after" ]]
[[ $(<"$state/active/linux/owner") == run:concurrent-linux ]]

# A second Windows run cannot create even a partial Fusion clone while the
# first owns Windows; macOS and Linux owners remain untouched.
windows_clone_count_before=$(/usr/bin/grep -c ' Snapshot Clone ' "$mock_root/vmcli-commands" || true)
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" \
  "$MACLAB_HOME/bin/exuvia" up --run-id concurrent-windows-two
windows_clone_count_after=$(/usr/bin/grep -c ' Snapshot Clone ' "$mock_root/vmcli-commands" || true)
[[ "$windows_clone_count_before" == "$windows_clone_count_after" ]]
[[ $(<"$state/active/windows/owner") == run:concurrent-windows ]]
[[ $(<"$state/active/macos/owner") == run:concurrent-macos ]]
[[ $(<"$state/active/linux/owner") == run:concurrent-linux ]]

# Each run's SSH and SCP traffic uses only its result-owned trust file.
: > "$mock_root/ssh-commands"
: > "$mock_root/scp-commands"
fixture="$temp/fixture.txt"
print -r -- fixture > "$fixture"
for id in concurrent-macos concurrent-linux; do
  exuvia exec --run-id "$id" -- /usr/bin/true >/dev/null
  exuvia push --run-id "$id" "$fixture" /tmp/fixture.txt >/dev/null
  exuvia pull --run-id "$id" /tmp/fixture.txt "evidence/$id.txt" >/dev/null
  known_hosts=$(/usr/bin/jq -r .known_hosts "$(state_path "$id")")
  assert_file_contains "$mock_root/ssh-commands" "UserKnownHostsFile=$known_hosts"
  assert_file_contains "$mock_root/scp-commands" "UserKnownHostsFile=$known_hosts"
done
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" \
  exuvia exec --run-id concurrent-windows -- cmd.exe /d /c exit 0 >/dev/null
exuvia push --run-id concurrent-windows "$fixture" 'C:\Temp\fixture.txt' >/dev/null
exuvia pull --run-id concurrent-windows 'C:\Temp\fixture.txt' evidence/concurrent-windows.txt >/dev/null
windows_known_hosts=$(/usr/bin/jq -r .known_hosts "$(state_path concurrent-windows)")
assert_file_contains "$mock_root/ssh-windows-commands" "UserKnownHostsFile=$windows_known_hosts"
assert_file_contains "$mock_root/scp-commands" "UserKnownHostsFile=$windows_known_hosts"
expect_exit 1 /usr/bin/grep -Fq -- "UserKnownHostsFile=$MACLAB_KNOWN_HOSTS" "$mock_root/ssh-commands"
expect_exit 1 /usr/bin/grep -Fq -- "UserKnownHostsFile=$MACLAB_KNOWN_HOSTS" "$mock_root/ssh-windows-commands"
expect_exit 1 /usr/bin/grep -Fq -- "UserKnownHostsFile=$MACLAB_KNOWN_HOSTS" "$mock_root/scp-commands"

# Globally unique run IDs produce disjoint state, result, VM, and labels.
states=()
results_seen=()
vms=()
labels=()
for id in concurrent-macos concurrent-linux concurrent-windows; do
  states+=("$(state_path "$id")")
  results_seen+=("$(result_for "$id")")
  vms+=("$(/usr/bin/jq -r .vm_name "$(state_path "$id")")")
  labels+=("$(/usr/bin/jq -r '.launch_label // ""' "$(state_path "$id")")")
done
[[ ${#${(u)states}} == 3 ]]
[[ ${#${(u)results_seen}} == 3 ]]
[[ ${#${(u)vms}} == 3 ]]
[[ "$labels[1]" == com.maclab.run.macos.concurrent-macos ]]
[[ "$labels[2]" == com.maclab.run.linux.concurrent-linux ]]
[[ -z "$labels[3]" ]]

MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia down --run-id concurrent-macos >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" exuvia down --run-id concurrent-linux >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" exuvia down --run-id concurrent-windows >/dev/null
[[ ! -e "$state/active/macos" ]]
[[ ! -e "$state/active/linux" ]]
[[ ! -e "$state/active/windows" ]]

# Typed template sentinels cannot be valid run IDs, and valid legacy-looking
# run IDs cannot masquerade as template maintenance owners.
expect_exit 64 exuvia new-run --platform windows --repo "$repo" --run-id 'template:windows'
new_run_for macos template-setup >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia up --run-id template-setup >/dev/null
[[ $(<"$state/active/macos/owner") == 'run:template-setup' ]]
expect_exit 2 env MOCK_MACLAB_ROOT="$mock_root" MACLAB_STATE_DIR="$state" \
  MACLAB_TART_BIN="$MACLAB_TART_BIN" "$MACLAB_HOME/bin/bootstrap-template" verify --platform macos
[[ $(<"$state/active/macos/owner") == 'run:template-setup' ]]
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh" exuvia down --run-id template-setup >/dev/null

new_run_for linux template-linux >/dev/null
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" exuvia up --run-id template-linux >/dev/null
[[ $(<"$state/active/linux/owner") == 'run:template-linux' ]]
expect_exit 2 exuvia template verify --platform linux
[[ $(<"$state/active/linux/owner") == 'run:template-linux' ]]
MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux" exuvia down --run-id template-linux >/dev/null

# The legacy top-level macOS lock remains authoritative during migration.
print -r -- legacy-macos-run > "$state/active/owner"
expect_exit 2 env MOCK_MACLAB_ROOT="$mock_root" MACLAB_STATE_DIR="$state" \
  MACLAB_TART_BIN="$MACLAB_TART_BIN" "$MACLAB_HOME/bin/bootstrap-template" verify --platform macos
[[ $(<"$state/active/owner") == legacy-macos-run ]]
[[ ! -e "$state/active/macos" ]]
/bin/rm -f "$state/active/owner"

# Existing finalized manifests are safe aborts even when a prior template
# command left its typed reservation for the prepare-to-verify handoff.
print -r -- "$MACLAB_TEMPLATE_STAGING_NAME" >> "$mock_root/vms"
mkdir -p "$state/active/macos"
print -r -- 'template:macos' > "$state/active/macos/owner"
expect_exit 2 env MOCK_MACLAB_ROOT="$mock_root" MACLAB_STATE_DIR="$state" \
  MACLAB_TART_BIN="$MACLAB_TART_BIN" "$MACLAB_HOME/bin/bootstrap-template" verify --platform macos
[[ ! -e "$state/active/macos" ]]
print -r -- "$MACLAB_LINUX_TEMPLATE_STAGING_NAME" >> "$mock_root/vms"
mkdir -p "$state/active/linux"
print -r -- 'template:linux' > "$state/active/linux/owner"
expect_exit 2 exuvia template verify --platform linux
[[ ! -e "$state/active/linux" ]]
mkdir -p "$state/active/windows"
print -r -- 'template:windows' > "$state/active/windows/owner"
expect_exit 2 "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh" verify --platform windows
[[ ! -e "$state/active/windows" ]]
/usr/bin/grep -Fvx -- "$MACLAB_TEMPLATE_STAGING_NAME" "$mock_root/vms" | \
  /usr/bin/grep -Fvx -- "$MACLAB_LINUX_TEMPLATE_STAGING_NAME" > "$mock_root/vms.without-staging"
/bin/mv "$mock_root/vms.without-staging" "$mock_root/vms"

# Harmless verification preflight failures release a newly claimed platform
# reservation instead of blocking that platform forever.
for fault in MOCK_TART_FAIL_LIST MOCK_TART_INVALID_JSON; do
  expect_exit 2 env "$fault=1" MOCK_MACLAB_ROOT="$mock_root" MACLAB_STATE_DIR="$state" \
    MACLAB_TART_BIN="$MACLAB_TART_BIN" "$MACLAB_HOME/bin/bootstrap-template" verify --platform macos
  [[ ! -e "$state/active/macos" ]]
done
expect_exit 2 env MOCK_MACLAB_ROOT="$mock_root" MACLAB_STATE_DIR="$state" \
  MACLAB_TART_BIN="$MACLAB_TART_BIN" "$MACLAB_HOME/bin/bootstrap-template" verify --platform macos
[[ ! -e "$state/active/macos" ]]
expect_exit 2 exuvia template verify --platform linux
[[ ! -e "$state/active/linux" ]]
/bin/rm -f "$state/template-manifest-windows.json"
expect_exit 2 env MACLAB_BOOTSTRAP_HOST_BIN=/usr/bin/true \
  "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh" verify --platform windows
[[ ! -e "$state/active/windows" ]]

print -r -- 'PASS: distinct-platform concurrency, same-platform serialization, and isolated host state'
