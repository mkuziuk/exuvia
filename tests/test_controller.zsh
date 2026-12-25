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

# The release build must resolve installed roots without a second shell.
# This checkout deliberately has no libexec/state-dir.zsh fallback.
mkdir -p "$temp/installed/"{config,target/release}
ln -s "$MACLAB_HOME/target/release/exuvia" "$temp/installed/target/release/exuvia"
configured=(env -u MACLAB_STATE_DIR MACLAB_HOME="$temp/installed" "$MACLAB_HOME/bin/exuvia")
pointer="$temp/installed/config/state-dir.local"
print -r -- "${state:A}" > "$pointer"
[[ $("${configured[@]}" state-dir) == "${state:A}" ]]
ln -s "$state" "$temp/alias"
for invalid in relative / "${temp:A}/alias" $'broken\npath' $'\xff'; do
  print -r -- "$invalid" > "$pointer"
  expect_exit 2 "${configured[@]}" state-dir
done

# A build from another set of pins must not select a template. Existing
# state and cleanup stay available while the new binary is being built.
mkdir -p "$temp/changed/config"
cp "$MACLAB_HOME/config/pins.zsh" "$temp/changed/config/pins.zsh"
print -r -- '# changed pins' >> "$temp/changed/config/pins.zsh"
stale=(env MACLAB_HOME="$temp/changed" "$MACLAB_HOME/target/release/exuvia")
expect_exit 2 "${stale[@]}" new-run --repo "$repo" --run-id stale
[[ ! -e "$state/runs/stale" ]]

# Both a conflicting target and a conflicting persisted route must fail
# before reserving a destination or probing any adapter.
print -r -- '{"linux":{"host":"local","host":"other","hypervisor":"kvm","architecture":"x86_64"}}' > "$temp/targets"
MACLAB_TARGETS_FILE="$temp/targets" expect_exit 2 exuvia new-run --repo "$repo" --run-id bad --platform linux
print -r -- '{"linux":["local","tart","aarch64"]}' > "$temp/targets"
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

# A failed transfer cannot truncate prior evidence. When the destination is
# a directory, SCP selects the child names, including any nested collisions.
destination=$(result_for "$id")
cat > "$temp/receive" <<'MOCK'
#!/bin/zsh
set -eu
dest=${@[-1]}
if [[ -d "$dest" ]]; then
  mkdir -p "$dest/group"
  print -r -- replacement > "$dest/group/earlier.txt"
  if [[ ${MOCK_RECEIVE_GROUP:-0} == 1 ]]; then
    mkdir "$dest/group/later"
    print -r -- replacement > "$dest/group/later/last.txt"
  fi
  dest="$dest/group/guest.txt"
fi
print -r -- incoming > "$dest"
exit "${MOCK_RECEIVE_EXIT:-0}"
MOCK
chmod +x "$temp/receive"
print -r -- complete > "$destination/evidence/last.txt"
receive=(env MACLAB_SCP_BIN="$temp/receive" "$MACLAB_HOME/bin/exuvia" pull --run-id "$id" /tmp/file)
MOCK_RECEIVE_EXIT=1 expect_exit 2 "${receive[@]}" evidence/last.txt
[[ $(<"$destination/evidence/last.txt") == complete ]]
expect_exit 64 "${receive[@]}" "$destination/evidence/last.txt"
expect_exit 2 "${receive[@]}" known_hosts
mkdir -p "$destination/evidence/group"
print -r -- prior > "$destination/evidence/group/earlier.txt"
print -r -- untouched > "$temp/unrelated"
ln -s "$temp/unrelated" "$destination/evidence/group/guest.txt"
expect_exit 2 "${receive[@]}" evidence
[[ $(<"$temp/unrelated") == untouched ]]
[[ $(<"$destination/evidence/group/earlier.txt") == prior ]]
rm "$destination/evidence/group/guest.txt"
# Both replacements pass preflight, then the last rename fails. Restore
# the previous file and remove the new sibling before returning the error.
group="$destination/evidence/group"
mkdir "$group/later"
print -r -- prior > "$group/later/last.txt"
(
  trap 'chmod u+w "$group/later"' EXIT
  chmod u-w "$group/later"
  MOCK_RECEIVE_GROUP=1 expect_exit 2 "${receive[@]}" evidence
)
[[ $(<"$group/earlier.txt") == prior && $(<"$group/later/last.txt") == prior && ! -e "$group/guest.txt" ]]
"${receive[@]}" evidence >/dev/null
[[ $(<"$group/earlier.txt") == replacement ]]
[[ $(<"$destination/evidence/group/guest.txt") == incoming ]]

# The path chosen by SCP is relative to the requested parent, even when
# that parent is more than one level below the run root.
mkdir -p "$destination/logs/nested/evidence/group"
print -r -- keep > "$group/earlier.txt"
MOCK_RECEIVE_GROUP=1 "${receive[@]}" logs/nested/evidence >/dev/null
[[ $(<"$destination/logs/nested/evidence/group/earlier.txt") == replacement ]]
[[ $(<"$destination/logs/nested/evidence/group/later/last.txt") == replacement ]]
[[ $(<"$group/earlier.txt") == keep ]]

# A transfer can finish in its original directory after that directory
# has moved. Neither publication nor cleanup may follow the old spelling.
cat > "$temp/swap-stage" <<'MOCK'
#!/bin/zsh
set -eu
dest=${@[-1]}
if [[ "$dest" == /* ]]; then dir=${dest:h}; else dir=$PWD; fi
[[ "$dir" == "$root"/.* ]] || exit 1
if [[ $kind == capture ]]; then
  "$MACLAB_HOME/tests/mocks/scp-recording" "$@"
else
  print -r -- incoming > "$dest"
fi
mv "$dir" "$work/original"
mkdir "$work/foreign"
print -r -- other > "$work/foreign/unrelated"
print -r -- substitute > "$work/foreign/${dest:t}"
if [[ $swap == link ]]; then
  ln -s "$work/foreign" "$dir"
else
  mv "$work/foreign" "$dir"
fi
print -r -- "$dir/${dest:t}" > "$work/replacement"
MOCK
chmod +x "$temp/swap-stage"
for kind in pull capture; do
  for swap in directory link; do
    work="$temp/$kind-$swap"
    mkdir "$work"
    if [[ $kind == pull ]]; then
      action=(pull --run-id "$id" /tmp/file evidence/last.txt)
    else
      action=(observe --run-id "$id" --name "staging-$swap" --app 'Maclab Fixture')
    fi
    expect_exit 2 env MACLAB_SCP_BIN="$temp/swap-stage" kind="$kind" swap="$swap" root="$destination" work="$work" \
      "$MACLAB_HOME/bin/exuvia" "${action[@]}"
    replacement=$(<"$work/replacement")
    [[ $(<"$replacement") == substitute && $(<"${replacement:h}/unrelated") == other ]]
    [[ $(<"$destination/evidence/last.txt") == complete && ! -e "$destination/evidence/staging-$swap.png" ]]
  done
done

# A new leaf has no inode to compare. Its parent still has to be the
# directory that was selected before the transfer.
cat > "$temp/swap-parent" <<'MOCK'
#!/bin/zsh
set -eu
print -r -- incoming > "${@[-1]}"
mv "$root/evidence" "$root/old-evidence"
mkdir "$root/evidence"
MOCK
chmod +x "$temp/swap-parent"
expect_exit 2 env MACLAB_SCP_BIN="$temp/swap-parent" root="$destination" \
  "$MACLAB_HOME/bin/exuvia" pull --run-id "$id" /tmp/file evidence/new.txt
[[ -d "$destination/old-evidence" && -z $(ls -A "$destination/evidence") ]]
rmdir "$destination/evidence"
mv "$destination/old-evidence" "$destination/evidence"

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

# A corrupt receipt blocks guest actions and reports, including retention.
# It still belongs in the record after teardown for diagnosis.
for command in finish cleanup; do
  id=$(new_run_for linux "broken-receipt-$command")
  exuvia up --run-id "$id" >/dev/null
  record=$(state_path "$id")
  destination=$(result_for "$id")
  jq '.artifact_sha256 = ["damaged"] | .install_pending = null | .extra_proof = {future:1}' \
    "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  : > "$mock_root/ssh-commands"
  expect_exit 2 exuvia exec --run-id "$id" -- hostname
  expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
  if [[ $command == finish ]]; then
    expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
  else
    exuvia cleanup --run-id "$id" >/dev/null
  fi
  jq -e '.status == "deleted" and .artifact_sha256 == ["damaged"] and has("install_pending")
    and .install_pending == null and .extra_proof.future == 1 and .outcome != "PASS"' "$record" >/dev/null
  [[ ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" && ! -e "$destination/report.md" ]]
done

# A guarded finish may repair the damaged field during teardown. That must
# never turn skipped diagnostics into a passing rerender, even on a new CLI.
for key in outcome finished_at start_requested_at; do
  id=$(new_run_for linux "damaged-$key")
  exuvia up --run-id "$id" >/dev/null
  record=$(state_path "$id")
  jq --arg key "$key" '.[$key] = []' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  : > "$mock_root/ssh-commands"
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
  jq -e '.status == "deleted" and .outcome == "BLOCKED" and .blocked_reason
      and (.collect_start_at | not) and (.collected_at | not)' "$record" >/dev/null
  [[ ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" ]]
  # A still-corrupt timestamp prevents opening a report at all. The other
  # fields have been replaced, so the report itself must block the pass.
  code=2
  if [[ $key == start_requested_at ]]; then code=1; fi
  expect_exit "$code" exuvia report --run-id "$id" --status PASS --summary Repeat
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Repeat
  jq -e '.outcome == "BLOCKED"' "$record" >/dev/null
done

# Only proofs for the recorded hypervisor authorize teardown. Preserve all
# other data without trusting it, including a previous malformed end time.
id=$(new_run_for linux damaged-foreign-proof)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
jq 'del(.hypervisor) | .finished_at = [] | .fusion_directory = false | .runner_owner = 42 |
    .start_requested_at = 17 | .vm_start_at = 17 | .ready_at = false | .blocked_reason = {}' \
  "$record" > "$temp/owned-tart"
jq '.tart_clone_confirmed = "true"' "$temp/owned-tart" > "$record"
: > "$mock_root/tart-commands"
expect_exit 2 exuvia cleanup --run-id "$id"
[[ ! -s "$mock_root/tart-commands" && -e "$state/active/linux" ]]
cp "$temp/owned-tart" "$record"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
exuvia cleanup --run-id "$id" >/dev/null
jq -e '.status == "deleted" and (.finished_at | type) == "string" and
    .fusion_directory == false and .runner_owner == 42 and
    .start_requested_at == 17 and .vm_start_at == 17 and .ready_at == false and .blocked_reason == {}' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Unknown versions and invalid routing fields are never migration candidates.
id=$(new_run_for linux unknown-schema)
record=$(state_path "$id")
cp "$record" "$temp/valid-state"
for patch in '.state_schema = 2' '.state_schema = null' '.hypervisor = null' \
             '.linux_x64 = null' '.execution_host = []' '.status = {"deleted":null}'; do
  jq "$patch" "$temp/valid-state" > "$record"
  cp "$record" "$temp/bad-state"
  : > "$mock_root/tart-commands"
  expect_exit 2 exuvia up --run-id "$id"
  expect_exit 2 exuvia cleanup --run-id "$id"
  cmp "$temp/bad-state" "$record"
  [[ ! -s "$mock_root/tart-commands" && ! -e "$state/active/linux" ]]
done
mv "$temp/valid-state" "$record"
exuvia cleanup --run-id "$id" >/dev/null

# The shell did not pin the results inode. If it is already gone on the
# first Rust update, the next report must not adopt a foreign directory.
id=$(new_run_for linux missing-on-upgrade)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
destination=$(result_for "$id")
jq 'del(.state_schema, .recovery_only, .result_directory)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
cp "$record" "$temp/shell-state"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Legacy
cmp "$temp/shell-state" "$record"
mv "$destination" "$temp/before-upgrade"
exuvia down --run-id "$id" >/dev/null
jq -e '.status == "deleted" and has("result_directory") and .result_directory == null' "$record" >/dev/null
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Legacy
mkdir "$destination"
touch "$destination/foreign"
expect_exit 1 exuvia report --run-id "$id" --status PASS --summary Legacy
[[ $(ls -A "$destination") == foreign && ! -e "$state/active/linux" ]]

# The old controller also held a platform lock for a running guest. An old
# address left behind without the reservation must never be reused.
id=$(new_run_for linux old-unlocked)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
jq 'del(.state_schema, .recovery_only, .start_requested_at, .tart_clone_confirmed)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
mv "$state/active/linux" "$temp/old-slot"
: > "$mock_root/ssh-commands"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
expect_exit 2 exuvia collect --run-id "$id"
[[ ! -s "$mock_root/ssh-commands" ]]
mv "$temp/old-slot" "$state/active/linux"
print -r -- "$id" > "$state/active/linux/owner"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
expect_exit 2 exuvia collect --run-id "$id"
[[ ! -s "$mock_root/ssh-commands" ]]
exuvia cleanup --run-id "$id" >/dev/null

# The shell locked the platform before the inventory check. A crash there
# leaves the same record as a crash during clone. Neither gives us proof
# that a same-named destination belongs to this run.
for platform in macos linux windows; do
  id=$(new_run_for "$platform" "old-locked-$platform")
  record=$(state_path "$id")
  mkdir "$state/active/$platform"
  print -r -- "run:$id" > "$state/active/$platform/owner"
  if [[ "$platform" == windows ]]; then
    vmx=$(jq -er .vmx_path "$record")
    mkdir -p "${vmx:h}"
    print -r -- keep > "$vmx"
  else
    vm=$(jq -er .vm_name "$record")
    cp "$mock_root/vms" "$temp/before"
    print -r -- "$vm" >> "$mock_root/vms"
  fi
  : > "$mock_root/tart-commands"
  : > "$mock_root/vmcli-commands"
  : > "$mock_root/launchctl-commands"
  expect_exit 2 exuvia up --run-id "$id"
  expect_exit 2 exuvia cleanup --run-id "$id"
  expect_exit 2 exuvia down --run-id "$id"
  jq -e '.status == "created" and (has("start_requested_at") | not)' "$record" >/dev/null
  [[ $(<"$state/active/$platform/owner") == "run:$id" ]]
  [[ ! -s "$mock_root/launchctl-commands" && ! -s "$mock_root/vmcli-commands" ]]
  expect_exit 1 /usr/bin/grep -Eq '^(stop|delete) ' "$mock_root/tart-commands"
  if [[ "$platform" == windows ]]; then
    [[ $(<"$vmx") == keep ]]
    mv "${vmx:h}" "$temp/foreign-windows"
  else
    /usr/bin/grep -Fxq "$vm" "$mock_root/vms"
    mv "$temp/before" "$mock_root/vms"
  fi
  exuvia cleanup --run-id "$id" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
done

# A command lost in preflight can hold a slot without ever reaching clone.
# Prove absence and release the slot, but never certify a functional pass.
id=$(new_run_for linux aborted-preflight)
record=$(state_path "$id")
jq '.start_requested_at = .started_at' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
mkdir "$state/active/linux"
print -r -- "run:$id" > "$state/active/linux/owner"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .ready_at == null' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]
expect_exit 2 exuvia report --run-id "$id" --status PASS_WITH_RETRY --summary Retry

# Read only settings used by the command. UI configuration must not bar
# status or recovery, and a bullet in free text must not break finish.
id=$(new_run_for linux unrelated-timeouts)
expect_exit 2 "${stale[@]}" up --run-id "$id"
exuvia up --run-id "$id" >/dev/null
MACLAB_UI_TIMEOUT_SECONDS=0 "${stale[@]}" status --run-id "$id" >/dev/null
MACLAB_UI_TIMEOUT_SECONDS=0 MACLAB_SESSION_TIMEOUT_SECONDS=invalid \
  "${stale[@]}" cleanup --run-id "$id" >/dev/null
[[ ! -e "$state/active/linux" ]]
id=$(new_run_for linux free-text)
exuvia up --run-id "$id" >/dev/null
exuvia timeline add --run-id "$id" --title '- Label' --description '- Inspected' --status PASS >/dev/null
touch "$(result_for "$id")/evidence/ready.png"
exuvia timeline add --run-id "$id" --title Ready --description Checked --status PASS \
  --screenshot ./evidence/ready.png >/dev/null
expect_exit 64 exuvia timeline add --run-id "$id" --title Bad --description Traversal --status PASS \
  --screenshot ./evidence/../evidence/ready.png
exuvia finish --run-id "$id" --status PASS --summary '- Login worked' >/dev/null
jq -e '.status == "deleted" and .outcome == "PASS"' "$(state_path "$id")" >/dev/null
assert_file_contains "$(result_for "$id")/report.md" '- Login worked'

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

# A normal directory substituted at the same path is as unsafe as a symlink.
# In particular, credential cleanup must never purge another run's files.
id=$(new_run_for linux replaced-results)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
destination=$(result_for "$id")
jq '.secret_bearing=true' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
mv "$destination" "$temp/owned"
mkdir -p "$destination/crashes"
cp "$temp/owned/known_hosts" "$destination/"
print -r -- foreign > "$destination/crashes/file"
print -r -- unrelated > "$destination/report.md"
expect_exit 2 exuvia collect --run-id "$id"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
[[ $(<"$destination/crashes/file") == foreign && $(<"$destination/report.md") == unrelated ]]
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Startup must recheck the directory after cloning, before using the trust
# file or publishing anything at a path a different directory now occupies.
id=$(new_run_for linux moved-during-clone)
destination=$(result_for "$id")
: > "$mock_root/ssh-commands"
MOCK_TART_DELAY_CLONE=1 "$MACLAB_HOME/bin/exuvia" up --run-id "$id" >/dev/null 2>&1 &
controller=$!
for i in {1..500}; do [[ ! -e "$mock_root/clone-started" ]] || break; sleep .01; done
[[ -e "$mock_root/clone-started" ]]
mv "$destination" "$temp/owned-during-clone"
mkdir "$destination"
cp "$temp/owned-during-clone/known_hosts" "$destination/"
print -r -- unrelated > "$destination/ssh-last-error.txt"
touch "$mock_root/clone-continue"
rc=0
wait "$controller" || rc=$?
[[ $rc == 2 && ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" ]]
jq -e '.status == "deleted"' "$(state_path "$id")" >/dev/null
[[ $(<"$destination/ssh-last-error.txt") == unrelated && $(ls -A "$destination" | wc -l) -eq 2 ]]
rm "$mock_root/clone-started" "$mock_root/clone-continue"

# A dying controller must not release a lock still held by the clone tool.
id=$(new_run_for linux orphan-clone)
record=$(state_path "$id")
MOCK_TART_DELAY_CLONE=1 "$MACLAB_HOME/bin/exuvia" up --run-id "$id" >/dev/null &
controller=$!
for i in {1..500}; do [[ ! -e "$mock_root/clone-started" ]] || break; sleep .01; done
[[ -e "$mock_root/clone-started" ]]
kill -KILL "$controller"
wait "$controller" 2>/dev/null || [[ $? == 137 ]]
if exuvia cleanup --run-id "$id" 2>"$temp/orphan-error"; then exit 1; fi
assert_file_contains "$temp/orphan-error" 'cannot claim run'
: > "$mock_root/clone-continue"
vm="maclab2-run-linux-$id"
for i in {1..500}; do /usr/bin/grep -Fxq "$vm" "$mock_root/vms" && break; sleep .01; done
# The parent never witnessed a successful clone. Even after the tool exits,
# require an independent absence proof before allowing the slot to be reused.
expect_exit 2 exuvia cleanup --run-id "$id"
[[ $(<"$state/active/linux/owner") == "run:$id" ]]
/usr/bin/grep -Fxq "$vm" "$mock_root/vms"
/usr/bin/grep -Fxv "$vm" "$mock_root/vms" > "$mock_root/after-clone"
mv "$mock_root/after-clone" "$mock_root/vms"
exuvia cleanup --run-id "$id" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Stop between proving deletion and releasing the slot. Report cannot certify
# success while it is held. A retry of finish re-proves absence and releases it.
id=$(new_run_for linux interrupted-release)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
touch "$state/active/linux/foreign"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary First
jq -e '.status == "deleted" and .outcome == "BLOCKED"' "$record" >/dev/null
expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Early
mv "$state/active/linux/foreign" "$temp/foreign-entry"
exuvia finish --run-id "$id" --status PASS --summary Retry >/dev/null
jq -e '.status == "deleted" and .outcome == "PASS"' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]
# A later, unrelated owner does not prevent rendering the old report.
mock_platform_owner linux later
exuvia report --run-id "$id" --status PASS --summary Historical >/dev/null
[[ $(<"$state/active/linux/owner") == run:later ]]
mv "$state/active/linux" "$temp/later-slot"

# A failed credential clear followed by a failed delete cannot be converted
# to a retained VM. A retry can only delete it, and the report stays blocked.
id=$(new_run_for linux unsafe-retention)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
jq '.secret_bearing=true | .secret_cleanup="unsafe"' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
MOCK_TART_DELETE_FAIL=1 expect_exit 2 exuvia cleanup --run-id "$id"
expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
jq -e '.status == "cleanup_failed"' "$record" >/dev/null
[[ $(<"$state/active/linux/owner") == "run:$id" ]]
exuvia cleanup --run-id "$id" >/dev/null
expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Unsafe

assert_replacement_preserved() {
  local id=$1 vm=$2
  : > "$mock_root/tart-commands"
  expect_exit 2 exuvia cleanup --run-id "$id"
  expect_exit 1 grep -Eq '^(stop|delete) ' "$mock_root/tart-commands"
  grep -Fxq "$vm" "$mock_root/vms"
  grep -Fxv "$vm" "$mock_root/vms" > "$mock_root/after-delete"
  mv "$mock_root/after-delete" "$mock_root/vms"
  exuvia cleanup --run-id "$id" >/dev/null
}

# A lost final inventory after delete cannot authorize a second deletion
# of a VM that later appeared under the same name.
id=$(new_run_for linux reuse-after-delete)
exuvia up --run-id "$id" >/dev/null
cat > "$temp/lost-inventory" <<'MOCK'
#!/bin/zsh
set -eu
if [[ $1 == list && -e "$MOCK_MACLAB_ROOT/deleted" ]]; then exit 1; fi
"$MACLAB_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then touch "$MOCK_MACLAB_ROOT/deleted"; fi
MOCK
chmod +x "$temp/lost-inventory"
MACLAB_TART_BIN="$temp/lost-inventory" expect_exit 2 exuvia cleanup --run-id "$id"
vm="maclab2-run-linux-$id"
expect_exit 1 grep -Fxq "$vm" "$mock_root/vms"
print -r -- "$vm" >> "$mock_root/vms"
assert_replacement_preserved "$id" "$vm"

# A killed delete command may already have removed the owned VM. A stopped
# namesake in the very next inventory cannot turn that into a rejection.
id=$(new_run_for linux reuse-after-signal)
exuvia up --run-id "$id" >/dev/null
cat > "$temp/lost-exit" <<'MOCK'
#!/bin/zsh
set -eu
"$MACLAB_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then
  print -r -- "$2" >> "$MOCK_MACLAB_ROOT/vms"
  kill -KILL $$
fi
MOCK
chmod +x "$temp/lost-exit"
MACLAB_TART_BIN="$temp/lost-exit" expect_exit 2 exuvia cleanup --run-id "$id"
jq -e '.status == "cleanup_failed" and .tart_delete_pending' "$(state_path "$id")" >/dev/null
assert_replacement_preserved "$id" "maclab2-run-linux-$id"

# A VM appearing between the initial inventory and launch job removal
# belongs to someone else. The retry must remember the first absence.
id=$(new_run_for linux reuse-before-delete)
exuvia up --run-id "$id" >/dev/null
vm="maclab2-run-linux-$id"
grep -Fxv "$vm" "$mock_root/vms" > "$mock_root/after-delete"
mv "$mock_root/after-delete" "$mock_root/vms"
cat > "$temp/reappear" <<'MOCK'
#!/bin/zsh
set -eu
if [[ $1 == remove ]]; then echo "$replacement" >> "$MOCK_MACLAB_ROOT/vms"; fi
exec "$MACLAB_HOME/tests/mocks/launchctl" "$@"
MOCK
chmod +x "$temp/reappear"
replacement="$vm" MACLAB_LAUNCHCTL_BIN="$temp/reappear" expect_exit 2 exuvia cleanup --run-id "$id"
assert_replacement_preserved "$id" "$vm"

# If the controller dies after the VM is gone but before the final
# inventory, only cleanup may proceed. Never reconnect to the old address.
id=$(new_run_for linux interrupted-delete)
exuvia up --run-id "$id" >/dev/null
cat > "$temp/dropped-delete" <<'MOCK'
#!/bin/zsh
set -eu
"$MACLAB_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then
  touch "$MOCK_MACLAB_ROOT/delete-finished"
  for i in {1..500}; do [[ ! -e "$MOCK_MACLAB_ROOT/delete-continue" ]] || break; sleep .01; done
fi
MOCK
chmod +x "$temp/dropped-delete"
MACLAB_TART_BIN="$temp/dropped-delete" "$MACLAB_HOME/bin/exuvia" cleanup --run-id "$id" >/dev/null &
controller=$!
for i in {1..500}; do [[ ! -e "$mock_root/delete-finished" ]] || break; sleep .01; done
[[ -e "$mock_root/delete-finished" ]]
kill -KILL "$controller"
wait "$controller" 2>/dev/null || [[ $? == 137 ]]
touch "$mock_root/delete-continue"
jq -e '.status == "stopping"' "$(state_path "$id")" >/dev/null
: > "$mock_root/ssh-commands"
for i in {1..100}; do
  exuvia exec --run-id "$id" -- /usr/bin/true 2>"$temp/after-stop" && exit 1
  grep -Fq 'requires a running guest' "$temp/after-stop" && break
  sleep .01
done
assert_file_contains "$temp/after-stop" 'requires a running guest'
[[ ! -s "$mock_root/ssh-commands" ]]
exuvia cleanup --run-id "$id" >/dev/null

# Historical labels can also collide when the two VM names differ.
for platform in macos linux; do
  if [[ "$platform" == macos ]]; then
    id=linux.job; vm=maclab-linux.job
  else
    id=job; vm=maclab-linux-job
  fi
  new_run_for "$platform" "$id" >/dev/null
  record=$(state_path "$id")
  jq --arg vm "$vm" 'del(.state_schema,.recovery_only,.identity_schema) | .status="running" | .ready_at=.started_at |
      .vm_name=$vm | .launch_label="com.maclab.vm.linux.job"' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  mock_platform_owner "$platform" "$id"
done
: > "$mock_root/launchctl-commands"
expect_exit 2 exuvia cleanup --run-id linux.job
expect_exit 2 exuvia cleanup --run-id job
[[ ! -s "$mock_root/launchctl-commands" ]]
mv "$state/active/linux" "$temp/label-linux"
mv "$state/active/macos" "$temp/label-macos"

# The old Mac and Linux namespaces overlapped. Both historical records are
# plausible owners of the same Tart VM. Neither can claim it for deletion.
vm=maclab-linux-worker
print -r -- "$vm" >> "$mock_root/vms"
for platform in macos linux; do
  if [[ "$platform" == macos ]]; then
    id=linux-worker; label=com.maclab.vm.linux-worker
  else
    id=worker; label=com.maclab.vm.linux.worker
  fi
  new_run_for "$platform" "$id" >/dev/null
  record=$(state_path "$id")
  jq --arg vm "$vm" --arg label "$label" 'del(.state_schema,.recovery_only,.identity_schema) | .status="running" |
      .ready_at=.started_at | .vm_name=$vm | .launch_label=$label' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  mock_platform_owner "$platform" "$id"
done
: > "$mock_root/tart-commands"
expect_exit 2 exuvia cleanup --run-id linux-worker
expect_exit 2 exuvia cleanup --run-id worker
[[ ! -s "$mock_root/tart-commands" && -e "$state/active/linux" && -e "$state/active/macos" ]]
/usr/bin/grep -Fxq "$vm" "$mock_root/vms"

print -r -- 'PASS: strict controller state, exclusive writers, evidence loss and interrupted output'
