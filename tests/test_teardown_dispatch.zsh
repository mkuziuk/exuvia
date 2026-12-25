#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-teardown.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# Test the selector with in-memory Accessibility attributes. No host window
# is queried or clicked, even if Fusion is running on the test machine.
{
  cat "$MACLAB_HOME/libexec/close-fusion-window.js"
  cat <<'JS'
function attribute(window, key) {
    return key === 'AXWindows' ? window.next() : window[key] || null
}
function pressClose(window) { window.presses = (window.presses || 0) + 1 }
function run() {
    const vmx = '/test #1/.staging/Windows.vmwarevm/Windows.vmx'
    const url = 'file:///test%20%231/.staging/Windows.vmwarevm'
    function window(doc, role = 'AXStandardWindow') {
        return {AXTitle: $('Windows'), AXDocument: $(doc), AXSubrole: $(role)}
    }
    function list(...items) {
        return {count: items.length, objectAtIndex: i => items[i], containsObject: w => items.includes(w)}
    }
    function select(path, ...items) {
        return consoleWindow(list(...items), path)
    }
    const live = window(url.replace('/.staging', ''))
    const staged = window(url + '/')
    const clone = window('file:///run/Windows.vmx')
    if (select(vmx, {}, live, staged, clone) !== staged ||
        select('/run/Windows.vmx', staged, clone) !== clone ||
        select(vmx, live, window(url, 'AXDialog'), clone) !== null)
        throw Error('Wrong Fusion window selected')
    function fails(action, reason) {
        try { action() }
        catch (error) { if (error.message.includes(reason)) return; throw error }
        throw Error('Expected failure: ' + reason)
    }
    fails(() => select(vmx, staged, window(url)), 'Ambiguous')
    // Fusion can expose the bundle as the console's URL rather than a document.
    const byURL = {AXIdentifier: $('PLFSMWindow'), AXSubrole: $('AXStandardWindow'),
        AXURL: $.NSURL.URLWithString(url)}
    if (select(vmx, {AXSubrole: $('AXStandardWindow')}, byURL) !== byURL ||
        select(vmx, {...byURL, AXIdentifier: $('Other')}, {...byURL, AXDocument: live.AXDocument}))
        throw Error('The URL fallback did not respect console identity')
    const sequence = [list(live), list(live, staged), list(live, staged), list(live)]
    const result = closeConsole({next: () => sequence.shift()}, vmx)
    if (result !== 'Closed Fusion console' || sequence.length || staged.presses !== 1 || live.presses)
        throw Error('An AXPress alone cannot confirm console closure')
    const original = list(clone)
    const path = '/run/Windows.vmx'
    if (closeConsole({next: () => list(live)}, path) !== 'No matching Fusion console')
        throw Error('Unexpected console result')
    fails(() => closeConsole({next: () => null}, path), 'inspect')
    fails(() => closeConsole({next: () => original}, path), 'still open')
    if (clone.presses !== 1 || live.presses) throw Error('Unexpected repeat press')
    const lostDocument = window('file:///run/Windows.vmx')
    const changing = {next() {
        if (lostDocument.presses) delete lostDocument.AXDocument
        return list(lostDocument)
    }}
    fails(() => closeConsole(changing, path), 'still open')
    const replacement = window('file:///run/Windows.vmx')
    const reloaded = [list(clone), list(replacement), list()]
    if (closeConsole({next: () => reloaded.shift()}, path) !== 'Closed Fusion console' ||
        reloaded.length || replacement.presses)
        throw Error('A replacement console must not be clicked or ignored')
}
JS
} | /usr/bin/osascript -l JavaScript -

# A missing or denied host UI must not strand the VM. Log the VMX at the
# moment of the request so ordering against power-off and deletion is tested.
export MACLAB_OSASCRIPT_BIN="$mock_root/close-console"
cat > "$MACLAB_OSASCRIPT_BIN" <<'SH'
#!/bin/zsh
[[ "$1" == -l && "$2" == JavaScript && "$3" == "$MACLAB_HOME/libexec/close-fusion-window.js" ]] || exit 64
[[ -f "$4" ]] || exit 1
grep -Fxq "$4" "$MOCK_MACLAB_ROOT/vmcli-powered" && exit 1
print -r -- "$4" >> "$MOCK_MACLAB_ROOT/close-requests"
[[ -e "$MOCK_MACLAB_ROOT/allow-close" ]] || exit 1
print -r -- 'Closed Fusion console'
SH
chmod +x "$MACLAB_OSASCRIPT_BIN"

# The build opens a uniquely staged bundle. Exercise activation with an
# empty VMX and a mock hypervisor, without running the provisioning command.
{
  sed '$d' "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh"
  cat <<'SH'
function /bin/ps { print -r -- '  1 /sbin/launchd'; }
claim_template_lock
prepare_staging
touch "$template_vmx"
staged=$template_vmx
activate_staging
[[ -f "$final_vmx" && ! -e "$staged" ]]
[[ $(<"$MOCK_MACLAB_ROOT/close-requests") == "$staged" ]]
SH
} > "$temp/activate.zsh"
unprintable="${temp:A}/template"$'\t'state
expect_exit 2 env MACLAB_STATE_DIR="$unprintable" zsh "$temp/activate.zsh" prepare
[[ ! -e "$unprintable/active/windows" && ! -e "$unprintable/templates" ]]
MACLAB_STATE_DIR="${temp:A}/template state" zsh "$temp/activate.zsh" prepare >/dev/null
: > "$mock_root/close-requests"

# Simulate a confirmed clone using the same evidence as the current adapter.
# A platform lock by itself could predate the destination check.
prepare_started_run() {
  local file
  new_run_for "$1" "$2" >/dev/null
  file=$(state_path "$2")
  /usr/bin/jq '.status = "starting" | .start_requested_at = .started_at | .vm_start_at = .started_at |
    if .hypervisor == "tart" then .tart_clone_confirmed = true else . end' "$file" > "$file.tmp"
  /bin/mv "$file.tmp" "$file"
}

prepare_windows_clone() {
  local id=$1 file vmx
  prepare_started_run windows "$id"
  file=$(state_path "$id")
  vmx=$(/usr/bin/jq -r .vmx_path "$file")
  mkdir -p "${vmx:h}" "$state/active/windows"
  : > "$vmx"
  /usr/bin/jq --arg dev "$(/usr/bin/stat -f %d "${vmx:h}")" --arg ino "$(/usr/bin/stat -f %i "${vmx:h}")" '
      .clone_type = "full" | .fusion_directory = {dev:$dev, ino:$ino}
    ' "$file" > "$file.tmp"
  /bin/mv "$file.tmp" "$file"
  print -r -- "$vmx" >> "$mock_root/vmcli-powered"
  print -r -- "run:$id" > "$state/active/windows/owner"
  print -r -- "$vmx"
}

prepare_legacy_macos_state() {
  local id=$1 vm=$2 file tmp
  prepare_started_run macos "$id"
  file=$(state_path "$id")
  tmp="$file.tmp.legacy"
  /usr/bin/jq --arg vm "$vm" --arg label "com.maclab.vm.$id" '
    del(.state_schema, .recovery_only, .identity_schema, .start_requested_at, .tart_clone_confirmed)
    | .vm_name = $vm | .launch_label = $label
  ' "$file" > "$tmp"
  /bin/mv "$tmp" "$file"
}

# Regression: absence from Tart must never be interpreted as successful
# cleanup for a Fusion-owned Windows run.
vmx=$(prepare_windows_clone fusion-delete)
: > "$mock_root/tart-commands"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
exuvia cleanup --run-id fusion-delete >/dev/null 2>"$temp/console-warning"
assert_file_contains "$temp/console-warning" 'could not verify the Fusion console closed'
[[ $(<"$mock_root/close-requests") == "$vmx" ]]
assert_file_contains "$(result_for fusion-delete)/cleanup.log" 'Fusion console closure unverified'
assert_file_contains "$mock_root/vmcli-commands" \
  "$vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmcli-commands" "$vmx Power query"
expect_exit 1 /usr/bin/grep -Eqv -- '^-T fusion list$' "$mock_root/vmrun-commands"
[[ ! -e "$vmx" ]]
[[ ! -e "${vmx:h}" ]]
expect_exit 1 /usr/bin/grep -Fxq "$vmx" "$mock_root/vmrun-running"
expect_exit 1 /usr/bin/grep -Fxq "$vmx" "$mock_root/vmcli-powered"
[[ $(/usr/bin/jq -r .status "$(state_path fusion-delete)") == deleted ]]
[[ ! -e "$state/active/windows" ]]
[[ ! -s "$mock_root/tart-commands" ]]

touch "$mock_root/allow-close"
vmx=$(prepare_windows_clone fusion-closed)
exuvia cleanup --run-id fusion-closed >/dev/null
assert_file_contains "$(result_for fusion-closed)/cleanup.log" 'Closed Fusion console'
[[ ! -e "${vmx:h}" && ! -e "$state/active/windows" ]]

# A hung read must return control with the reservation intact. In particular,
# vmrun can stall after the VMX is gone but before deletion has been proved.
cat > "$temp/slow-probe" <<'SH'
#!/bin/zsh
set -eu
touch "$MOCK_MACLAB_ROOT/query-started"
sleep 3
touch "$MOCK_MACLAB_ROOT/query-returned"
exec "$MACLAB_HOME/tests/mocks/$SLOW_TOOL" "$@"
SH
chmod +x "$temp/slow-probe"
for probe in TART VMCLI VMRUN; do
  id="slow-$probe"
  if [[ $probe == TART ]]; then
    platform=linux
    prepare_started_run linux "$id"
    mock_platform_owner linux "$id"
    print -r -- "maclab2-run-linux-$id" >> "$mock_root/vms"
    tool=tart-platform
  else
    platform=windows
    vmx=$(prepare_windows_clone "$id")
    tool=${probe:l}
  fi
  rm -f "$mock_root/query-started"
  expect_exit 2 env SLOW_TOOL="$tool" "MACLAB_${probe}_BIN=$temp/slow-probe" \
    "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$id"
  [[ -f "$mock_root/query-started" && ! -e "$mock_root/query-returned" ]]
  [[ $(<"$state/active/$platform/owner") == "run:$id" ]]
  jq -e '.status == "cleanup_failed"' "$(state_path "$id")" >/dev/null
  case $probe in
    TART) grep -Fxq "maclab2-run-linux-$id" "$mock_root/vms" ;;
    VMCLI) [[ -f "$vmx" ]] ;;
    VMRUN) [[ ! -e "${vmx:h}" ]] ;;
  esac
  exuvia cleanup --run-id "$id" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
done

# Simulate losing the final directory removal after the VMX is gone.
# The confirmed shutdown is valid only for the original directory.
for residue in empty disk; do
  id="fusion-interrupted-$residue"
  vmx=$(prepare_windows_clone "$id")
  dir=${vmx:h}
  (
    trap 'chmod u+w "${dir:h}"' EXIT
    chmod u-w "${dir:h}"
    expect_exit 2 exuvia cleanup --run-id "$id"
  )
  [[ ! -e "$vmx" && -d "$dir" && $(<"$state/active/windows/owner") == "run:$id" ]]
  jq -e '.status == "cleanup_failed" and .fusion_delete_directory.ino' "$(state_path "$id")" >/dev/null
  if [[ "$residue" == disk ]]; then
    touch "$dir/leftover.vmdk"
    mv "$dir" "$temp/owned-clone"
    mkdir "$dir"
    print unrelated > "$dir/other"
    expect_exit 2 exuvia cleanup --run-id "$id"
    [[ $(<"$dir/other") == unrelated && -f "$temp/owned-clone/leftover.vmdk" ]]
    mv "$dir" "$temp/foreign-clone"
    mv "$temp/owned-clone" "$dir"
    print -r -- "$vmx" >> "$mock_root/vmrun-running"
    expect_exit 2 exuvia cleanup --run-id "$id"
    [[ -f "$dir/leftover.vmdk" ]]
    : > "$mock_root/vmrun-running"
  fi
  exuvia cleanup --run-id "$id" >/dev/null
  [[ ! -e "$dir" && ! -e "$state/active/windows" ]]
done

# A failed guaranteed-soft request falls back to vmcli hard stop. Disk removal
# requires an exact `PowerState: off`; vmrun remains post-delete evidence only.
hard_fallback_vmx=$(prepare_windows_clone fusion-hard-fallback)
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
env MOCK_VMCLI_FAIL_SOFT_STOP=1 "$MACLAB_HOME/bin/exuvia" cleanup \
  --run-id fusion-hard-fallback >/dev/null
assert_file_contains "$mock_root/vmcli-commands" \
  "$hard_fallback_vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmcli-commands" \
  "$hard_fallback_vmx Power Stop --opType hard"
expect_exit 1 /usr/bin/grep -Eqv -- '^-T fusion list$' "$mock_root/vmrun-commands"
[[ ! -e "$hard_fallback_vmx" && ! -e "${hard_fallback_vmx:h}" ]]
[[ ! -e "$state/active/windows" ]]

# A missing or malformed exact vmcli power state is unverifiable. Cleanup must
# retain the clone and lock until a later query returns one `PowerState` line.
power_query_vmx=$(prepare_windows_clone fusion-power-query-failure)
: > "$mock_root/close-requests"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env MOCK_VMCLI_FAIL_POWER_QUERY=1 \
  "$MACLAB_HOME/bin/exuvia" cleanup --run-id fusion-power-query-failure
[[ ! -s "$mock_root/close-requests" ]]
[[ -e "$power_query_vmx" && -e "${power_query_vmx:h}" ]]
[[ $(/usr/bin/jq -r .status "$(state_path fusion-power-query-failure)") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == run:fusion-power-query-failure ]]
exuvia cleanup --run-id fusion-power-query-failure >/dev/null
[[ ! -e "$power_query_vmx" && ! -e "${power_query_vmx:h}" ]]
[[ ! -e "$state/active/windows" ]]

ambiguous_power_vmx=$(prepare_windows_clone fusion-power-query-ambiguous)
expect_exit 2 env MOCK_VMCLI_AMBIGUOUS_POWER_QUERY=1 \
  "$MACLAB_HOME/bin/exuvia" cleanup --run-id fusion-power-query-ambiguous
[[ -e "$ambiguous_power_vmx" && -e "${ambiguous_power_vmx:h}" ]]
[[ $(/usr/bin/jq -r .status "$(state_path fusion-power-query-ambiguous)") == cleanup_failed ]]
exuvia cleanup --run-id fusion-power-query-ambiguous >/dev/null
[[ ! -e "$ambiguous_power_vmx" && ! -e "${ambiguous_power_vmx:h}" ]]
[[ ! -e "$state/active/windows" ]]

# A failed or unverifiable Fusion stop/removal is BLOCKED, records
# cleanup_failed, and deliberately keeps the platform owner for retry.
failed_vmx=$(prepare_windows_clone fusion-failure)
: > "$mock_root/tart-commands"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env MOCK_VMCLI_FAIL_STOP=1 "$MACLAB_HOME/bin/exuvia" cleanup --run-id fusion-failure
assert_file_contains "$mock_root/vmcli-commands" \
  "$failed_vmx Power Stop --opType requireSoft"
[[ -f "$failed_vmx" ]]
[[ $(/usr/bin/jq -r .status "$(state_path fusion-failure)") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == run:fusion-failure ]]
[[ ! -s "$mock_root/tart-commands" ]]
assert_file_contains "$(result_for fusion-failure)/timeline.jsonl" '"status":"BLOCKED"'

# A later cleanup retries the same platform adapter and releases ownership only
# after it proves the Fusion clone absent.
exuvia cleanup --run-id fusion-failure >/dev/null
[[ ! -e "$failed_vmx" ]]
[[ ! -e "$state/active/windows" ]]
[[ $(/usr/bin/jq -r .status "$(state_path fusion-failure)") == deleted ]]

# Unsafe paths fail before vmcli receives any destructive instruction or
# vmrun receives an inventory request.
unsafe_id=fusion-unsafe
prepare_started_run windows "$unsafe_id"
unsafe_file=$(state_path "$unsafe_id")
unsafe_tmp="$unsafe_file.tmp"
/usr/bin/jq --arg path "$temp/outside.vmx" '.vmx_path = $path' "$unsafe_file" > "$unsafe_tmp"
/bin/mv "$unsafe_tmp" "$unsafe_file"
mkdir -p "$state/active/windows"
print -r -- "run:$unsafe_id" > "$state/active/windows/owner"
: > "$temp/outside.vmx"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia cleanup --run-id "$unsafe_id"
[[ -f "$temp/outside.vmx" ]]
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ ! -s "$mock_root/vmcli-commands" ]]
[[ $(/usr/bin/jq -r .status "$unsafe_file") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$unsafe_id" ]]
/bin/rm -f "$state/active/windows/owner"
/bin/rmdir "$state/active/windows"

# Missing-schema Windows records are cleanup-only. They cannot boot through the
# schema-v2 path, but their exact historical identity remains recoverable.
legacy_windows_id=fusion-legacy-identity
new_run_for windows "$legacy_windows_id" >/dev/null
legacy_windows_file=$(state_path "$legacy_windows_id")
legacy_windows_dir=$(/usr/bin/jq -r .vm_dir "$legacy_windows_file")
legacy_windows_vm="maclab-windows-$legacy_windows_id"
legacy_windows_vmx="$legacy_windows_dir/$legacy_windows_vm.vmx"
legacy_windows_tmp="$legacy_windows_file.tmp"
/usr/bin/jq --arg vm "$legacy_windows_vm" --arg vmx "$legacy_windows_vmx" '
  del(.state_schema, .recovery_only, .identity_schema) | .vm_name = $vm | .vmx_path = $vmx
' "$legacy_windows_file" > "$legacy_windows_tmp"
/bin/mv "$legacy_windows_tmp" "$legacy_windows_file"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows" \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$legacy_windows_id"
expect_exit 1 /usr/bin/grep -Fq -- ' Snapshot Clone ' "$mock_root/vmcli-commands"
/usr/bin/jq '.status = "starting" | .vm_start_at = .started_at' "$legacy_windows_file" > "$legacy_windows_tmp"
/bin/mv "$legacy_windows_tmp" "$legacy_windows_file"
mkdir -p "$legacy_windows_dir" "$state/active/windows"
: > "$legacy_windows_vmx"
print -r -- "$legacy_windows_id" > "$state/active/windows/owner"
expect_exit 2 exuvia down --run-id "$legacy_windows_id" --keep-on-failure
[[ -f "$legacy_windows_vmx" && ! -s "$mock_root/vmcli-commands" ]]
exuvia cleanup --run-id "$legacy_windows_id" >/dev/null
[[ ! -e "$legacy_windows_vmx" && ! -e "$legacy_windows_dir" ]]
/usr/bin/jq -e '.state_schema == 1 and .recovery_only and .status == "deleted"' "$legacy_windows_file" >/dev/null
[[ ! -e "$state/active/windows" ]]

# Every path component in the harness-owned Windows VM root must be a real
# directory. A symlinked `vms/windows` root cannot redirect cleanup outside
# state even when the recorded lexical VMX path otherwise looks exact.
root_link_id=fusion-root-link
prepare_started_run windows "$root_link_id"
root_link_file=$(state_path "$root_link_id")
root_link_vmx=$(/usr/bin/jq -r .vmx_path "$root_link_file")
outside_root="$temp/outside-windows-root"
outside_root_vmx="$outside_root/$root_link_id/${root_link_vmx:t}"
mkdir -p "${outside_root_vmx:h}"
: > "$outside_root_vmx"
/bin/rmdir "$state/vms/windows" 2>/dev/null || true
/bin/ln -s "$outside_root" "$state/vms/windows"
mkdir -p "$state/active/windows"
print -r -- "run:$root_link_id" > "$state/active/windows/owner"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia cleanup --run-id "$root_link_id"
[[ -f "$outside_root_vmx" ]]
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ ! -s "$mock_root/vmcli-commands" ]]
[[ $(/usr/bin/jq -r .status "$root_link_file") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$root_link_id" ]]
/bin/rm -f "$state/vms/windows"
mkdir -p "$state/vms/windows"

# The per-run clone directory itself cannot be a symlink either. Cleanup must
# reject it before vmrun and leave its external target untouched.
run_link_id=fusion-run-link
prepare_started_run windows "$run_link_id"
run_link_file=$(state_path "$run_link_id")
run_link_vmx=$(/usr/bin/jq -r .vmx_path "$run_link_file")
outside_run="$temp/outside-run-link"
mkdir -p "$outside_run"
: > "$outside_run/${run_link_vmx:t}"
/bin/ln -s "$outside_run" "${run_link_vmx:h}"
mkdir -p "$state/active/windows"
print -r -- "run:$run_link_id" > "$state/active/windows/owner"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia cleanup --run-id "$run_link_id"
[[ -f "$outside_run/${run_link_vmx:t}" ]]
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ ! -s "$mock_root/vmcli-commands" ]]
[[ $(/usr/bin/jq -r .status "$run_link_file") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$run_link_id" ]]
/bin/rm -f "${run_link_vmx:h}"

# Containment is insufficient: the recorded path must equal the sole VMX
# identity derived from run ID and VM name, not just any .vmx beneath it.
wrong_name_id=fusion-contained-wrong-name
prepare_started_run windows "$wrong_name_id"
wrong_name_file=$(state_path "$wrong_name_id")
wrong_name_dir=$(/usr/bin/jq -r .vm_dir "$wrong_name_file")
wrong_name_vmx="$wrong_name_dir/merely-contained.vmx"
mkdir -p "$wrong_name_dir"
: > "$wrong_name_vmx"
wrong_name_tmp="$wrong_name_file.tmp"
/usr/bin/jq --arg path "$wrong_name_vmx" '.vmx_path = $path' "$wrong_name_file" > "$wrong_name_tmp"
/bin/mv "$wrong_name_tmp" "$wrong_name_file"
mkdir -p "$state/active/windows"
print -r -- "run:$wrong_name_id" > "$state/active/windows/owner"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia cleanup --run-id "$wrong_name_id"
[[ -f "$wrong_name_vmx" ]]
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ ! -s "$mock_root/vmcli-commands" ]]
[[ $(/usr/bin/jq -r .status "$wrong_name_file") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$wrong_name_id" ]]

# The pinned default template path also rejects symlinks in internal parent
# components, not only a symlink at the final VMX leaf.
template_link_id=fusion-template-parent-link
env -u MACLAB_WINDOWS_TEMPLATE_VMX -u MACLAB_WINDOWS_FUSION_SNAPSHOT \
  "$MACLAB_HOME/bin/exuvia" new-run --platform windows --repo "$repo" --run-id "$template_link_id" >/dev/null
outside_template="$temp/outside-template-parent"
default_template_tail=${MACLAB_WINDOWS_TEMPLATE_RELATIVE_VMX#templates/windows/}
mkdir -p "$outside_template/${default_template_tail:h}" "$state/templates"
: > "$outside_template/$default_template_tail"
/bin/ln -s "$outside_template" "$state/templates/windows"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env -u MACLAB_WINDOWS_TEMPLATE_VMX -u MACLAB_WINDOWS_FUSION_SNAPSHOT \
  "$MACLAB_HOME/bin/exuvia" doctor --run-id "$template_link_id"
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ ! -s "$mock_root/vmcli-commands" ]]
/bin/rm -f "$state/templates/windows"

# A vmcli stop that leaves `PowerState: on` is not proof of shutdown. Cleanup
# must retain both the clone and lock, without consulting vmrun as a substitute.
power_ghost_id=fusion-power-ghost
power_ghost_vmx=$(prepare_windows_clone "$power_ghost_id")
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env MOCK_VMCLI_STOP_GHOST=1 \
  "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$power_ghost_id"
[[ -e "$power_ghost_vmx" && -e "${power_ghost_vmx:h}" ]]
/usr/bin/grep -Fxq "$power_ghost_vmx" "$mock_root/vmcli-powered"
assert_file_contains "$mock_root/vmcli-commands" "$power_ghost_vmx Power query"
[[ ! -s "$mock_root/vmrun-commands" ]]
[[ $(/usr/bin/jq -r .status "$(state_path "$power_ghost_id")") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$power_ghost_id" ]]
/usr/bin/awk -v target="$power_ghost_vmx" '$0 != target' "$mock_root/vmcli-powered" \
  > "$mock_root/vmcli-powered.tmp"
/bin/mv "$mock_root/vmcli-powered.tmp" "$mock_root/vmcli-powered"
exuvia cleanup --run-id "$power_ghost_id" >/dev/null
[[ ! -e "$power_ghost_vmx" && ! -e "${power_ghost_vmx:h}" ]]
[[ ! -e "$state/active/windows" ]]

# Even after exact vmcli power-off proof and disk deletion, a stale exact VMX
# in vmrun's running inventory keeps cleanup failed until a retry proves it gone.
ghost_id=fusion-inventory-ghost
ghost_vmx=$(prepare_windows_clone "$ghost_id")
print -r -- "$ghost_vmx" >> "$mock_root/vmrun-running"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$ghost_id"
[[ ! -e "$ghost_vmx" && ! -e "${ghost_vmx:h}" ]]
/usr/bin/grep -Fxq "$ghost_vmx" "$mock_root/vmrun-running"
assert_file_contains "$mock_root/vmcli-commands" \
  "$ghost_vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmrun-commands" '-T fusion list'
[[ $(/usr/bin/jq -r .status "$(state_path "$ghost_id")") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$ghost_id" ]]
/usr/bin/awk -v target="$ghost_vmx" '$0 != target' "$mock_root/vmrun-running" > "$mock_root/vmrun-running.tmp"
/bin/mv "$mock_root/vmrun-running.tmp" "$mock_root/vmrun-running"
exuvia cleanup --run-id "$ghost_id" >/dev/null
[[ ! -e "$ghost_vmx" && ! -e "${ghost_vmx:h}" ]]
[[ ! -e "$state/active/windows" ]]

# Inventory read failure after power-off proof and disk deletion is still
# indeterminate post-delete liveness evidence and must never report PASS.
post_delete_list_id=fusion-post-delete-list-failure
post_delete_list_vmx=$(prepare_windows_clone "$post_delete_list_id")
/bin/rm -f "$mock_root/vmcli-power-off-completed"
: > "$mock_root/vmrun-commands"
: > "$mock_root/vmcli-commands"
expect_exit 2 env MOCK_VMRUN_FAIL_LIST_AFTER_POWER_OFF=1 \
  "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$post_delete_list_id"
[[ ! -e "$post_delete_list_vmx" && ! -e "${post_delete_list_vmx:h}" ]]
assert_file_contains "$mock_root/vmcli-commands" \
  "$post_delete_list_vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmrun-commands" '-T fusion list'
[[ $(/usr/bin/jq -r .status "$(state_path "$post_delete_list_id")") == cleanup_failed ]]
[[ $(<"$state/active/windows/owner") == "run:$post_delete_list_id" ]]

# The schema-v2 Linux namespace is disjoint from every legacy macOS-derived
# name. Cleaning historical macOS run `run-linux-x` cannot touch a concurrent
# v2 Linux run `x`, even though their pre-hardening identities collided.
linux_collision_id=x
prepare_started_run linux "$linux_collision_id"
linux_collision_vm=$(/usr/bin/jq -r .vm_name "$(state_path "$linux_collision_id")")
[[ "$linux_collision_vm" == maclab2-run-linux-x ]]
print -r -- "$linux_collision_vm" >> "$mock_root/vms"
mkdir -p "$state/active/linux"
print -r -- "run:$linux_collision_id" > "$state/active/linux/owner"
legacy_collision_id=run-linux-x
legacy_collision_vm="maclab-$legacy_collision_id"
prepare_legacy_macos_state "$legacy_collision_id" "$legacy_collision_vm"
print -r -- "$legacy_collision_vm" >> "$mock_root/vms"
mkdir -p "$state/active/macos"
print -r -- "$legacy_collision_id" > "$state/active/macos/owner"
: > "$mock_root/tart-commands"
exuvia cleanup --run-id "$legacy_collision_id" >/dev/null
expect_exit 1 /usr/bin/grep -Fxq "$legacy_collision_vm" "$mock_root/vms"
/usr/bin/grep -Fxq "$linux_collision_vm" "$mock_root/vms"
assert_file_contains "$mock_root/tart-commands" "delete $legacy_collision_vm"
expect_exit 1 /usr/bin/grep -Fq -- "delete $linux_collision_vm" "$mock_root/tart-commands"
[[ $(<"$state/active/linux/owner") == "run:$linux_collision_id" ]]
exuvia cleanup --run-id "$linux_collision_id" >/dev/null

# Cleanup-only legacy macOS records may never target a pinned Tart template or
# staging template, including the Linux template namespace. Refusal retains
# the macOS owner and cleanup_failed state and sends no delete for the target.
typeset -a protected_templates
protected_templates=(
  "$MACLAB_TEMPLATE_NAME"
  "$MACLAB_TEMPLATE_STAGING_NAME"
  "$MACLAB_LINUX_TEMPLATE_NAME"
  "$MACLAB_LINUX_TEMPLATE_STAGING_NAME"
  "$MACLAB_LINUX_X64_TEMPLATE_NAME"
  "$MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME"
  "$MACLAB_TEMPLATE_NAME-backup-20260101T000000Z"
  "$MACLAB_LINUX_TEMPLATE_NAME-backup-20260101T000000Z"
  "$MACLAB_LINUX_X64_TEMPLATE_NAME-backup-20260101T000000Z"
  "$MACLAB_LINUX_TEMPLATE_STAGING_NAME-interrupted-20260101T000000Z"
  "$MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME-interrupted-20260101T000000Z"
)
for protected_vm in "${protected_templates[@]}"; do
  protected_id=${protected_vm#maclab-}
  prepare_legacy_macos_state "$protected_id" "$protected_vm"
  /usr/bin/grep -Fxq "$protected_vm" "$mock_root/vms" || print -r -- "$protected_vm" >> "$mock_root/vms"
  mkdir -p "$state/active/macos"
  print -r -- "$protected_id" > "$state/active/macos/owner"
  : > "$mock_root/tart-commands"
  expect_exit 2 exuvia cleanup --run-id "$protected_id"
  [[ $(/usr/bin/jq -r .status "$(state_path "$protected_id")") == cleanup_failed ]]
  [[ $(<"$state/active/macos/owner") == "$protected_id" ]]
  /usr/bin/grep -Fxq "$protected_vm" "$mock_root/vms"
  expect_exit 1 /usr/bin/grep -Fq -- "delete $protected_vm" "$mock_root/tart-commands"
  /bin/rm -f "$state/active/macos/owner"
  /bin/rmdir "$state/active/macos"
done

# The shell could fail to clone a competing destination and then fail its
# rollback inventory check. On upgrade, even repeated cleanup attempts must
# leave that VM, its launch agent and the platform reservation untouched.
for platform in macos linux; do
  id=$(new_run_for "$platform" "old-clone-race-$platform")
  record=$(state_path "$id")
  vm=$(jq -er .vm_name "$record")
  jq 'del(.state_schema, .recovery_only) | .status = "cleanup_failed" | .finished_at = .started_at |
      .blocked_reason = ("Tart could not clone " + .template_name)' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  mock_platform_owner "$platform" "$id"
  cp "$mock_root/vms" "$temp/pre-race"
  print -r -- "$vm" >> "$mock_root/vms"
  : > "$mock_root/tart-commands"
  : > "$mock_root/launchctl-commands"
  expect_exit 2 exuvia cleanup --run-id "$id"
  expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
  jq -e '.recovery_only and .status == "cleanup_failed" and .vm_start_at == null' "$record" >/dev/null
  [[ $(<"$state/active/$platform/owner") == "run:$id" && ! -s "$mock_root/launchctl-commands" ]]
  /usr/bin/grep -Fxq "$vm" "$mock_root/vms"
  expect_exit 1 /usr/bin/grep -Eq '^(stop|delete) ' "$mock_root/tart-commands"
  mv "$temp/pre-race" "$mock_root/vms"
  exuvia cleanup --run-id "$id" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
done

# If a competing destination appears during clone, neither automatic rollback
# nor explicit cleanup can claim it. Retain the lock until it disappears.
new_run_for linux clone-race >/dev/null
race_vm=maclab2-run-linux-clone-race
/bin/cp "$mock_root/vms" "$temp/pre-race"
: > "$mock_root/tart-commands"
: > "$mock_root/launchctl-commands"
MOCK_TART_CLONE_RACE=1 expect_exit 2 exuvia up --run-id clone-race
jq -e '.status == "cleanup_failed" and .tart_clone_confirmed == false' "$(state_path clone-race)" >/dev/null
expect_exit 2 exuvia cleanup --run-id clone-race
[[ $(<"$state/active/linux/owner") == run:clone-race && ! -s "$mock_root/launchctl-commands" ]]
/usr/bin/grep -Fxq "$race_vm" "$mock_root/vms"
expect_exit 1 /usr/bin/grep -Eq '^(stop|delete) ' "$mock_root/tart-commands"
/bin/mv "$temp/pre-race" "$mock_root/vms"
exuvia cleanup --run-id clone-race >/dev/null
[[ ! -e "$state/active/linux" ]]

# Interrupt the controller while Tart is waiting for an IP. The IP process
# must be cancelled and the confirmed clone cleaned up before the CLI exits.
new_run_for linux ip-interrupted >/dev/null
MOCK_TART_HOLD_IP=1 MACLAB_VM_TIMEOUT_SECONDS=30 \
  "$MACLAB_HOME/bin/exuvia" up --run-id ip-interrupted >"$temp/interrupted.log" 2>&1 &
controller=$!
for attempt in {1..250}; do
  [[ ! -e "$mock_root/ip-started" ]] || break
  /bin/sleep 0.02
done
[[ -e "$mock_root/ip-started" ]]
kill -TERM "$controller"
rc=0
wait "$controller" || rc=$?
[[ $rc == 143 && ! -e "$mock_root/ip-completed" && ! -e "$state/active/linux" ]]
jq -e '.status == "deleted" and .tart_clone_confirmed' "$(state_path ip-interrupted)" >/dev/null
expect_exit 1 /usr/bin/grep -Fxq maclab2-run-linux-ip-interrupted "$mock_root/vms"

# Tart inventory failures are unverifiable cleanup, never absence. Linux keeps
# its owner until a later retry can prove the VM was deleted.
linux_id=linux-inventory-failure
prepare_started_run linux "$linux_id"
linux_vm=$(/usr/bin/jq -r .vm_name "$(state_path "$linux_id")")
print -r -- "$linux_vm" >> "$mock_root/vms"
mkdir -p "$state/active/linux"
print -r -- "run:$linux_id" > "$state/active/linux/owner"
expect_exit 2 env MOCK_TART_FAIL_LIST=1 "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$linux_id"
[[ $(/usr/bin/jq -r .status "$(state_path "$linux_id")") == cleanup_failed ]]
[[ $(<"$state/active/linux/owner") == "run:$linux_id" ]]
/usr/bin/grep -Fxq "$linux_vm" "$mock_root/vms"
exuvia cleanup --run-id "$linux_id" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Malformed running-state JSON also cannot be interpreted as "stopped".
json_id=linux-invalid-inventory-json
prepare_started_run linux "$json_id"
json_vm=$(/usr/bin/jq -r .vm_name "$(state_path "$json_id")")
print -r -- "$json_vm" >> "$mock_root/vms"
mkdir -p "$state/active/linux"
print -r -- "run:$json_id" > "$state/active/linux/owner"
expect_exit 2 env MOCK_TART_INVALID_JSON=1 "$MACLAB_HOME/bin/exuvia" down --run-id "$json_id" --keep-on-failure
# Destructive cleanup requires both readable inventory and proof of shutdown,
# even if the stop command reports success.
: > "$mock_root/tart-commands"
MOCK_TART_INVALID_JSON=1 expect_exit 2 exuvia cleanup --run-id "$json_id"
MOCK_TART_RUNNING_VM="$json_vm" expect_exit 2 exuvia cleanup --run-id "$json_id"
assert_file_contains "$mock_root/tart-commands" "stop $json_vm"
expect_exit 1 /usr/bin/grep -Fq "delete $json_vm" "$mock_root/tart-commands"
[[ $(/usr/bin/jq -r .status "$(state_path "$json_id")") == cleanup_failed ]]
[[ $(<"$state/active/linux/owner") == "run:$json_id" ]]
/usr/bin/grep -Fxq "$json_vm" "$mock_root/vms"

# A verifiably stopped retained VM is marked kept and releases the owner.
exuvia down --run-id "$json_id" --keep-on-failure >/dev/null
[[ $(/usr/bin/jq -r .status "$(state_path "$json_id")") == kept ]]
[[ ! -e "$state/active/linux" ]]
/usr/bin/grep -Fxq "$json_vm" "$mock_root/vms"

print -r -- 'PASS: teardown dispatches before hypervisor checks and cannot hide leaked Fusion clones'
