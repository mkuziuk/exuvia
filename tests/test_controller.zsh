#!/bin/zsh
# Exercise the compiled CLI across process, file and recovery boundaries.
set -euo pipefail
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-controller.XXXXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_TARGETS_FILE="$MACLAB_HOME/config/targets.local.json"
export MACLAB_JQ_BIN=/usr/bin/false

[[ $("$MACLAB_HOME/bin/maclab" state-dir) == "$state" ]]
[[ $("$MACLAB_HOME/target/release/exuvia" state-dir) == "$state" ]]

# Both a conflicting target and a conflicting persisted route must fail
# before reserving a destination or probing any adapter.
print -r -- '{"linux":{"host":"local","host":"other","hypervisor":"kvm","architecture":"x86_64"}}' > "$temp/targets"
MACLAB_TARGETS_FILE="$temp/targets" expect_exit 2 exuvia new-run --repo "$repo" --run-id bad --platform linux
[[ ! -e "$state/runs/bad" ]]
id=$(new_run_for linux strict-state)
record=$(state_path "$id")
cp "$record" "$temp/good"
sed '1s/^{/{"platform":"macos",/' "$temp/good" > "$record"
expect_exit 2 exuvia cleanup --run-id "$id"
expect_exit 2 exuvia status --run-id "$id"
for corruption in 'del(.run_id)' '.execution_host = null' '.linux_x64 = null' \
                  '.expected_architecture = "x86_64"' '.launch_label += ".other"'; do
  jq "$corruption" "$temp/good" > "$record"
  expect_exit 2 exuvia up --run-id "$id"
done
[[ ! -s "$mock_root/tart-commands" && ! -e "$state/active/linux" ]]
jq '.extension = {kept:[null,1,false,"value"]}' "$temp/good" > "$record"

# A second command cannot mutate a run while the first holds the directory
# lock. Atomic status snapshots remain readable. Killing a writer does not
# require removing an extra lock file by hand.
python3 - "$record" "$MACLAB_HOME/bin/exuvia" "$id" <<'PY'
import fcntl, json, os, subprocess, sys
record, exe, run = sys.argv[1:]
reader, writer = os.pipe()
pid = os.fork()
if not pid:
    os.close(reader)
    fd = os.open(os.path.dirname(record), os.O_RDONLY)
    fcntl.flock(fd, fcntl.LOCK_EX)
    os.write(writer, b"1")
    import signal
    signal.pause()
    os._exit(1)
os.close(writer)
try:
    assert os.read(reader, 1) == b"1"
    for action in ("up", "collect", "cleanup"):
        proc = subprocess.run([exe, action, "--run-id", run], capture_output=True, timeout=5)
        assert proc.returncode == 2 and b"cannot claim run" in proc.stderr, proc
    assert json.loads(subprocess.check_output([exe, "status", "--run-id", run]))["status"] == "created"
finally:
    os.close(reader)
    os.kill(pid, 9)
    os.waitpid(pid, 0)
PY
exuvia up --run-id "$id" >/dev/null
jq -e '.status == "running" and .extension.kept == [null,1,false,"value"]' "$record" >/dev/null

# Redirecting evidence must never redirect cleanup writes, strand the guest
# or allow a PASS when its evidence disappeared.
destination=$(result_for "$id")
mv "$destination" "$temp/original"
mkdir "$temp/foreign"
ln -s "$temp/foreign" "$destination"
expect_exit 2 exuvia collect --run-id "$id"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$record" >/dev/null
[[ ! -e "$state/active/linux" && ! -n $(ls -A "$temp/foreign") ]]
expect_exit 1 /usr/bin/grep -Fxq "maclab2-run-linux-$id" "$mock_root/vms"

id=$(new_run_for linux missing-results)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
destination=$(result_for "$id")
mv "$destination" "$temp/lost"
jq '.video = {status:"recording"}' "$record" > "$temp/marked"
mv "$temp/marked" "$record"
exuvia cleanup --run-id "$id" >/dev/null
jq -e '.status == "deleted" and .video.status == "failed"' "$record" >/dev/null
[[ ! -e "$state/active/linux" && ! -e "$destination" ]]

# The old controller could crash after cloning but before leaving "created".
# A refused retry must preserve its ownership evidence for cleanup.
id=$(new_run_for linux old-locked)
mkdir "$state/active/linux"
print -r -- "run:$id" > "$state/active/linux/owner"
print -r -- "maclab2-run-linux-$id" >> "$mock_root/vms"
expect_exit 2 exuvia up --run-id "$id"
jq -e 'has("start_requested_at") | not' "$(state_path "$id")" >/dev/null
exuvia cleanup --run-id "$id" >/dev/null
expect_exit 1 /usr/bin/grep -Fxq "maclab2-run-linux-$id" "$mock_root/vms"
[[ ! -e "$state/active/linux" ]]

# Losing stdout between collection and teardown must never leave a VM.
id=$(new_run_for linux closed-output)
exuvia up --run-id "$id" >/dev/null
python3 - "$MACLAB_HOME/bin/exuvia" "$id" <<'PY'
import os, subprocess, sys
reader, writer = os.pipe()
os.close(reader)
try:
    proc = subprocess.run([sys.argv[1], "finish", "--run-id", sys.argv[2], "--status", "PASS",
                           "--summary", "Done"], stdout=writer, stderr=subprocess.PIPE, timeout=15)
    assert proc.returncode in (0, 2) and b"panicked" not in proc.stderr, proc
finally:
    os.close(writer)
PY
jq -e '.status == "deleted" and .outcome == "PASS"' "$(state_path "$id")" >/dev/null
[[ ! -e "$state/active/linux" ]]

print -r -- 'PASS: strict controller state, exclusive writers, evidence loss and interrupted output'
