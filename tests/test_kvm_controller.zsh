#!/bin/zsh
set -euo pipefail
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-kvm-controller.XXXXXX)
trap 'rm -rf "$temp"' EXIT
trap 'if [[ -o errexit ]]; then print -ru2 -- "failed at $0:$LINENO"; fi' ZERR
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
# Each worker call starts Python. Allow for a busy host during preflight,
# lease renewal, guest transfers and rollback, including rejected starts.
export EXUVIA_VM_TIMEOUT_SECONDS=5 EXUVIA_SSH_TIMEOUT_SECONDS=5

reject_worker_call() {
  local fault=$1 budget=$EXUVIA_VM_TIMEOUT_SECONDS
  shift
  # Only these two cases deliberately outlive the controller's deadline.
  case $fault in
    stalled|stalled-down) budget=1 ;;
  esac
  EXUVIA_VM_TIMEOUT_SECONDS=$budget MOCK_RUNNER_FAULT=$fault expect_exit 2 exuvia "$@"
}

# Terminate only after the mock has accepted the request. Reap the controller
# even if setup fails before the mock can publish its marker.
interrupt_after_marker() {
  local controller=$1 marker=$2 attempt
  for attempt in {1..400}; do
    if [[ -s "$marker" ]]; then
      kill -TERM "$controller"
      expect_exit 143 wait "$controller"
      return
    fi
    kill -0 "$controller" 2>/dev/null || break
    /bin/sleep 0.02
  done
  kill -TERM "$controller" 2>/dev/null || true
  wait "$controller" 2>/dev/null || true
  print -ru2 -- "Controller did not reach ${marker:t} before interruption"
  return 1
}

export EXUVIA_TARGETS_FILE="$temp/targets.json"
# Use a test-only target. All runner and guest traffic is intercepted below.
cat > "$EXUVIA_TARGETS_FILE" <<'JSON'
{
  "linux": {"host": "mock-runner.invalid", "hypervisor": "kvm", "architecture": "x86_64"},
  "windows": {"host": "mock-runner.invalid", "hypervisor": "kvm", "architecture": "x86_64"}
}
JSON
cp "$EXUVIA_TARGETS_FILE" "$temp/worker-targets.json"
export EXUVIA_RUNNER_SSH_BIN="$temp/runner-ssh"
export EXUVIA_MOCK_RUNNER_CALLS="$temp/runner-calls.jsonl"
cat > "$EXUVIA_RUNNER_SSH_BIN" <<'PY'
#!/usr/bin/env python3
import hashlib,json,os,re,sys,time,uuid
from pathlib import Path
r=json.load(sys.stdin)
fault=os.environ.get('MOCK_RUNNER_FAULT')
assert sys.argv[-2:]==['mock-runner.invalid','exec .local/share/exuvia/bin/exuvia-runner']
assert r['protocol']==1
with open(os.environ['EXUVIA_MOCK_RUNNER_CALLS'],'a') as f:
    f.write(json.dumps({'argv':sys.argv[1:], 'request':r})+'\n')
action=r['action']
template_hash='a'*64
if fault=='delayed':
    sys.path.insert(0,os.environ['EXUVIA_HOME']+'/tests')
    from test_kvm_runner import FakeLibvirt,fake_worker,kvm
    root=Path(os.environ['MOCK_EXUVIA_ROOT']).resolve()/'worker'
    worker=fake_worker(root,FakeLibvirt(),lambda:1000)
    template_hash=kvm.sha256(root/'template/manifest.json')
if action in ('doctor','up','template-verify'):
    assert re.fullmatch('[a-f0-9]{64}',r['payload_sha256'])
else:
    # Existing leases and cleanup must work across payload deployments.
    assert action in ('state','down') and 'payload_sha256' not in r
if action in ('doctor','template-verify'):
    key=open(os.environ['EXUVIA_SSH_KEY']+'.pub','rb').read().rstrip(b'\n')
    if action=='template-verify':
        assert r['public_key']==key.decode() and r['replace'] is False
    result={'architecture':'x86_64','hypervisor':'kvm'}
    if 'platform' in r:
        auth=hashlib.sha256(key).hexdigest() if fault!='wrong-key' else '0'*64
        result.update(template_sha256=template_hash,manifest={'platform':r['platform'],
            'architecture':'x86_64','verified':True,'controller_public_key_sha256':auth})
else:
    assert str(uuid.UUID(r['owner']))==r['owner']
    result={field:r[field] for field in ('run_id','owner','platform')}
    if action=='up':
        assert r['template_sha256']==template_hash and r['lease_seconds']==120
        if fault=='delayed':
            (root/'pending.json').write_text(json.dumps(r))
            time.sleep(15)
            sys.exit(255)
        if fault=='missing-fence': sys.exit(255)
        result.update(status='starting',vm_name=f"exuvia-run-{r['platform']}-{r['run_id']}",
                      template_sha256=r['template_sha256'])
        if fault=='wrong-clone': result['vm_name']='other'
    elif action=='state':
        if fault=='stalled': time.sleep(3)
        ip='192.0.2.10' if r['run_id'].startswith('remote-') else '192.168.153.10'
        result.update(status='deleted' if fault=='expired' else 'running',
                      ip='192.168.153.11' if fault=='changed-ip' else ip)
    else:
        assert action=='down' and isinstance(r['keep'],bool)
        if fault=='stalled-down':
            (Path(os.environ['MOCK_EXUVIA_ROOT'])/'worker-down.pid').write_text(str(os.getpid()))
            time.sleep(5)
        if fault=='delayed':
            result=worker.handle(r)
        elif r['keep']:
            result.update(status='kept')
        else:
            result.update(status='deleted',cleanup_proof={'domain_absent':True,
                'qemu_absent':True,'disk_absent':True})
            if fault=='missing-proof': del result['cleanup_proof']['qemu_absent']
            if fault=='wrong-type': result['cleanup_proof']['domain_absent']='true'
            if fault in ('missing-fence','bad-fence'): result['cleanup_proof']['never_created']=True
            if fault=='bad-fence': result['cleanup_proof']['start_fenced']='true'
    if fault in ('owner','platform','run_id'): result[fault]='different'
frame=json.dumps({'success':True,'protocol':2 if fault=='protocol' else 1,'result':result})
if fault=='positional': frame=json.dumps([1,True,result,None])
if fault=='conflicting-proof':
    frame=frame.replace('"qemu_absent": true', '"qemu_absent": false, "qemu_absent": true')
print(frame)
PY
chmod 755 "$EXUVIA_RUNNER_SSH_BIN"
for platform in linux windows; do
  "$EXUVIA_HOME/bin/exuvia" new-run --repo "$repo" --platform "$platform" --run-id "remote-$platform" >/dev/null
  file="$state/runs/remote-$platform/state.json"
  jq -e --arg platform "$platform" '.platform == $platform and .hypervisor == "kvm" and
    .execution_host == "mock-runner.invalid" and .expected_architecture == "x86_64" and
    (.runner_owner | test("^[0-9a-f-]{36}$")) and (.vmx_path == null)' "$file" >/dev/null
done
# A changed default must not send an existing run to a different hypervisor.
cp "$EXUVIA_HOME/config/targets.json" "$EXUVIA_TARGETS_FILE"
for platform in linux windows; do
  id="remote-$platform"
  mock_platform_owner "$platform" "$id"
  [[ $platform != windows ]] || mock_windows_helpers "$id"
  file=$(state_path "$id")
  owner=$(jq -r '.runner_owner' "$file")
  mock_running_state "$file" 192.0.2.10
  if [[ "$platform" == windows ]]; then
    export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-windows"
    ssh_log="$mock_root/ssh-windows-commands"
    destination='C:\Windows\Temp\sample.txt'
  else
    ssh_log="$mock_root/ssh-commands"
    destination=/tmp/sample.txt
  fi
  : > "$mock_root/scp-commands"
  exuvia exec --run-id "$id" -- hostname >/dev/null
  jq -e '.runner_lease_at > 0' "$file" >/dev/null
  exuvia push --run-id "$id" "$repo/README.md" "$destination" >/dev/null
  exuvia pull --run-id "$id" "$destination" logs/sample.txt >/dev/null
  tunnel="ProxyCommand=/usr/bin/ssh -T -o BatchMode=yes mock-runner.invalid .local/share/exuvia/bin/exuvia-tunnel $id $owner %h"
  assert_file_contains "$ssh_log" "$tunnel"
  [[ $(grep -Fc -- "$tunnel" "$mock_root/scp-commands") == 2 ]]

  if [[ "$platform" == windows ]]; then
    install=(exuvia install --run-id "$id" --artifact "$temp/fixture.exe" --app-name ExuviaFixture)
    mock_pe "$temp/fixture.exe" arm64
    expect_exit 2 "${install[@]}"
    mock_pe "$temp/fixture.exe" x64
    MOCK_GUEST_ARTIFACT_HASH=wrong expect_exit 2 "${install[@]}"
    jq -e '.application.installation == null and .application.previous == null' "$file" >/dev/null
    digest=$(shasum -a 256 "$temp/fixture.exe" | awk '{print $1}')
    : > "$ssh_log"
    MOCK_WINDOWS_PE_ARCH=x64 "${install[@]}" >/dev/null
    (( $(grep -Fc -- "$tunnel" "$ssh_log") == 2 )) # staging and verified installation
    jq -e --arg digest "$digest" '.application.status == "installed" and
      (.application.installation | .transferred_sha256 == $digest and .sha256 == $digest and .x64_emulated == false)' "$file" >/dev/null
  fi

  # A failed renewal, invalid owner or inconsistent local backend cannot
  # silently fall through to a direct SSH or SCP call.
  cp "$file" "$file.saved"
  : > "$ssh_log"
  : > "$mock_root/scp-commands"
  expect_exit 2 exuvia pull --run-id "$id" "$destination" known_hosts
  EXUVIA_SSH_KEY="$temp/missing-key" expect_exit 2 exuvia exec --run-id "$id" -- hostname
  [[ ! -s "$ssh_log" && ! -s "$mock_root/scp-commands" ]]
  for change in '.runner_lease_at = 0' '.runner_owner = "wrong"' '.hypervisor = "tart"' \
      '.runner_owner = "------------------------------------"' '.runner_protocol = null' \
      '.runner_lease_at = "0"' '.status = "deleted" | .session.finished_at = .started_at' '.vm_name = "another"' \
      '.known_hosts = "/tmp/wrong"' '.remote_shell = "unknown"' 'del(.known_hosts)' \
      'del(.ssh_authentication)' 'del(.ssh_user)' 'del(.remote_shell)'; do
    jq "$change" "$file.saved" > "$file"
    EXUVIA_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia exec --run-id "$id" -- hostname
    EXUVIA_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia push --run-id "$id" "$repo/README.md" "$destination"
    EXUVIA_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia pull --run-id "$id" "$destination" logs/rejected.txt
    [[ ! -s "$ssh_log" && ! -s "$mock_root/scp-commands" ]]
  done
  mv "$file.saved" "$file"
  "$EXUVIA_HOME/bin/exuvia" down --run-id "remote-$platform" >/dev/null
  jq -e '.status == "deleted"' "$state/runs/remote-$platform/state.json" >/dev/null
done
python3 - "$EXUVIA_MOCK_RUNNER_CALLS" <<'PY'
import json,sys
calls=[json.loads(line) for line in open(sys.argv[1])]
assert all('mock-runner.invalid' in c['argv'] for c in calls)
for platform in ('linux','windows'):
    assert [c['request']['action'] for c in calls if c['request']['platform']==platform]==['state','down']
assert {c['request']['platform'] for c in calls}=={'linux','windows'}
PY

# Exercise both remote startup paths and their rollback using only mocks.
cp "$temp/worker-targets.json" "$EXUVIA_TARGETS_FILE"
# Count real fingerprint invocations without changing any worker payload.
mkdir "$temp/tools"
export MOCK_PYTHON=$(whence -p python3)
cat > "$temp/tools/python3" <<'SH'
#!/bin/sh
if [ "$3" = --fingerprint ]; then echo fingerprint >> "$MOCK_EXUVIA_ROOT/fingerprints"; fi
exec "$MOCK_PYTHON" "$@"
SH
chmod +x "$temp/tools/python3"
exuvia template verify --platform linux >/dev/null
exuvia new-run --repo "$repo" --platform windows --lease-seconds 120 --run-id kvm-wrong-cpu >/dev/null
for id in kvm-mismatch kvm-delayed kvm-unconfirmed; do
  exuvia new-run --repo "$repo" --platform linux --lease-seconds 120 --run-id "$id" >/dev/null
done
for platform in linux windows; do
  for kind in up blocked; do
    exuvia new-run --repo "$repo" --platform "$platform" --lease-seconds 120 \
      --run-id "kvm-$kind-$platform" >/dev/null
  done
done
cp "$EXUVIA_HOME/config/targets.json" "$EXUVIA_TARGETS_FILE"
exuvia doctor --run-id kvm-up-linux --host-only >/dev/null
reject_worker_call wrong-clone up --run-id kvm-mismatch
jq -e '.status == "deleted" and .ip == null' "$(state_path kvm-mismatch)" >/dev/null

# Terminate the controller after SSH accepted the entire up request. Let the
# real worker with fake libvirt process down first, then deliver that same up.
MOCK_RUNNER_FAULT=delayed "$EXUVIA_HOME/bin/exuvia" up --run-id kvm-delayed >"$temp/late.log" 2>&1 &
interrupt_after_marker "$!" "$mock_root/worker/pending.json"
jq -e '.status == "deleted"' "$(state_path kvm-delayed)" >/dev/null
jq -e '.cleanup_proof | .never_created and .start_fenced' "$(result_for kvm-delayed)/runner-cleanup.json" >/dev/null
[[ ! -e "$state/active/linux" ]]
python3 - "$mock_root/worker" <<'PY'
import json,os,sys
from pathlib import Path
sys.path.insert(0,os.environ['EXUVIA_HOME']+'/tests')
from test_kvm_runner import FakeLibvirt,fake_worker,kvm
root=Path(sys.argv[1]).resolve()
request=json.loads((root/'pending.json').read_text())
# Verify this payload really can start a guest on an uncancelled fixture.
control=fake_worker(root/'control',FakeLibvirt(),lambda:1000)
assert control.handle(request)['status']=='starting'
assert control.handle({**request,'action':'down'})['status']=='deleted'
hypervisor=FakeLibvirt()
worker=fake_worker(root,hypervisor,lambda:1000)
try:
    worker.handle(request)
except kvm.Blocked as error:
    assert 'cancelled' in str(error)
else:
    raise AssertionError('late request started after proven cleanup')
assert not hypervisor.domains and not (worker.root/'active.json').exists()
assert not (worker.root/'vms'/request['run_id']).exists()
PY

# An unanswered start must remain reserved until the worker proves durable
# cancellation. A missing or malformed fence is never sufficient.
reject_worker_call missing-fence up --run-id kvm-unconfirmed
jq -e '.status == "cleanup_failed"' "$(state_path kvm-unconfirmed)" >/dev/null
jq -e '.cleanup_proof | .never_created and (has("start_fenced") | not)' \
  "$(result_for kvm-unconfirmed)/runner-cleanup.json" >/dev/null
[[ $(<"$state/active/linux/owner") == run:kvm-unconfirmed ]]
reject_worker_call bad-fence cleanup --run-id kvm-unconfirmed
jq -e '.status == "cleanup_failed"' "$(state_path kvm-unconfirmed)" >/dev/null
[[ $(<"$state/active/linux/owner") == run:kvm-unconfirmed ]]
MOCK_RUNNER_FAULT=delayed exuvia cleanup --run-id kvm-unconfirmed >/dev/null
jq -e '.status == "deleted"' "$(state_path kvm-unconfirmed)" >/dev/null
jq -e '.cleanup_proof | .never_created and .start_fenced == true' \
  "$(result_for kvm-unconfirmed)/runner-cleanup.json" >/dev/null
[[ ! -e "$state/active/linux" ]]

for platform in linux windows; do
  export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-$platform"
  id="kvm-blocked-$platform"
  file=$(state_path "$id")
  result=$(result_for "$id")
  reject_worker_call wrong-key up --run-id "$id"
  jq -e '.status == "created" and (has("session") | not)' "$file" >/dev/null
  [[ ! -e "$state/active/$platform" && ! -e "$result/runner-created.json" ]]

  # ARM Linux and an expired Windows evaluation both require proven deletion.
  MOCK_LINUX_ARCHITECTURE=aarch64 MOCK_WINDOWS_CPU=AMD64 MOCK_WINDOWS_LICENSE=2 \
    expect_exit 2 exuvia up --run-id "$id"
  reason='Linux guest architecture'
  [[ $platform != windows ]] || reason='Windows evaluation'
  jq -e --arg reason "$reason" '
    (.status == "deleted" and ((.blocked_reason // "") | startswith($reason)))
    or error("\(.run_id) ended \(.status) with reason \(.blocked_reason)")' "$file" >/dev/null
  jq -e '.cleanup_proof.disk_absent' "$result/runner-cleanup.json" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
  if [[ "$platform" == windows ]]; then
    jq -e '.LicenseStatus == 2' "$result/windows-license.json" >/dev/null
    [[ $(<"$mock_root/kvm-windows-inventory") == inventory ]]
    : > "$mock_root/scp-commands"
    MOCK_WINDOWS_CPU=ARM64 expect_exit 2 exuvia up --run-id kvm-wrong-cpu
    jq -e '.status == "deleted" and (.blocked_reason | contains("AMD64"))' "$(state_path kvm-wrong-cpu)" >/dev/null
    [[ ! -s "$mock_root/scp-commands" && ! -e "$state/active/windows" ]]
    : > "$mock_root/kvm-windows-inventory"
  fi

  id="kvm-up-$platform"
  file=$(state_path "$id")
  result=$(result_for "$id")
  : > "$mock_root/fingerprints"
  : > "$mock_root/ssh-commands"
  : > "$EXUVIA_MOCK_RUNNER_CALLS"
  PATH="$temp/tools:$PATH" MOCK_LINUX_ARCHITECTURE=x86_64 MOCK_WINDOWS_CPU=AMD64 exuvia up --run-id "$id" >/dev/null
  [[ $(<"$mock_root/fingerprints") == fingerprint ]]
  jq -se '[.[].request | select(.action == "doctor" or .action == "up")] |
    map(.action) == ["doctor", "up"] and .[0].payload_sha256 == .[1].payload_sha256' "$EXUVIA_MOCK_RUNNER_CALLS" >/dev/null
  jq -e '.status == "running" and .session.guest.architecture == "x86_64" and .ip == "192.168.153.10"
    and .runner_lease_at > 0 and (.session.guest.guest_version | length > 0)' "$file" >/dev/null
  jq -e '.manifest.verified' "$result/runner-doctor.json" >/dev/null
  jq -e '.status == "starting"' "$result/runner-created.json" >/dev/null
  if [[ "$platform" == windows ]]; then
    [[ $(<"$mock_root/kvm-windows-inventory") == inventory ]]
    jq -e '.LicenseStatus == 1' "$result/windows-license.json" >/dev/null
    jq -e '.session.guest.guest_version == "Microsoft Windows 11 Pro"' "$file" >/dev/null
  fi
  if [[ "$platform" == linux ]]; then
    [[ $(grep -c '/usr/bin/uname' "$mock_root/ssh-commands") == 1 ]]
    (( $(wc -l < "$mock_root/ssh-commands") <= 5 ))
    # exec passes through stdin but must reap SSH if only the controller
    # receives TERM. The same run must be immediately available afterwards.
    cat > "$temp/held-ssh" <<'SH'
#!/bin/zsh
set -eu
read -r line
[[ "$line" == 'guest input' ]]
print -r -- $$ > "$MOCK_EXUVIA_ROOT/exec.pid"
exec /bin/sleep 10
SH
    chmod +x "$temp/held-ssh"
    EXUVIA_SSH_BIN="$temp/held-ssh" "$EXUVIA_HOME/bin/exuvia" exec --run-id "$id" -- cat \
      <<< 'guest input' >"$temp/exec.log" 2>&1 &
    interrupt_after_marker "$!" "$mock_root/exec.pid"
    if kill -0 "$(<"$mock_root/exec.pid")" 2>/dev/null; then
      print -u2 'Guest SSH survived an interrupted exec'
      exit 1
    fi

    # An untrusted state response cannot authorize even a single guest connection.
    : > "$mock_root/ssh-commands"
    jq '.runner_lease_at = 0' "$file" > "$file.tmp"
    mv "$file.tmp" "$file"
    for fault in expired changed-ip owner platform run_id protocol positional stalled; do
      reject_worker_call "$fault" exec --run-id "$id" -- hostname
      jq -e '.runner_lease_at == 0' "$file" >/dev/null
    done
    [[ ! -s "$mock_root/ssh-commands" ]]
    for fault in missing-proof wrong-type conflicting-proof owner protocol positional stalled-down; do
      reject_worker_call "$fault" down --run-id "$id"
      jq -e '.status == "cleanup_failed"' "$file" >/dev/null
      [[ $(<"$state/active/$platform/owner") == "run:$id" ]]
    done
    [[ -s "$mock_root/worker-down.pid" ]]
    if kill -0 "$(<"$mock_root/worker-down.pid")" 2>/dev/null; then
      print -u2 'Worker SSH survived a cleanup timeout'
      exit 1
    fi
  else
    # Each remote helper keeps its own lease-checked transfer and exact filename.
    for helper in bridge-client.ps1 install-artifact.ps1; do
      assert_file_contains "$mock_root/scp-commands" ":C:/ProgramData/exuvia/runs/$id/helpers/$helper"
    done
    [[ $(grep -cF -- ":C:/ProgramData/exuvia/runs/$id/helpers/" "$mock_root/scp-commands") -eq 2 ]]
    exuvia down --run-id "$id" --keep-on-failure >/dev/null
    jq -e '.status == "kept"' "$file" >/dev/null
    [[ ! -e "$state/active/$platform" ]]
  fi
  exuvia cleanup --run-id "$id" >/dev/null
  jq -e '.status == "deleted"' "$file" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
done
# Invalid targets fail before reserving either a local run or a result tree.
printf '%s' '{"linux":{"host":"-oProxyCommand=bad","hypervisor":"kvm","architecture":"x86_64"}}' > "$EXUVIA_TARGETS_FILE"
if "$EXUVIA_HOME/bin/exuvia" new-run --repo "$repo" --platform linux --run-id invalid >/dev/null 2>&1; then
  print -u2 'unsafe target was accepted'; exit 1
fi
[[ ! -e "$state/runs/invalid" ]]
print 'PASS: KVM routing, startup, leases, ownership, rollback and cleanup proofs'
