#!/bin/zsh
export EXUVIA_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail
trap 'if [[ -o errexit ]]; then print -ru2 -- "failed at $0:$LINENO"; fi' ZERR

typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-windows-unit.XXXXXX)
if [[ ${EXUVIA_TEST_KEEP_TEMP:-0} == 1 ]]; then
  print -u2 -r -- "EXUVIA_TEST_TEMP=$temp"
else
  trap '/bin/rm -rf "$temp"' EXIT INT TERM
fi
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-windows"
# The screenshot transfer starts Python and encodes a full PNG on the host.
# Give it the same margin as the workflow suite on a busy CI runner.
export EXUVIA_SSH_TIMEOUT_SECONDS=5
windows_manifest="$state/template-manifest-windows.json"
/usr/bin/jq '.guest.uiProof.markerObserved = true' "$windows_manifest" > "$windows_manifest.tmp"
/bin/mv "$windows_manifest.tmp" "$windows_manifest"

update_state() {
  local id=$1 filter=$2 file tmp
  file=$(state_path "$id")
  tmp="$file.tmp.test"
  /usr/bin/jq "$filter" "$file" > "$tmp"
  /bin/mv "$tmp" "$file"
}

# The VMX path and executable must both match, including spaces in either.
# A failed ps cannot be mistaken for an empty inventory by a shell caller.
(
  source "$EXUVIA_HOME/libexec/windows-fusion.zsh"
  EXUVIA_FUSION_APP='/Volumes/External SSD/VMware Fusion.app'
  vmx='/test #1/гость.vmx'
  executable="$EXUVIA_FUSION_APP/Contents/Library/vmware-vmx"
  function /bin/ps {
    [[ "$LC_ALL" == en_US.UTF-8 ]] || return 1
    print -r -- "  101 $executable -s option $vmx"
    print -r -- "  102 /Applications/VMware Fusion.app/Contents/Library/vmware-vmx $vmx"
    print -r -- "  103 /bin/zsh -c $executable $vmx"
    print -r -- "  104 $executable $vmx.old"
    print -r -- "  105 $executable /other/clone.vmx"
  }
  [[ $(LC_ALL=C windows_fusion_vmx_processes "$vmx") == $'101\n102' ]]
  function /bin/ps {
    [[ "$*" == '-axww -o comm=' ]] || return 1
    print -r -- "$EXUVIA_FUSION_APP/Contents/MacOS/VMware Fusion"
  }
  windows_fusion_app_running
  function /bin/ps { print -r -- 'not a process row'; }
  expect_exit 1 windows_fusion_vmx_processes "$vmx"
  unsetopt pipefail
  function /bin/ps { return 1; }
  expect_exit 1 windows_fusion_vmx_processes "$vmx"
)

# Keep signals and time entirely inside this subshell. A stopped process
# that survives TERM may receive KILL only after the same proof is repeated.
(
  source "$EXUVIA_HOME/libexec/windows-fusion.zsh"
  cat > "$temp/query" <<'MOCK'
#!/bin/zsh
[[ $1 != --check ]] || exit 0
[[ "$*" == '/mock.vmx Power query' ]] || exit 1
if [[ "$fake_power" == stalled ]]; then
  /bin/sleep 4
  touch "$MOCK_EXUVIA_ROOT/query-overran"
fi
print -r -- "$fake_power"
MOCK
  chmod +x "$temp/query"
  # Keep the new script's first launch outside the one-second power probe.
  "$temp/query" --check
  export EXUVIA_VMCLI_BIN="$temp/query" fake_power
  windows_fusion_app_running() { [[ "$service" == running ]]; }
  windows_fusion_vmx_processes() { print -r -- "$fake_pid"; }
  function /bin/kill {
    print -r -- "$*" >> "$temp/signals"
    [[ $1 != -KILL ]] || fake_pid=""
  }
  function /bin/sleep {
    (( SECONDS += $1 ))
    case "$change" in
      pid) fake_pid=90000002 ;;
      power) fake_power='PowerState: on' ;;
      ambiguous) fake_power=$'PowerState: off\nPowerState: unknown' ;;
      closed) service=closed ;;
      stalled) fake_power=stalled ;;
    esac
  }
  for change in pid power ambiguous closed stalled unchanged; do
    fake_pid=90000001
    fake_power='PowerState: off'
    service=running
    : > "$temp/signals"
    if [[ $change == unchanged ]]; then
      windows_fusion_clear_stopped_process /mock.vmx 1
      [[ $(<"$temp/signals") == $'-TERM 90000001\n-KILL 90000001' ]]
    else
      expect_exit 2 windows_fusion_clear_stopped_process /mock.vmx 1
      [[ $(<"$temp/signals") == '-TERM 90000001' ]]
    fi
  done
  [[ ! -e "$mock_root/query-overran" ]]
)

# Lease statements can wrap lines. A contradictory second field must not
# validate a stale or unrelated lease just because the first field matches.
(
  source "$EXUVIA_HOME/libexec/windows-fusion.zsh"
  EXUVIA_VMWARE_NAT_LEASES="$temp/isolated.leases"
  mac=00:50:56:aa:bb:cc
  started=$(/bin/date -u +%s)
  stamp=$(/bin/date -u '+%Y/%m/%d %H:%M:%S')
  fields="starts 1 $stamp; ends never; hardware ethernet $mac;"
  print -r -- "lease 192.0.2.20 { $fields binding state active; next binding state free; }" > "$EXUVIA_VMWARE_NAT_LEASES"
  [[ $(windows_fusion_lease_ip "$mac" "$started") == 192.0.2.20 ]]
  for field in 'starts 1 1999/01/01 00:01:00;' 'ends 1 1999/01/01 00:01:00;' \
      'hardware ethernet 01:23:45:67:89:ab;' $'binding\nstate backup;'; do
    print -r -- "lease 192.0.2.20 { $fields $field }" > "$EXUVIA_VMWARE_NAT_LEASES"
    expect_exit 1 windows_fusion_lease_ip "$mac" "$started"
  done
)

# Doctor consumes the verified golden-template manifest and resolves the exact
# snapshot UID through vmcli. Only unencrypted full clones are supported.
doctor_id=windows-doctor
new_run_for windows "$doctor_id" >/dev/null
# A partial or broken override must never fall back to a real installation.
expect_exit 2 env -u EXUVIA_VMCLI_BIN "$EXUVIA_HOME/bin/exuvia" doctor --run-id "$doctor_id" --host-only
expect_exit 2 env -u EXUVIA_VMRUN_BIN "$EXUVIA_HOME/bin/exuvia" doctor --run-id "$doctor_id" --host-only
expect_exit 2 env EXUVIA_VMCLI_BIN="$temp/missing" "$EXUVIA_HOME/bin/exuvia" doctor --run-id "$doctor_id" --host-only
ln -s "${EXUVIA_WINDOWS_TEMPLATE_VMX:h}" "$temp/template-link"
expect_exit 2 env EXUVIA_WINDOWS_TEMPLATE_VMX="${temp:A}/template-link/${EXUVIA_WINDOWS_TEMPLATE_VMX:t}" \
  "$EXUVIA_HOME/bin/exuvia" doctor --run-id "$doctor_id"
[[ ! -s "$mock_root/vmcli-commands" && ! -s "$mock_root/vmrun-commands" ]]
doctor=$(exuvia doctor --run-id "$doctor_id")
[[ "$doctor" == *'HYPERVISOR=VMware Fusion'* ]]
[[ "$doctor" == *'WINAPP_VERSION=0.5.0'* ]]
assert_file_contains "$mock_root/vmcli-commands" \
  "$EXUVIA_WINDOWS_TEMPLATE_VMX Snapshot query --format json"

bad_manifest="$state/template-manifest-windows.json.bad"
/bin/cp "$state/template-manifest-windows.json" "$bad_manifest"
/usr/bin/jq '.vmx_configuration_sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
  "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.clone_strategy = "linked"' "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
# Fusion provenance must be recorded. It is deliberately not compared against
# the installed build — that comparison is what made a Fusion auto-update
# invalidate an unchanged template — but a manifest that records nothing at all
# cannot support a report.
/usr/bin/jq '.fusion_bundle_version = ""' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq 'del(.fusion_build)' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.vmcli_full_clone_probe = "failed"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.snapshot_uid = "999"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.guest.uiProof.markerObserved = false' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
# The substrate gate stays closed: a payload the image did not bake, and the
# superseded schema-1 payload definition, are both stale manifests.
/usr/bin/jq '.provision.sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.provision.schema = "1"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/bin/mv "$bad_manifest" "$state/template-manifest-windows.json"
# An unavailable Keychain no longer blocks Windows. It used to, because every
# vmcli call streamed the Fusion encryption password; the golden VM is now
# unencrypted and doctor reads no Keychain item at all. Application-login
# aliases are unaffected and still checked by `exuvia secret`.
env MOCK_SECURITY_FAIL=1 "$EXUVIA_HOME/bin/exuvia" doctor --run-id "$doctor_id" >/dev/null

# A destination collision never conveys ownership, even on repeated explicit
# cleanup. A refused start must not become a cleanup_failed clone on retry.
conflict_id=windows-existing-destination
new_run_for windows "$conflict_id" >/dev/null
conflict_vmx=$(jq -er .vmx_path "$(state_path "$conflict_id")")
mkdir -p "${conflict_vmx:h}"
print -r -- keep > "$conflict_vmx"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia up --run-id "$conflict_id"
expect_exit 2 exuvia cleanup --run-id "$conflict_id"
expect_exit 2 exuvia cleanup --run-id "$conflict_id"
[[ $(<"$conflict_vmx") == keep && ! -e "$state/active/windows" ]]
jq -e '.status == "created"' "$(state_path "$conflict_id")" >/dev/null
expect_exit 1 /usr/bin/grep -Fq -- "$conflict_vmx" "$mock_root/vmcli-commands"

# A stale success marker cannot authorize the next clone operation.
stale_id=windows-stale-clone-marker
new_run_for windows "$stale_id" >/dev/null
update_state "$stale_id" '.clone_type = "full"'
expect_exit 2 exuvia up --run-id "$stale_id"
jq -e '.status == "created"' "$(state_path "$stale_id")" >/dev/null
[[ ! -e "$state/active/windows" && ! -e "$(jq -er .vm_dir "$(state_path "$stale_id")")" ]]
exuvia cleanup --run-id "$stale_id" >/dev/null

# A lock and timestamps alone cannot prove that a clone was created.
id=windows-unconfirmed-clone
new_run_for windows "$id" >/dev/null
update_state "$id" '.status = "cleanup_failed" | .session = {finished_at:.started_at}'
vmx=$(jq -er .vmx_path "$(state_path "$id")")
mkdir -p "${vmx:h}"
: > "$vmx"
print -r -- "$vmx" >> "$mock_root/vmcli-powered"
mock_platform_owner windows "$id"
: > "$mock_root/vmcli-commands"
expect_exit 2 exuvia cleanup --run-id "$id"
update_state "$id" '.session.vm_start_at = .started_at |
  .session.guest = {ready_at:.started_at, architecture:.expected_architecture, guest_version:"Windows 11 Pro"}'
expect_exit 2 exuvia cleanup --run-id "$id"
[[ ! -s "$mock_root/vmcli-commands" && $(<"$mock_root/vmcli-powered") == "$vmx" ]]
[[ $(<"$state/active/windows/owner") == "run:$id" ]]
mv "${vmx:h}" "$temp/foreign-vm"
: > "$mock_root/vmcli-powered"
exuvia cleanup --run-id "$id" >/dev/null

# Simulate another writer winning the VMX after mkdir and before the clone
# tool reports a collision. Even an exact, powered VMX is unconfirmed here.
cat > "$temp/vmcli-collision" <<'MOCK'
#!/bin/zsh
set -euo pipefail
if [[ $2 == Snapshot && $3 == Clone ]]; then
  target=$5
  [[ $target == "$MOCK_WINDOWS_VM_ROOT"/*/*.vmx && -d "${target:h}" && ! -e $target ]] || exit 64
  (
    print -r -- other-vm > "$target"
    print -r -- keep > "${target:h}/unknown-file"
    print -r -- "$target" >> "$MOCK_EXUVIA_ROOT/vmcli-powered"
  )
  exit 1
fi
exec "$EXUVIA_HOME/tests/mocks/vmcli" "$@"
MOCK
chmod +x "$temp/vmcli-collision"
for fault in MOCK_VMCLI_FAIL_PARTIAL MOCK_VMCLI_FAIL_CLONE collision; do
  partial_id=windows-reserved-${fault:l}
  new_run_for windows "$partial_id" >/dev/null
  partial_file=$(state_path "$partial_id")
  partial_vmx=$(jq -er .vmx_path "$partial_file")
  partial_dir=${partial_vmx:h}
  inject="$fault=1"
  [[ $fault != collision ]] || inject="EXUVIA_VMCLI_BIN=$temp/vmcli-collision"
  expect_exit 2 env "$inject" "$EXUVIA_HOME/bin/exuvia" up --run-id "$partial_id"
  jq -e '.status == "cleanup_failed" and .clone_type == null and .fusion_directory != null
    and (.blocked_reason | contains("clone"))' "$partial_file" >/dev/null
  # A controller killed before it handles the clone exit has no failure
  # message. Its pre-clone timestamp still gives no ownership of this VMX.
  if [[ $fault == MOCK_VMCLI_FAIL_CLONE ]]; then
    update_state "$partial_id" '.status = "starting" | del(.session.finished_at, .blocked_reason)'
  fi
  expect_exit 2 exuvia cleanup --run-id "$partial_id"
  expect_exit 2 exuvia down --run-id "$partial_id" --keep-on-failure
  [[ $(<"$state/active/windows/owner") == "run:$partial_id" ]]
  expect_exit 1 /usr/bin/grep -Fq -- "$partial_vmx Power" "$mock_root/vmcli-commands"
  if [[ $fault == collision ]]; then
    [[ $(<"$partial_vmx") == other-vm && $(<"$mock_root/vmcli-powered") == "$partial_vmx" ]]
    : > "$mock_root/vmcli-powered"
  fi

  # Return only the fixture's files. Now the original, empty reservation
  # can be removed, and the final inventory proof is still required.
  if [[ $fault != MOCK_VMCLI_FAIL_PARTIAL ]]; then
    [[ -s $partial_vmx ]]
    mv "$partial_vmx" "$temp/$partial_id.vmx"
  fi
  if [[ $fault != MOCK_VMCLI_FAIL_CLONE ]]; then
    [[ $(<"$partial_dir/unknown-file") == keep ]]
    mv "$partial_dir/unknown-file" "$temp/$partial_id.unknown"
  fi
  if [[ $fault == collision ]]; then
    print -r -- "$partial_vmx" > "$mock_root/vmrun-running"
    expect_exit 2 exuvia cleanup --run-id "$partial_id"
    [[ $(<"$state/active/windows/owner") == "run:$partial_id" ]]
    : > "$mock_root/vmrun-running"
  fi
  : > "$mock_root/vmrun-commands"
  exuvia cleanup --run-id "$partial_id" >/dev/null
  assert_file_contains "$mock_root/vmrun-commands" '-T fusion list'
  jq -e '.status == "deleted"' "$partial_file" >/dev/null
  [[ ! -e "$partial_dir" && ! -e "$state/active/windows" ]]
done

# Interrupt a powered clone while it waits for DHCP. The controller must
# finish its own cleanup before it reports termination to the caller.
interrupted_id=windows-interrupted
new_run_for windows "$interrupted_id" >/dev/null
interrupted_vmx=$(jq -er .vmx_path "$(state_path "$interrupted_id")")
MOCK_WINDOWS_FAIL_IP=1 EXUVIA_VM_TIMEOUT_SECONDS=30 \
  "$EXUVIA_HOME/bin/exuvia" up --run-id "$interrupted_id" > "$temp/interrupted.log" 2>&1 &
controller=$!
for attempt in {1..250}; do
  [[ $(<"$mock_root/vmcli-powered") == "$interrupted_vmx" ]] && break
  /bin/sleep 0.02
done
observed_powered=$(<"$mock_root/vmcli-powered")
kill -TERM "$controller"
rc=0
wait "$controller" || rc=$?
[[ $observed_powered == "$interrupted_vmx" && $rc == 143 ]]
[[ ! -e "${interrupted_vmx:h}" && ! -e "$state/active/windows" ]]
jq -e '.status == "deleted"' "$(state_path "$interrupted_id")" >/dev/null

# A stalled optional console screenshot must not delay startup rollback or
# inherit the clone lock. The bridge log remains available without the PNG.
id=$(new_run_for windows windows-console-stall)
cat > "$temp/capture" <<'MOCK'
#!/bin/zsh
if [[ "$*" == *'MKS captureScreenshot'* ]]; then
  [[ ! -d /dev/fd/0 ]] || touch "$MOCK_EXUVIA_ROOT/capture-inherited-lock"
  touch "$MOCK_EXUVIA_ROOT/capture-started"
  /bin/sleep 4
  touch "$MOCK_EXUVIA_ROOT/capture-overran"
fi
exec "$EXUVIA_HOME/tests/mocks/vmcli" "$@"
MOCK
chmod +x "$temp/capture"
expect_exit 2 env EXUVIA_VMCLI_BIN="$temp/capture" MOCK_WINDOWS_FAIL_BRIDGE=1 EXUVIA_SESSION_TIMEOUT_SECONDS=1 \
  "$EXUVIA_HOME/bin/exuvia" up --run-id "$id"
[[ -f "$mock_root/capture-started" && ! -e "$mock_root/capture-inherited-lock" && ! -e "$mock_root/capture-overran" ]]
[[ ! -e "$state/active/windows" && ! -e "$(result_for "$id")/evidence/windows-console.png" ]]
jq -e '.status == "deleted"' "$(state_path "$id")" >/dev/null

# Empty reservations and confirmed full clones can be rolled back.
typeset -A faults
faults=(
  MOCK_VMCLI_FAIL_BEFORE_CLONE clone
  MOCK_VMCLI_FAIL_START start
  MOCK_WINDOWS_FAIL_IP IP
  MOCK_WINDOWS_AMBIGUOUS_IP IP
  MOCK_WINDOWS_INACTIVE_LEASE IP
  MOCK_WINDOWS_DUPLICATE_LEASE_STATE IP
  MOCK_WINDOWS_FUTURE_LEASE IP
  MOCK_WINDOWS_TEMPLATE_IDENTITY_REUSED IP
  MOCK_WINDOWS_SSH_FAIL OpenSSH
  MOCK_WINDOWS_FAIL_BRIDGE InteractiveToken
  MOCK_WINDOWS_EXPIRED_LOGON 'did not match the active admin console session'
  MOCK_WINDOWS_FAIL_SESSION InteractiveToken
  MOCK_WINDOWS_OCCUPIED_STAGING helpers
  MOCK_WINDOWS_HELPER_UPLOAD_FAIL helpers
  MOCK_WINDOWS_HELPER_PARTIAL helpers
  MOCK_WINDOWS_CORRUPT_HELPER helpers
  MOCK_WINDOWS_HELPER_STALL helpers
  MOCK_WINDOWS_HELPER_WRONG_PATH helpers
  MOCK_WINDOWS_HELPER_TUPLE helpers
  MOCK_WINDOWS_FAIL_SYSTEM readiness
  MOCK_WINDOWS_SYSTEM_TUPLE readiness
  MOCK_VMRUN_FAIL_TOOLS 'VMware Tools'
  MOCK_WINDOWS_UNSUPPORTED_GUEST_ARCH ARM64
  MOCK_WINDOWS_DROP_TYPED_TEXT per-clone
  MOCK_WINDOWS_FAIL_VARIANCE per-clone
  MOCK_READINESS_SAMPLED_COLORS per-clone
  MOCK_WRONG_PNG_SIZE per-clone
  MOCK_INVALID_PNG_DATA per-clone
  MOCK_READINESS_BAD_PID per-clone
  MOCK_READINESS_BAD_VALUE per-clone
  MOCK_READINESS_LAUNCH_FAIL per-clone
  MOCK_READINESS_LAUNCH_PID per-clone
  MOCK_READINESS_WRONG_SESSION per-clone
  MOCK_WINDOWS_AMBIGUOUS per-clone
)
for fault expected in ${(kv)faults}; do
  id="windows-fault-${fault:l}"
  new_run_for windows "$id" >/dev/null
  : > "$mock_root/windows-bridge-requests"
  : > "$mock_root/ssh-windows-commands"
  : > "$mock_root/windows-argv-lines"
  ssh_timeout=$EXUVIA_SSH_TIMEOUT_SECONDS
  case $fault in
    MOCK_WINDOWS_SSH_FAIL|MOCK_WINDOWS_HELPER_STALL) ssh_timeout=1 ;;
  esac
  expect_exit 2 env EXUVIA_SSH_TIMEOUT_SECONDS="$ssh_timeout" EXUVIA_SESSION_TIMEOUT_SECONDS=1 \
    "$fault=1" "$EXUVIA_HOME/bin/exuvia" up --run-id "$id"
  file=$(state_path "$id")
  [[ $(/usr/bin/jq -r .status "$file") == deleted ]]
  [[ $(/usr/bin/jq -r .blocked_reason "$file") == *"$expected"* ]]
  if [[ "$expected" == IP ]]; then
    [[ ! -s "$mock_root/ssh-windows-commands" ]]
  elif [[ "$expected" == helpers ]]; then
    if [[ "$fault" == MOCK_WINDOWS_HELPER_STALL ]]; then
      [[ -s "$mock_root/helper-upload.pid" ]]
      jq -e --arg dir "C:\\ProgramData\\exuvia\\runs\\$id\\helpers\\" '
        (.guest_paths // [.files[].guest_path]) == [$dir + "bridge-client.ps1", $dir + "install-artifact.ps1"]
      ' "$(result_for "$id")/windows-helpers-blocked.json" >/dev/null
      if kill -0 "$(<"$mock_root/helper-upload.pid")" 2>/dev/null; then
        print -u2 'Helper upload survived an SCP timeout'
        exit 1
      fi
    fi
    [[ ! -s "$mock_root/windows-bridge-requests" && ! -e "$(result_for "$id")/windows-helpers-ready.json" ]]
    /usr/bin/jq -e '.windows_runtime_helpers == null' "$file" >/dev/null
  elif [[ "$fault" == MOCK_WINDOWS_FAIL_BRIDGE || "$fault" == MOCK_WINDOWS_EXPIRED_LOGON ]]; then
    blocked=$(result_for "$id")
    assert_file_contains "$blocked/windows-bridge.log" 'InteractiveToken health exit 1'
    assert_file_contains "$blocked/windows-console.json" '"taskState":"Ready"'
    # A one-second wait needs only the final diagnostic, even after several attempts.
    [[ $(grep -cF 'Get-ScheduledTaskInfo' "$mock_root/windows-argv-lines") -eq 1 ]]
    if [[ "$fault" == MOCK_WINDOWS_EXPIRED_LOGON ]]; then
      # The final snapshot still records expiry. A second quick failure
      # alone must never trigger the five-second early exit.
      assert_file_contains "$blocked/windows-console.json" '"passwordExpired":true'
    fi
    [[ -s "$blocked/evidence/windows-console.png" ]]
  elif [[ "$fault" == MOCK_READINESS_LAUNCH_FAIL ]]; then
    assert_file_contains "$(result_for "$id")/windows-ui-readiness.log" 'FAILED_STEP=launch-fixture'
  elif [[ "$fault" == MOCK_WINDOWS_FAIL_VARIANCE || "$fault" == MOCK_READINESS_SAMPLED_COLORS ]]; then
    blocked=$(result_for "$id")
    [[ ! -e "$blocked/windows-capture-ready.json" && ! -e "$blocked/windows-ui-ready.json" ]]
    if [[ "$fault" == MOCK_WINDOWS_FAIL_VARIANCE ]]; then
      assert_file_contains "$blocked/windows-pixel-variance.stderr.log" 'Screenshot is visually blank.'
      assert_file_contains "$blocked/windows-ui-readiness.log" 'FAILED_STEP=pixel-variance'
    else
      assert_file_contains "$blocked/windows-ui-readiness.log" 'FAILED_STEP=pixel-variance-schema'
    fi
  fi
  clone_dir=$(/usr/bin/jq -r .vm_dir "$file")
  [[ ! -e "$clone_dir" ]]
  [[ ! -e "$state/active/windows" ]]
done

# A helper that lands with contents other than the working-tree source is a run
# that would silently test stale code, so it is BLOCKED rather than warned about.
stale_id=windows-helper-stale
new_run_for windows "$stale_id" >/dev/null
expect_exit 2 env MOCK_WINDOWS_HELPER_STALE=bridge-client.ps1 \
  "$EXUVIA_HOME/bin/exuvia" up --run-id "$stale_id"
[[ $(/usr/bin/jq -r .blocked_reason "$(state_path "$stale_id")") == *helpers* ]]
[[ ! -e "$(/usr/bin/jq -r .vm_dir "$(state_path "$stale_id")")" ]]

# The runner is the one helper whose guest path is baked into the scheduled
# task. When the image's copy already matches the working tree there is nothing
# to replace, so a read-only guest path is irrelevant and the run proceeds.
readonly_ok_id=windows-runner-readonly-current
new_run_for windows "$readonly_ok_id" >/dev/null
: > "$mock_root/guest-helper-checks"
: > "$mock_root/guest-readonly-cleared"
: > "$mock_root/scp-commands"
env MOCK_WINDOWS_RUNNER_READONLY=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$readonly_ok_id" >/dev/null
[[ $(<"$mock_root/guest-helper-checks") == $'prepare\nverify' ]]
[[ ! -s "$mock_root/guest-readonly-cleared" && $(<"$mock_root/scp-commands") != *'interactive-runner.ps1'* ]]
/usr/bin/jq -e '
  [.helpers[] | select(.source == "interactive-runner.ps1")]
  | length == 1 and .[0].placement == "fixed"
' "$(result_for "$readonly_ok_id")/windows-helpers-ready.json" >/dev/null
exuvia down --run-id "$readonly_ok_id" >/dev/null

# When it differs, it is replaced in place. The image's copy came off the tools
# ISO carrying the read-only attribute, which blocks the write until cleared —
# so clearing it is what makes an edit to the runner reach a run at all.
: > "$mock_root/guest-readonly-cleared"
: > "$mock_root/guest-helper-checks"
: > "$mock_root/scp-commands"
replace_id=windows-runner-replaced
new_run_for windows "$replace_id" >/dev/null
env MOCK_WINDOWS_RUNNER_STALE=1 MOCK_WINDOWS_RUNNER_READONLY=1 \
  "$EXUVIA_HOME/bin/exuvia" up --run-id "$replace_id" >/dev/null
[[ $(<"$mock_root/guest-helper-checks") == $'prepare\nverify' ]]
assert_file_contains "$mock_root/guest-readonly-cleared" 'interactive-runner.ps1'
assert_file_contains "$mock_root/scp-commands" \
  "$EXUVIA_HOME/libexec/guest/windows/interactive-runner.ps1"
[[ $(grep -cF -- '/libexec/guest/windows/' "$mock_root/scp-commands") -eq 2 ]]
assert_file_contains "$mock_root/scp-commands" ':C:/ProgramData/exuvia/interactive-runner.ps1'
/usr/bin/jq -e '
  [.helpers[] | select(.source == "interactive-runner.ps1")] | length == 1
' "$(result_for "$replace_id")/windows-helpers-ready.json" >/dev/null
exuvia down --run-id "$replace_id" >/dev/null

ready_id=windows-ready
new_run_for windows "$ready_id" >/dev/null
: > "$mock_root/scp-commands"
: > "$mock_root/windows-bridge-requests"
: > "$mock_root/windows-argv-lines"
: > "$mock_root/ssh-windows-commands"
MOCK_WINDOWS_CONCURRENT_SYSTEM=1 exuvia up --run-id "$ready_id" >/dev/null
# The early inventory must overlap shipping, then retry after console health.
[[ $(<"$mock_root/probed-system") == $'StartPending\nRunning' ]]
# A five-second budget must not become four before the first SSH request.
[[ $(grep -A1 -m1 -x -- '-TimeoutMs' "$mock_root/windows-argv-lines") == $'-TimeoutMs\n5000' ]]
assert_file_contains "$mock_root/ssh-windows-commands" 'cmd.exe /d /c exit 0'

# Every run-time helper is proven by guest hash readback before the bridge —
# which executes one of them — is first called. The two the host addresses
# itself live in a directory the session creates and therefore owns; the runner
# stays at the path the scheduled task names.
/usr/bin/jq -e '
  .schema == 2 and .verified == "guest-sha256-readback"
  and (.helpers | length == 3)
  and ([.helpers[].source] | sort == ["bridge-client.ps1","install-artifact.ps1","interactive-runner.ps1"])
  and (.helpers | all(.sha256 | test("^[0-9a-f]{64}$")))
  and ([.helpers[] | select(.placement == "run-owned") | .guest_path]
       | all(startswith("C:\\ProgramData\\exuvia\\runs\\")))
  and ([.helpers[] | select(.source == "interactive-runner.ps1") | .guest_path]
       == ["C:\\ProgramData\\exuvia\\interactive-runner.ps1"])
' "$(result_for "$ready_id")/windows-helpers-ready.json" >/dev/null
/usr/bin/jq -e '.windows_runtime_helpers | length == 3' "$(state_path "$ready_id")" >/dev/null
[[ $(grep -cF -- ":C:/ProgramData/exuvia/runs/$ready_id/helpers" "$mock_root/scp-commands") -eq 1 ]]
assert_file_contains "$mock_root/scp-commands" \
  " -- $EXUVIA_HOME/libexec/guest/windows/bridge-client.ps1 $EXUVIA_HOME/libexec/guest/windows/install-artifact.ps1 "
for helper in bridge-client.ps1 install-artifact.ps1; do
  assert_file_contains "$mock_root/scp-commands" \
    "$EXUVIA_HOME/libexec/guest/windows/$helper"
  [[ $(/usr/bin/jq -r --arg helper "$helper" \
    '.helpers[] | select(.source == $helper) | .sha256' \
    "$(result_for "$ready_id")/windows-helpers-ready.json") \
    == $(/usr/bin/shasum -a 256 -- "$EXUVIA_HOME/libexec/guest/windows/$helper" | /usr/bin/awk '{print $1}') ]]
done
# Nothing is written to the top of C:\ProgramData\exuvia, which an unelevated
# session cannot write. The runner matched, so it was never re-uploaded.
expect_exit 1 /usr/bin/grep -Eq 'C:/ProgramData/exuvia/[A-Za-z-]+\.ps1' "$mock_root/scp-commands"
ready_file=$(state_path "$ready_id")
ready_result=$(result_for "$ready_id")
# Sampling runs inside the verified interactive task. The host still pulls
# and decodes the captured image, without pushing or running another script.
expect_exit 1 /usr/bin/grep -Fq 'prove-image.ps1' "$mock_root/scp-commands" "$mock_root/windows-argv-lines"
assert_file_contains "$mock_root/scp-commands" "C:/ProgramData/exuvia/runs/$ready_id/readiness.png"
[[ -f "$ready_result/windows-pixel-variance.stderr.log" ]]
# The OS probe runs in parallel. Readiness must include the final UI proof.
last_gate=$(/usr/bin/stat -f %m "$ready_result/windows-capture-ready.json")
/usr/bin/jq -e --argjson last_gate "$last_gate" '
  .status == "running" and .clone_type == "full" and .session.vm_start_at
  and (.session.guest.ready_at | fromdateiso8601) >= $last_gate
  and (.session.guest | .ready_at and .architecture == "arm64"
    and .guest_session == "interactive-console" and .ui_driver_version == "0.5.0"
    and .fusion.guest_tools_version == "13.0.0"
    and .fusion.guest_build == "26100" and .fusion.guest_update_level == "1742")
  and .windows_hwnd == null and .windows_window_title == null and .windows_app == null
' "$ready_file" >/dev/null
/usr/bin/jq -e '
  .success == true and .session.sessionId == .session.activeConsoleSessionId
  and .output.pipeFirstInstance == true and .output.pipeRejectRemoteClients == true
  and .output.pipeInstances == 1 and (.output.pipeAclSids | length == 2)
' "$ready_result/windows-bridge-ready.json" >/dev/null
/usr/bin/jq -e '.architecture == "arm64" and .toolsStatus == "Running"' \
  "$ready_result/windows-system-ready.json" >/dev/null
/usr/bin/jq -e '
  .success == true and .command == "readiness"
  and .data.launch.filePath == "C:\\ProgramData\\exuvia\\runs\\template\\apps\\notepad.exe"
  and .data.launch.processId == 5150 and .data.screenshot.processId == .data.launch.processId
  and .data.input_proof.click == true and .data.input_proof.send_input == true
  and .data.input_proof.unlocked_console == true
  and .data.input_proof.marker_observed == true
  and .data.input_proof.nonblank == true
  and .data.input_proof.pixel_variance == true
  and .data.screenshot.width == 1426 and .data.screenshot.height == 893
  and (.data.ui_elements | length > 0)
' "$ready_result/windows-ui-ready.json" >/dev/null
/usr/bin/jq -e '
  .nonblank == true and .sampledColors > 1 and .width == 1426 and .height == 893
' "$ready_result/windows-capture-ready.json" >/dev/null
[[ $(/usr/bin/stat -f %z "$ready_result/evidence/windows-readiness.png") -ge 1024 ]]
jq -se --arg run "$ready_id" 'map(.action) == ["health", "readiness"] and .[1].arguments == [$run]' \
  "$mock_root/windows-bridge-requests" >/dev/null
[[ $(<"$mock_root/windows-argv-lines") != *'Stop-Process'* ]]
assert_file_contains "$mock_root/winapp-commands" \
  "send-keys exuvia windows per-run proof $ready_id --verbatim --via send-input -w 0x00123456 --json"
assert_file_contains "$mock_root/winapp-commands" \
  "wait-for Text editor -w 0x00123456 --value exuvia windows per-run proof $ready_id --timeout 5000 --json"
assert_file_contains "$mock_root/winapp-commands" \
  'get-value Text editor -w 0x00123456 --json'
ready_vmx=$(/usr/bin/jq -r .vmx_path "$ready_file")
ready_vm=$(/usr/bin/jq -r .vm_name "$ready_file")
assert_file_contains "$mock_root/vmrun-commands" \
  '-T fusion list'
assert_file_contains "$mock_root/vmcli-commands" \
  "$EXUVIA_WINDOWS_TEMPLATE_VMX Snapshot Clone 42 $ready_vmx $ready_vm"
assert_file_contains "$mock_root/vmcli-commands" "$ready_vmx Power Start --soft"
expect_exit 1 /usr/bin/grep -Eq -- '(^| )(-l|--linked)( |$)' "$mock_root/vmcli-commands"
expect_exit 1 /usr/bin/grep -Eq -- '(^| )-(vp|gu|gp)( |$)' "$mock_root/vmcli-commands"
expect_exit 1 /usr/bin/grep -Fq -- 'available-secret' "$mock_root/vmcli-commands"
expect_exit 1 /usr/bin/grep -Eqv -- '^-T fusion list$' "$mock_root/vmrun-commands"
[[ ! -e "$mock_root/security-args" ]]
[[ $(<"$state/active/windows/owner") == "run:$ready_id" ]]

# Replacing the clone directory with a same-named one does not transfer
# ownership. Refuse even a power query until the original is restored.
directory_id=$(jq -ce .fusion_directory "$ready_file")
start_time=$(jq -ce .start_requested_at "$ready_file")
update_state "$ready_id" '.fusion_delete_directory = [.fusion_directory.dev, .fusion_directory.ino]'
expect_exit 2 exuvia cleanup --run-id "$ready_id"
update_state "$ready_id" 'del(.fusion_delete_directory) | .fusion_directory |= [.dev, .ino]'
expect_exit 2 exuvia cleanup --run-id "$ready_id"
[[ -f "$ready_vmx" && $(<"$state/active/windows/owner") == "run:$ready_id" ]]
update_state "$ready_id" 'del(.fusion_directory)'
expect_exit 2 exuvia down --run-id "$ready_id"
# Removing the request timestamp cannot exempt a clone from directory
# identity checks, even when the full-clone receipt remains.
update_state "$ready_id" 'del(.start_requested_at)'
expect_exit 2 exuvia down --run-id "$ready_id"
update_state "$ready_id" ".fusion_directory = $directory_id | .start_requested_at = $start_time"
mv "${ready_vmx:h}" "$temp/held-vm"
mkdir "${ready_vmx:h}"
print -r -- replacement > "$ready_vmx"
expect_exit 2 exuvia down --run-id "$ready_id"
expect_exit 1 /usr/bin/grep -Fq -- "$ready_vmx Power query" "$mock_root/vmcli-commands"
[[ $(<"$ready_vmx") == replacement && $(<"$state/active/windows/owner") == "run:$ready_id" ]]
mv "${ready_vmx:h}" "$temp/refused-vm"
mv "$temp/held-vm" "${ready_vmx:h}"

# A bad diagnostics destination cannot redirect output or strand a guest.
print -r -- unchanged > "$temp/foreign-log"
ln -s "$temp/foreign-log" "$ready_result/cleanup.log"
exuvia down --run-id "$ready_id" >/dev/null
[[ $(<"$temp/foreign-log") == unchanged ]]
[[ $(/usr/bin/jq -r .status "$ready_file") == deleted ]]
[[ ! -e "${ready_vmx:h}" && ! -e "$state/active/windows" ]]
assert_file_contains "$mock_root/vmcli-commands" \
  "$ready_vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmcli-commands" "$ready_vmx Power query"
expect_exit 1 /usr/bin/grep -Fxq "$ready_vmx" "$mock_root/vmrun-running"
expect_exit 1 /usr/bin/grep -Fxq "$ready_vmx" "$mock_root/vmcli-powered"

# Installer dispatch is deterministic: MSI and portable EXE only, safe app
# token, and PE arm64/x64 metadata with x64 explicitly marked as emulation.
exe="$temp/Fixture.exe"
msi="$temp/fixture.msi"
msix="$temp/fixture.msix"
appx="$temp/fixture.appx"
zip="$temp/fixture.zip"
unknown="$temp/fixture.bin"
for artifact in "$exe" "$msi" "$msix" "$appx" "$zip" "$unknown"; do
  print -r -- fixture > "$artifact"
done

# Only start uses the exclusive slot reserved by helper setup. A retry
# prepares a different destination, even with an identical source file.
new_run_for windows windows-prepared-start >/dev/null
: > "$mock_root/guest-artifact-uploads"
MOCK_WINDOWS_FAIL_STAGING=1 exuvia start --run-id windows-prepared-start --artifact "$msi" >/dev/null
exuvia install --run-id windows-prepared-start --artifact "$msi" >/dev/null
(( $(sort -u "$mock_root/guest-artifact-uploads" | wc -l) == 2 ))
# An MSI log pull runs after the installer has exited. It cannot authorize
# publishing a receipt if the recorded installation has since changed.
cat > "$temp/changed-install" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "${@[-2]}" == *'/install/msiexec.log' ]]; then
  jq '.application.started_at = "2024-01-01T00:00:00Z"' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
fi
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
chmod +x "$temp/changed-install"
record=$(state_path windows-prepared-start)
cp "$(result_for windows-prepared-start)/install/artifact.sha256" "$temp/first-receipt"
print -r -- replacement > "$temp/replacement.msi"
expect_exit 2 env EXUVIA_SCP_BIN="$temp/changed-install" record="$record" \
  "$EXUVIA_HOME/bin/exuvia" install --run-id windows-prepared-start --artifact "$temp/replacement.msi"
jq -e '.application | .status == "installing" and .installer_exited and .started_at == "2024-01-01T00:00:00Z"' "$record" >/dev/null
cmp "$temp/first-receipt" "$(result_for windows-prepared-start)/install/artifact.sha256"
exuvia down --run-id windows-prepared-start >/dev/null

install_id=windows-install
new_run_for windows "$install_id" >/dev/null
exuvia up --run-id "$install_id" >/dev/null
: > "$mock_root/scp-commands"
: > "$mock_root/ssh-windows-commands"
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture
mock_pe "$exe" arm64 dll
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture
[[ ! -s "$mock_root/ssh-windows-commands" && ! -s "$mock_root/scp-commands" ]]
mock_pe "$exe" arm64
MOCK_WINDOWS_FAIL_STAGING=1 expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture
[[ ! -s "$mock_root/scp-commands" ]]
: > "$mock_root/ssh-windows-commands"
exe_output=$(exuvia install --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture)
(( $(wc -l < "$mock_root/ssh-windows-commands") == 2 )) # staging and install
[[ $(grep -c '^INSTALLED_APP=' <<< "$exe_output") == 1 && "$exe_output" != *$'\r'* ]]
[[ "$exe_output" == *'INSTALLED_APP=C:\ProgramData\exuvia\runs\windows-install\apps\ExuviaFixture.exe'* ]]
/usr/bin/jq -e '.application.status == "installed" and
  (.application.installation | .artifact_type == "portable-exe" and .architecture == "arm64" and .x64_emulated == false)' \
  "$(state_path "$install_id")" >/dev/null
# A portable EXE runs no Windows Installer transaction and therefore has no log.
[[ ! -e "$(result_for "$install_id")/install/msiexec.log" ]]
# A hard kill after the MSI log arrives can leave a hidden staging file.
# A successful retry must not hide that file from the credential purge.
cat > "$temp/interrupted-msi" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "${@[-2]}" == *'/install/msiexec.log' ]]; then
  [[ $PPID == "$MOCK_CONTROLLER_PID" ]] || exit 1
  print 'interrupted-msi-diagnostic' > "${@[-1]}"
  kill -KILL "$MOCK_CONTROLLER_PID"
  exit 0
fi
exec "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
MOCK
chmod +x "$temp/interrupted-msi"
rc=0
EXUVIA_SCP_BIN="$temp/interrupted-msi" /bin/zsh -c 'export MOCK_CONTROLLER_PID=$$; exec "$@"' test \
  "$EXUVIA_HOME/bin/exuvia" install --run-id "$install_id" --artifact "$msi" >/dev/null || rc=$?
[[ $rc == 137 ]]
grep -RFq interrupted-msi-diagnostic "$(result_for "$install_id")/crashes"
: > "$mock_root/windows-argv-lines"
: > "$mock_root/scp-commands"
msi_output=$(exuvia install --run-id "$install_id" --artifact "$msi")
[[ $(grep -c '^INSTALLED_APP=' <<< "$msi_output") == 1 && "$msi_output" != *$'\r'* ]]
[[ "$msi_output" == *'INSTALLED_APP=C:\Program Files\Exuvia Fixture\ExuviaFixture.exe'* ]]
expect_exit 1 /usr/bin/grep -Fxq -- '-AppName' "$mock_root/windows-argv-lines"
# An MSI install retains the verbose Windows Installer log beside install.txt.
# Status 0 alone cannot say whether a component was skipped, and the previous
# blocked run had no log to answer that with.
[[ -f "$(result_for "$install_id")/install/msiexec.log" ]]
assert_file_contains "$mock_root/scp-commands" \
  'C:/ProgramData/exuvia/runs/windows-install/install/msiexec.log'
MOCK_WINDOWS_PE_ARCH=x64 expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture
mock_pe "$exe" x64
expect_exit 2 env MOCK_WINDOWS_PE_ARCH=x86_64 "$EXUVIA_HOME/bin/exuvia" install \
  --run-id "$install_id" --artifact "$exe" --app-name ExuviaFixture
jq -e '.application | .status == "installing" and .installer_exited and .previous.token' "$(state_path "$install_id")" >/dev/null
env MOCK_WINDOWS_PE_ARCH=x64 "$EXUVIA_HOME/bin/exuvia" install --run-id "$install_id" \
  --artifact "$exe" --app-name ExuviaFixture >/dev/null
/usr/bin/jq -e '.application.status == "installed" and
  (.application.installation | .architecture == "x64" and .x64_emulated == true)' \
  "$(state_path "$install_id")" >/dev/null
for artifact in "$msix" "$appx" "$zip" "$unknown"; do
  : > "$mock_root/scp-commands"
  expect_exit 2 exuvia install --run-id "$install_id" --artifact "$artifact" --app-name ExuviaFixture
  [[ ! -s "$mock_root/scp-commands" ]]
done
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name '--quiet'
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe"

# Launch and identify the window in one console task. No-wait exec still
# works. A wrong process or ambiguity must never publish a window identity.
token='C:\ProgramData\exuvia\runs\windows-install\apps\ExuviaFixture.exe'
launch=(exuvia ui --run-id "$install_id" --timeout 60 -- app launch "$token" --json)
"${launch[@]}" | jq -e '.data.processId == 5150 and .data.hwnd == null' >/dev/null
for patch in '{"output":{"filePath":"wrong.exe"}}' '{"output":{"filePath":null}}' \
  '{"output":{"processId":1.5}}' '{"session":null}' '{"session":{"activeConsoleSessionId":2}}'; do
  MOCK_LAUNCH_PATCH="$patch" expect_exit 2 "${launch[@]}"
done
MOCK_LAUNCH_WINDOW_PID=987 expect_exit 2 "${launch[@]}" --wait-until-ready
MOCK_LAUNCH_WINDOW_COUNT=2 expect_exit 2 "${launch[@]}" --wait-until-ready
jq -e '.windows_hwnd == null' "$(state_path "$install_id")" >/dev/null
: > "$mock_root/windows-bridge-requests"
"${launch[@]}" --wait-until-ready | jq -e '.data.hwnd == "0x00123456" and .data.processId == 5150' >/dev/null
jq -se --arg token "$token" 'length == 1 and .[0].action == "launch" and .[0].arguments == [$token]' \
  "$mock_root/windows-bridge-requests" >/dev/null
jq -se 'length == 3 and .[1].window_count == 2 and all(.[][]; type == "number")' \
  "$(result_for "$install_id")/windows-launch-probes.jsonl" >/dev/null

# A no-wait relaunch loses the first instance's HWND. Neither an unscoped
# inventory nor a same-title observation of that process can restore it.
MOCK_LAUNCH_PATCH='{"output":{"processId":7777}}' "${launch[@]}" >/dev/null
jq -e '.application.status == "launched" and .application.launch.app == "7777"
  and .windows_hwnd == null and .windows_app == null' "$(state_path "$install_id")" >/dev/null
exuvia ui --run-id "$install_id" -- list-windows --json >/dev/null
expect_exit 2 exuvia ui --run-id "$install_id" -- see --app ExuviaFixture --path 'C:\Temp\old.png' --json
: > "$mock_root/windows-bridge-requests"
expect_exit 2 exuvia ui --run-id "$install_id" -- invoke SubmitButton --json
[[ ! -s "$mock_root/windows-bridge-requests" ]]
: > "$mock_root/windows-bridge-requests"
exuvia ui --run-id "$install_id" --timeout 90 -- app launch "$token" --wait-until-ready --json \
  | jq -e '.data.hwnd == "0x00123456" and .data.processId == 5150' >/dev/null
jq -se 'map(.action) == ["exec", "winapp"] and .[1].arguments == ["list-windows","-a","5150","--json"]' \
  "$mock_root/windows-bridge-requests" >/dev/null

# Common `see` is one exact HWND across list, inspect, and screenshot. The
# normalized snapshot preserves WinApp v0.5 data and exposes exactly one
# actionable AutomationId-based password field.
before=$(wc -l < "$mock_root/ssh-windows-commands")
snapshot=$(exuvia ui --run-id "$install_id" -- see --app ExuviaFixture \
  --window-title 'Exuvia Fixture' --path 'C:\Temp\fixture.png' --json)
[[ $(( $(wc -l < "$mock_root/ssh-windows-commands") - before )) == 1 ]]
MOCK_SHOT_HWND=0x9 expect_exit 2 exuvia ui --run-id "$install_id" -- see --app ExuviaFixture \
  --window-title 'Exuvia Fixture' --path 'C:\Temp\other.png' --json
expect_exit 2 exuvia ui --run-id "$install_id" -- see --app ExuviaFixture \
  --window-title 'Other' --path 'C:\Temp\other.png' --json
print -r -- "$snapshot" | /usr/bin/jq -e '
  .success == true and .command == "see"
  and .data.windows[0].hwnd == "0x00123456"
  and .data.screenshot.hwnd == "0x00123456"
  and .data.screenshot.filePath == "C:\\Temp\\fixture.png"
  and .data.screenshot.width == 1426 and .data.screenshot.height == 893
  and ([.data.ui_elements[] | select(
    .id == "PasswordInput" and .automation_id == "PasswordInput"
    and .role_description == "secure text field" and .is_actionable == true
  )] | length == 1)
' >/dev/null
[[ $(/usr/bin/jq -r .windows_hwnd "$(state_path "$install_id")") == 0x00123456 ]]
print -r -- "$snapshot" > "$(result_for "$install_id")/evidence/login-form.json"
listed=$(exuvia ui --run-id "$install_id" -- list-windows -a ExuviaFixture --json)
print -r -- "$listed" | /usr/bin/jq -e '.data.windows | type == "array" and length == 1' >/dev/null
invoked=$(exuvia ui --run-id "$install_id" -- invoke SubmitButton --json)
print -r -- "$invoked" | /usr/bin/jq -e '.success == true and .data.action == "invoke"' >/dev/null

# Secrets enter only through stdin and the interactive UIA ValuePattern pipe.
# Secret-bearing runs purge/omit Windows event, WER, crash, app, command-line,
# and verbose Windows Installer evidence.
secret_result=$(result_for "$install_id")
mkdir -p "$secret_result/crashes"
for relative in logs/windows-application-events.json logs/windows-error-reporting.json \
  logs/windows-application-events.stderr.log logs/windows-error-reporting.stderr.log \
  logs/app-events.json logs/process-command-lines.json crashes/fixture.dmp \
  install/msiexec.log; do
  print -r -- sensitive-placeholder > "$secret_result/$relative"
done
sentinel='windows secret snow-雪 $dollars "quotes"'
secret_output=$(env MOCK_EXUVIA_VALUE="$sentinel" "$EXUVIA_HOME/bin/exuvia" secret type \
  --run-id "$install_id" --name fixture.password --app ExuviaFixture \
  --snapshot evidence/login-form.json --element-id PasswordInput)
[[ "$secret_output" == PASS ]]
print -r -- "$sentinel" | /usr/bin/shasum -a 256 | /usr/bin/cmp -s - "$mock_root/windows-secret-stdin.sha256"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/windows-secret-argv"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/windows-bridge-requests"
[[ $(/usr/bin/jq -r .credentials.status "$(state_path "$install_id")") == pending ]]
expect_exit 1 /usr/bin/grep -RFq interrupted-msi-diagnostic "$secret_result"
for relative in logs/windows-application-events.json logs/windows-error-reporting.json \
  logs/windows-application-events.stderr.log logs/windows-error-reporting.stderr.log \
  logs/app-events.json logs/process-command-lines.json crashes install/msiexec.log; do
  [[ ! -e "$secret_result/$relative" ]]
done
exuvia secret clear --run-id "$install_id" --app ExuviaFixture \
  --snapshot evidence/login-form.json --element-id PasswordInput >/dev/null
[[ $(/usr/bin/jq -r .credentials.status "$(state_path "$install_id")") == cleared ]]

# If the caller disappears before receiving confirmation, clear the field
# just as for a failed or uncertain bridge response.
: > "$mock_root/windows-secret-clear-argv"
python3 - "$EXUVIA_HOME/bin/exuvia" "$install_id" <<'PY'
import os, subprocess, sys
reader, writer = os.pipe()
os.close(reader)
try:
    proc = subprocess.run([sys.argv[1], "secret", "type", "--run-id", sys.argv[2],
                           "--name", "fixture.password", "--app", "ExuviaFixture",
                           "--snapshot", "evidence/login-form.json", "--element-id", "PasswordInput"],
                          stdout=writer, stderr=subprocess.PIPE, timeout=15)
    assert proc.returncode == 2 and b"panicked" not in proc.stderr, proc.returncode
finally:
    os.close(writer)
PY
[[ -s "$mock_root/windows-secret-clear-argv" ]]
jq -e '.credentials.status == "cleared"' "$(state_path "$install_id")" >/dev/null

: > "$mock_root/ssh-windows-commands"
exuvia collect --run-id "$install_id" --app ExuviaFixture >/dev/null
[[ -f "$secret_result/logs/sensitive-evidence-skipped.txt" ]]
expect_exit 1 /usr/bin/grep -Eq 'Get-WinEvent|Windows\\\\WER' "$mock_root/ssh-windows-commands"
[[ ! -e "$secret_result/logs/windows-application-events.json" ]]
[[ ! -e "$secret_result/logs/windows-error-reporting.json" ]]
exuvia cleanup --run-id "$install_id" >/dev/null

# A failed or mismatched delivery acknowledgement cannot be repaired
# by a second request. No clear can exclude a later delivery.
for fault in MOCK_WINDOWS_SECRET_TYPE_FAIL MOCK_WINDOWS_WRONG_SECRET_ACK; do
  unsafe_id="windows-$fault"
  : > "$mock_root/windows-secret-clear-argv"
  new_run_for windows "$unsafe_id" >/dev/null
  exuvia up --run-id "$unsafe_id" >/dev/null
  update_state "$unsafe_id" '.windows_app = "ExuviaFixture" | .windows_hwnd = "0x00123456" | .windows_window_title = "Exuvia Fixture"'
  unsafe_result=$(result_for "$unsafe_id")
  exuvia ui --run-id "$unsafe_id" -- see --app ExuviaFixture --window-title 'Exuvia Fixture' --path 'C:\Temp\fixture.png' --json > "$unsafe_result/evidence/login-form.json"
  expect_exit 2 env "$fault=1" \
    "$EXUVIA_HOME/bin/exuvia" secret type --run-id "$unsafe_id" --name fixture.password \
    --app ExuviaFixture --snapshot evidence/login-form.json --element-id PasswordInput
  [[ ! -s "$mock_root/windows-secret-clear-argv" ]]
  [[ $(/usr/bin/jq -r .status "$(state_path "$unsafe_id")") == deleted ]]
  [[ $(/usr/bin/jq -r .credentials.status "$(state_path "$unsafe_id")") == unsafe ]]
  [[ ! -e "$(/usr/bin/jq -r .vm_dir "$(state_path "$unsafe_id")")" ]]
done

# If the observed window changes, never send a clear to a different target.
# Unprovable clearing still requires teardown and blocks a passing report.
stale_id=windows-stale-secret
new_run_for windows "$stale_id" >/dev/null
exuvia up --run-id "$stale_id" >/dev/null
update_state "$stale_id" '.windows_app = "ExuviaFixture" | .windows_hwnd = "0x00123456" | .windows_window_title = "Exuvia Fixture"'
exuvia ui --run-id "$stale_id" -- see --app ExuviaFixture --window-title 'Exuvia Fixture' --path 'C:\Temp\fixture.png' --json > "$(result_for "$stale_id")/evidence/login-form.json"
field=(--run-id "$stale_id" --app ExuviaFixture --snapshot evidence/login-form.json --element-id PasswordInput)
exuvia secret type --name fixture.password "${field[@]}" >/dev/null
update_state "$stale_id" '.windows_window_title = "Changed"'
: > "$mock_root/windows-secret-clear-argv"
expect_exit 2 exuvia secret clear "${field[@]}"
[[ ! -s "$mock_root/windows-secret-clear-argv" && ! -e "$state/active/windows" ]]
jq -e '.status == "deleted" and .credentials.status == "unsafe"' "$(state_path "$stale_id")" >/dev/null
expect_exit 2 exuvia finish --run-id "$stale_id" --status PASS --summary Unsafe

# Non-secret collection retains the expected baseline Windows diagnostic set.
diagnostic_id=windows-diagnostics
new_run_for windows "$diagnostic_id" >/dev/null
exuvia up --run-id "$diagnostic_id" >/dev/null
diagnostic_result=$(result_for "$diagnostic_id")
exuvia collect --run-id "$diagnostic_id" --app ExuviaFixture >/dev/null
for relative in logs/windows-version.json logs/processes.json logs/listening-ports.txt \
  logs/interactive-bridge.json logs/windows-application-events.json logs/windows-error-reporting.json; do
  [[ -f "$diagnostic_result/$relative" ]]
done

exuvia cleanup --run-id "$diagnostic_id" >/dev/null
report=$(exuvia report --run-id "$install_id" --status PASS --summary 'Mock Windows gate completed.')
assert_file_contains "$report" 'Windows 11 ARM smoke gate only'
assert_file_contains "$report" 'native x64 drivers, shell extensions, native libraries, GPU behavior, or performance'
assert_file_contains "$report" 'Windows Event Logs, Windows Error Reporting (WER), PowerShell logs, and application logs omitted'
# The build is unattended: no GUI checklist, the answer file rides the tools
# ISO, and the media is rebuilt around the no-prompt EFI boot image because
# nothing headless can answer "Press any key to boot from CD".
bootstrap="$EXUVIA_HOME/libexec/template/windows/bootstrap-template.zsh"
assert_file_contains "$bootstrap" 'autounattend.xml'
assert_file_contains "$bootstrap" 'autounattend-provision.ps1'
assert_file_contains "$bootstrap" 'efisys_noprompt.bin'
expect_exit 1 /usr/bin/grep -Fq 'MANUAL_ACTION_REQUIRED' "$bootstrap"
# The VM it writes has neither a vTPM nor encryption. Fusion mandates
# encryption for a virtual TPM, and that requirement is the only reason a
# Keychain password was ever in the Windows path.
expect_exit 1 /usr/bin/grep -Eq '^vtpm\.present|^encryption\.(data|encryptedKey)' "$bootstrap"
answer="$EXUVIA_HOME/libexec/template/windows/autounattend.xml"
assert_file_contains "$answer" 'BypassTPMCheck'
# Without this component OOBE still stops on the country/region page, which is
# where an otherwise clean unattended run stalls forever.
assert_file_contains "$answer" 'Microsoft-Windows-International-Core"'
/usr/bin/python3 -c "import sys,xml.dom.minidom;xml.dom.minidom.parse('$answer')"

# --refresh re-proves an existing verified image; it is not a second spelling of
# --replace, does not apply to prepare, and exists only where a manifest can go
# stale against an unchanged image.
expect_exit 64 exuvia template verify --platform windows --replace --refresh
expect_exit 64 exuvia template prepare --platform windows --refresh
expect_exit 64 exuvia template verify --platform linux --refresh
expect_exit 64 exuvia template verify --platform macos --refresh
refresh_manifest="$state/template-manifest-windows.json"
/bin/mv "$refresh_manifest" "$refresh_manifest.saved"
expect_exit 2 "$EXUVIA_HOME/libexec/template/windows/bootstrap-template.zsh" \
  verify --platform windows --refresh
/bin/mv "$refresh_manifest.saved" "$refresh_manifest"
[[ ! -e "$state/active/windows" ]]

# Replacement no longer keeps a state file to deadlock on. `prepare` builds a
# whole VM beside the live template and activates it with a rename, so there is
# no in-progress record, no full-clone backup, and nothing for a later --refresh
# to be blocked by. Prove that machinery is gone rather than merely unused.
bootstrap_source="$EXUVIA_HOME/libexec/template/windows/bootstrap-template.zsh"
expect_exit 1 /usr/bin/grep -Fq 'replacement.json' "$bootstrap_source"
expect_exit 1 /usr/bin/grep -Fq 'create_replacement_backup' "$bootstrap_source"
expect_exit 1 /usr/bin/grep -Fq 'template-backups' "$bootstrap_source"
# Staging and activation are what replaced it.
assert_file_contains "$bootstrap_source" 'prepare_staging'
assert_file_contains "$bootstrap_source" 'activate_staging'
assert_file_contains "$bootstrap_source" 'template-retired'
/bin/rm -rf "$state/active/windows"

# No vmcli call streams a Keychain value any more: the golden VM is unencrypted,
# so there is no Fusion password to consume, and the mock workspace holds no
# persisted copy of one.
expect_exit 1 /usr/bin/grep -Fq 'keychain_secret_stream' "$EXUVIA_HOME/libexec/windows-fusion.zsh"
expect_exit 1 /usr/bin/grep -Fq 'EXUVIA_WINDOWS_FUSION_PASSWORD_ALIAS' "$EXUVIA_HOME/config/pins.zsh"
expect_exit 1 /usr/bin/grep -R -Fq -- 'available-secret' "$temp"
expect_exit 1 /usr/bin/grep -R -Fq -- "$sentinel" "$temp"
[[ ! -e "$mock_root/vmrun-forbidden" ]]

# Fusion is gated on a floor plus a capability probe, never an exact build.
expect_exit 1 /usr/bin/grep -Fq 'EXUVIA_FUSION_BUILD' "$EXUVIA_HOME/bin/bootstrap-host"
expect_exit 1 /usr/bin/grep -Fq 'EXUVIA_FUSION_BUILD' "$EXUVIA_HOME/src/fusion.rs"
assert_file_contains "$EXUVIA_HOME/config/pins.zsh" 'EXUVIA_FUSION_MIN_BUNDLE_VERSION'
assert_file_contains "$EXUVIA_HOME/libexec/windows-fusion.zsh" 'windows_fusion_capabilities'

print -r -- 'PASS: Windows unencrypted-template lifecycle, readiness, full-clone rollback, artifact policy, exact-window UI, secrets, diagnostics, and reporting'
