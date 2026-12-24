#!/bin/zsh
set -euo pipefail
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-kvm-controller.XXXXXX)
trap 'rm -rf "$temp"' EXIT
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_TARGETS_FILE="$temp/targets.json"
# Use a test-only target. All runner and guest traffic is intercepted below.
cat > "$MACLAB_TARGETS_FILE" <<'JSON'
{
  "linux": {"host": "mock-runner.invalid", "hypervisor": "kvm", "architecture": "x86_64"},
  "windows": {"host": "mock-runner.invalid", "hypervisor": "kvm", "architecture": "x86_64"}
}
JSON
export MACLAB_RUNNER_SSH_BIN="$temp/runner-ssh"
export MACLAB_MOCK_RUNNER_CALLS="$temp/runner-calls.jsonl"
cat > "$MACLAB_RUNNER_SSH_BIN" <<'PY'
#!/usr/bin/env python3
import json,os,sys
r=json.load(sys.stdin)
with open(os.environ['MACLAB_MOCK_RUNNER_CALLS'],'a') as f:
    f.write(json.dumps({'argv':sys.argv[1:], 'request':r})+'\n')
result={'run_id':r.get('run_id'),'owner':r.get('owner'),'platform':r.get('platform'),
        'status':'deleted','cleanup_proof':{'domain_absent':True,'qemu_absent':True,'disk_absent':True}}
if r['action']=='state':
    result.update(status='running', ip='192.0.2.10')
print(json.dumps({'success':True,'protocol':1,'result':result}))
PY
chmod 755 "$MACLAB_RUNNER_SSH_BIN"
for platform in linux windows; do
  "$MACLAB_HOME/bin/exuvia" new-run --repo "$repo" --platform "$platform" --run-id "remote-$platform" >/dev/null
  file="$state/runs/remote-$platform/state.json"
  jq -e --arg platform "$platform" '.platform == $platform and .hypervisor == "kvm" and
    .execution_host == "mock-runner.invalid" and .expected_architecture == "x86_64" and
    (.runner_owner | test("^[0-9a-f-]{36}$")) and (.vmx_path == null)' "$file" >/dev/null
done
# A changed default must not send an existing run to a different hypervisor.
cp "$MACLAB_HOME/config/targets.json" "$MACLAB_TARGETS_FILE"
for platform in linux windows; do
  id="remote-$platform"
  file=$(state_path "$id")
  owner=$(jq -r '.runner_owner' "$file")
  jq '.ip = "192.0.2.10" | .runner_lease_at = 0 | .status = "running" | .architecture = "x86_64"' "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
  if [[ "$platform" == windows ]]; then
    export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows"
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
  tunnel="ProxyCommand=/usr/bin/ssh -T -o BatchMode=yes mock-runner.invalid .local/share/maclab/bin/maclab-tunnel $id $owner %h"
  assert_file_contains "$ssh_log" "$tunnel"
  [[ $(grep -Fc -- "$tunnel" "$mock_root/scp-commands") == 2 ]]

  if [[ "$platform" == windows ]]; then
    print -r -- fixture > "$temp/fixture.exe"
    install=(exuvia install --run-id "$id" --artifact "$temp/fixture.exe" --app-name MaclabFixture)
    MOCK_GUEST_ARTIFACT_HASH=wrong expect_exit 2 "${install[@]}"
    jq -e '.installed_at == null' "$file" >/dev/null
    digest=$(shasum -a 256 "$temp/fixture.exe" | awk '{print $1}')
    MOCK_GUEST_ARTIFACT_HASH="$digest" MOCK_WINDOWS_PE_ARCH=x64 "${install[@]}" >/dev/null
    jq -e --arg digest "$digest" '.artifact_transferred_sha256 == $digest and .x64_emulated_smoke == false' "$file" >/dev/null
  fi

  # A failed renewal, invalid owner or inconsistent local backend cannot
  # silently fall through to a direct SSH or SCP call.
  cp "$file" "$file.saved"
  : > "$ssh_log"
  : > "$mock_root/scp-commands"
  for change in '.runner_lease_at = 0' '.runner_owner = "wrong"' '.hypervisor = "tart"'; do
    jq "$change" "$file.saved" > "$file"
    MACLAB_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia exec --run-id "$id" -- hostname
    MACLAB_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia push --run-id "$id" "$repo/README.md" "$destination"
    MACLAB_RUNNER_SSH_BIN=/usr/bin/false expect_exit 2 exuvia pull --run-id "$id" "$destination" logs/sample.txt
    [[ ! -s "$ssh_log" && ! -s "$mock_root/scp-commands" ]]
  done
  mv "$file.saved" "$file"
  "$MACLAB_HOME/bin/exuvia" down --run-id "remote-$platform" >/dev/null
  jq -e '.status == "deleted"' "$state/runs/remote-$platform/state.json" >/dev/null
done
python3 - "$MACLAB_MOCK_RUNNER_CALLS" <<'PY'
import json,sys
calls=[json.loads(line) for line in open(sys.argv[1])]
assert all('mock-runner.invalid' in c['argv'] for c in calls)
for platform in ('linux','windows'):
    assert [c['request']['action'] for c in calls if c['request']['platform']==platform]==['state','down']
assert {c['request']['platform'] for c in calls}=={'linux','windows'}
PY
# Invalid targets fail before reserving either a local run or a result tree.
printf '%s' '{"linux":{"host":"-oProxyCommand=bad","hypervisor":"kvm","architecture":"x86_64"}}' > "$MACLAB_TARGETS_FILE"
if "$MACLAB_HOME/bin/exuvia" new-run --repo "$repo" --platform linux --run-id invalid >/dev/null 2>&1; then
  print -u2 'unsafe target was accepted'; exit 1
fi
[[ ! -e "$state/runs/invalid" ]]
print 'PASS: remote host/backend persistence, cleanup dispatch, and target validation'
