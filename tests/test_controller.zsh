#!/bin/zsh
# Exercise the compiled CLI across process, file and recovery boundaries.
set -euo pipefail
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-controller.XXXXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export EXUVIA_TARGETS_FILE="$EXUVIA_HOME/config/targets.local.json"
export EXUVIA_JQ_BIN=/usr/bin/false

[[ $("$EXUVIA_HOME/bin/exuvia" state-dir) == "$state" ]]
[[ $("$EXUVIA_HOME/target/release/exuvia" state-dir) == "$state" ]]

# The release build must resolve installed roots without a second shell.
# This checkout deliberately has no libexec/state-dir.zsh fallback.
mkdir -p "$temp/installed/"{config,target/release}
ln -s "$EXUVIA_HOME/target/release/exuvia" "$temp/installed/target/release/exuvia"
configured=(env -u EXUVIA_STATE_DIR EXUVIA_HOME="$temp/installed" "$EXUVIA_HOME/bin/exuvia")
pointer="$temp/installed/config/state-dir.local"
print -r -- "${state:A}" > "$pointer"
[[ $("${configured[@]}" state-dir) == "${state:A}" ]]
cp "$EXUVIA_HOME/config/pins.zsh" "$temp/installed/config/"
new_results=(env -u EXUVIA_RESULTS_DIR "${configured[@]}" new-run --repo "$repo" --platform linux)
ln -s "$results" "$state/results"
expect_exit 2 "${new_results[@]}" --run-id redirected
[[ ! -e "$state/runs/redirected" ]]
unlink "$state/results"
"${new_results[@]}" --run-id shared >/dev/null
[[ "$(result_for shared)" == "${state:A}/results/"* ]]
"${configured[@]}" new-run --repo "$repo" --platform linux --run-id override >/dev/null
[[ "$(result_for override)" == "${results:A}/"* ]]
env -u EXUVIA_RESULTS_DIR EXUVIA_STATE_DIR="$temp/installed/.state" EXUVIA_HOME="$temp/installed" \
  "$EXUVIA_HOME/bin/exuvia" new-run --repo "$repo" --platform linux --run-id local-root >/dev/null
[[ $(jq -r .result_dir "$temp/installed/.state/runs/local-root/state.json") == "${temp:A}/installed/results/"* ]]
ln -s "$state" "$temp/alias"
for invalid in relative / "${temp:A}/alias" $'broken\npath' $'\xff'; do
  print -r -- "$invalid" > "$pointer"
  expect_exit 2 "${configured[@]}" state-dir
done

# A build from another set of pins must not select a template. Existing
# state and cleanup stay available while the new binary is being built.
mkdir -p "$temp/changed/config"
cp "$EXUVIA_HOME/config/pins.zsh" "$temp/changed/config/pins.zsh"
print -r -- '# changed pins' >> "$temp/changed/config/pins.zsh"
stale=(env EXUVIA_HOME="$temp/changed" "$EXUVIA_HOME/target/release/exuvia")
expect_exit 2 "${stale[@]}" new-run --repo "$repo" --run-id stale
[[ ! -e "$state/runs/stale" ]]

# Both a conflicting target and a conflicting persisted route must fail
# before reserving a destination or probing any adapter.
print -r -- '{"linux":{"host":"local","host":"other","hypervisor":"kvm","architecture":"x86_64"}}' > "$temp/targets"
EXUVIA_TARGETS_FILE="$temp/targets" expect_exit 2 exuvia new-run --repo "$repo" --run-id bad --platform linux
print -r -- '{"linux":["local","tart","aarch64"]}' > "$temp/targets"
EXUVIA_TARGETS_FILE="$temp/targets" expect_exit 2 exuvia new-run --repo "$repo" --run-id bad --platform linux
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
python3 - "$record" "$EXUVIA_HOME/bin/exuvia" "$id" <<'PY'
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

# Manual pulls are write-once. A collision, traversal or unsafe ancestor
# must be rejected before starting SCP, even for an empty directory.
destination=$(result_for "$id")
cat > "$temp/receive" <<'MOCK'
#!/bin/zsh
set -eu
dest=${@[-1]}
print -r -- invoked >> "$MOCK_EXUVIA_ROOT/receive-commands"
case "${MOCK_RECEIVE:-file}" in
  file) print -r -- incoming > "$dest" ;;
  lost-lock)
    print -r -- incoming > "$dest"
    print -r -- run:another > "$EXUVIA_STATE_DIR/active/linux/owner"
    ;;
  none) exit 0 ;;
  symlink) ln -s "$foreign" "$dest" ;;
  *)
    mkdir -p "$dest/nested"
    print -r -- incoming > "$dest/nested/guest.txt"
    case "$MOCK_RECEIVE" in
      link) ln -s "$foreign" "$dest/nested/bad" ;;
      hardlink) ln "$foreign" "$dest/nested/bad" ;;
      pipe) mkfifo "$dest/nested/bad" ;;
      interrupt) kill -TERM "$PPID" ;;
      newline) touch "$dest/nested/"$'broken\nname' ;;
    esac ;;
esac
# A different writer can claim the destination before SCP returns.
if [[ -n ${race:-} ]]; then
  [[ ! -e "$race" ]] || exit 1
  if [[ $MOCK_RECEIVE == file ]]; then
    print -r -- original > "$race"
  else
    mkdir "$race"
  fi
fi
exit "${MOCK_RECEIVE_EXIT:-0}"
MOCK
chmod +x "$temp/receive"
receive=(env EXUVIA_SCP_BIN="$temp/receive" "$EXUVIA_HOME/bin/exuvia" pull --run-id "$id" /tmp/file)
print -r -- complete > "$destination/evidence/last.txt"
print -r -- untouched > "$temp/unrelated"
mkdir "$destination/evidence/empty"
ln -s "$temp" "$destination/evidence/link"
ln -s "$temp/absent" "$destination/evidence/dangling"
for name in evidence evidence/empty evidence/last.txt known_hosts evidence/link/file evidence/dangling; do
  expect_exit 2 "${receive[@]}" "$name"
done
expect_exit 64 "${receive[@]}" "$destination/evidence/last.txt"
expect_exit 64 "${receive[@]}" evidence/../escape
[[ ! -e "$mock_root/receive-commands" && $(<"$destination/evidence/last.txt") == complete ]]

# A partial, missing or unsafe transfer cannot publish any of its tree.
for mode in file tree; do
  MOCK_RECEIVE_EXIT=1 MOCK_RECEIVE=$mode expect_exit 2 "${receive[@]}" logs/incomplete/leaf
  [[ ! -e "$destination/logs/incomplete" ]]
  race_path="$destination/evidence/race-$mode"
  MOCK_RECEIVE=$mode race="$race_path" expect_exit 2 "${receive[@]}" "evidence/race-$mode"
done
[[ $(<"$destination/evidence/race-file") == original && -d "$destination/evidence/race-tree" ]]
[[ -z $(ls -A "$destination/evidence/race-tree") ]]
MOCK_RECEIVE=interrupt expect_exit 143 "${receive[@]}" logs/interrupted/leaf
[[ ! -e "$destination/logs/interrupted" ]]
MOCK_RECEIVE=tree race="$destination/logs/claimed" expect_exit 2 "${receive[@]}" logs/claimed/leaf
[[ -d "$destination/logs/claimed" && -z $(ls -A "$destination/logs/claimed") ]]
MOCK_RECEIVE=lost-lock expect_exit 2 "${receive[@]}" evidence/lost-owner
[[ $(<"$state/active/linux/owner") == run:another && ! -e "$destination/evidence/lost-owner" ]]
print -r -- "run:$id" > "$state/active/linux/owner"
for mode in none symlink link hardlink pipe newline; do
  MOCK_RECEIVE=$mode foreign="$temp/unrelated" expect_exit 2 "${receive[@]}" "evidence/$mode-rejected"
  [[ ! -e "$destination/evidence/$mode-rejected" && ! -L "$destination/evidence/$mode-rejected" ]]
done
[[ $(<"$temp/unrelated") == untouched && $(stat -f %l "$temp/unrelated") == 1 ]]
[[ -z $(find "$destination" -name '.pull-*' -print) ]]

# A fresh file or tree can be read immediately under the exact given name.
[[ $("${receive[@]}" 'new file') == "$destination/new file" ]]
[[ $(<"$destination/new file") == incoming ]]
MOCK_RECEIVE=tree "${receive[@]}" logs/nested/first >/dev/null
[[ $(<"$destination/logs/nested/first/nested/guest.txt") == incoming ]]
: > "$mock_root/receive-commands"
expect_exit 2 "${receive[@]}" 'new file'
expect_exit 2 "${receive[@]}" logs/nested/first
[[ ! -s "$mock_root/receive-commands" ]]

# A transfer can finish in its original directory after that directory
# has moved. Neither publication nor cleanup may follow the old spelling.
cat > "$temp/swap-stage" <<'MOCK'
#!/bin/zsh
set -eu
dest=${@[-1]}
if [[ "$dest" == /* ]]; then dir=${dest:h}; else dir=$PWD; fi
[[ "$dir" == "$root"/.* ]] || exit 1
if [[ $kind == capture ]]; then
  "$EXUVIA_HOME/tests/mocks/scp-recording" "$@"
  # Both pulls must enter the original staging directory before either
  # returns. Only one of them replaces it, so the substitute stays put.
  shot=window
  [[ "${@[-2]}" == *.desktop.png ]] && shot=desktop
  : > "$work/$shot"
  for i in {1..250}; do
    [[ -e "$work/window" && -e "$work/desktop" ]] && break
    /bin/sleep 0.02
  done
  if [[ ! -e "$work/window" || ! -e "$work/desktop" ]]; then
    : > "$work/timeout"
    exit 1
  fi
  [[ $shot == desktop ]] || exit 0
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
for kind in pull nested capture; do
  for swap in directory link; do
    work="$temp/$kind-$swap"
    mkdir "$work"
    if [[ $kind == pull ]]; then
      action=(pull --run-id "$id" /tmp/file "evidence/pull-$swap.txt")
    elif [[ $kind == nested ]]; then
      action=(pull --run-id "$id" /tmp/file "logs/fresh-$swap/name.txt")
    else
      action=(observe --run-id "$id" --name "staging-$swap" --app 'Exuvia Fixture')
    fi
    expect_exit 2 env EXUVIA_SCP_BIN="$temp/swap-stage" kind="$kind" swap="$swap" root="$destination" work="$work" \
      "$EXUVIA_HOME/bin/exuvia" "${action[@]}"
    replacement=$(<"$work/replacement")
    [[ $(<"$replacement") == substitute && $(<"${replacement:h}/unrelated") == other ]]
    [[ $(<"$destination/evidence/last.txt") == complete && ! -e "$destination/evidence/staging-$swap.png" ]]
    if [[ $kind == capture ]]; then
      [[ -e "$work/window" && -e "$work/desktop" && ! -e "$work/timeout" ]]
      [[ ! -e "$destination/evidence/staging-$swap.desktop.png" ]]
      jq -e '.checkpoint_rejected and (.success | not)' "$destination/evidence/staging-$swap.json" >/dev/null
    fi
    [[ ! -e "$destination/evidence/pull-$swap.txt" && ! -e "$destination/logs/fresh-$swap" ]]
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
expect_exit 2 env EXUVIA_SCP_BIN="$temp/swap-parent" root="$destination" \
  "$EXUVIA_HOME/bin/exuvia" pull --run-id "$id" /tmp/file evidence/new.txt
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
expect_exit 1 /usr/bin/grep -Fxq "exuvia-run-linux-$id" "$mock_root/vms"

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
  jq '.application = {status:"installing", started_at:.started_at, installer_exited:null,
        previous:{sha256:["damaged"]}, setup:{status:"manual"}} | .extra_proof = {future:1}' \
    "$record" > "$temp/broken-application"
  cp "$temp/broken-application" "$record"
  : > "$mock_root/ssh-commands"
  expect_exit 2 exuvia exec --run-id "$id" -- hostname
  expect_exit 2 exuvia down --run-id "$id" --keep-on-failure
  if [[ $command == finish ]]; then
    expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
  else
    exuvia cleanup --run-id "$id" >/dev/null
  fi
  jq -e --slurpfile broken "$temp/broken-application" '
    .status == "deleted" and .application == $broken[0].application
    and .extra_proof.future == 1 and .outcome != "PASS"' "$record" >/dev/null
  [[ ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" && ! -e "$destination/report.md" ]]
done

# A guarded finish may repair the damaged field during teardown. That must
# never turn skipped diagnostics into a passing rerender, even on a new CLI.
for key in outcome finished_at ready_at start_requested_at; do
  id=$(new_run_for linux "damaged-$key")
  exuvia up --run-id "$id" >/dev/null
  record=$(state_path "$id")
  jq --arg key "$key" '
    if $key == "finished_at" then .session.finished_at = []
    elif $key == "ready_at" then .session.guest.ready_at = "invalid"
    else .[$key] = [] end' "$record" > "$temp/damaged-state"
  cp "$temp/damaged-state" "$record"
  : > "$mock_root/ssh-commands"
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
  jq -e '.status == "deleted" and .outcome == "BLOCKED" and .blocked_reason
      and (.collect_start_at | not) and (.collected_at | not)' "$record" >/dev/null
  [[ ! -s "$mock_root/ssh-commands" && ! -e "$state/active/linux" ]]
  if [[ $key == finished_at || $key == ready_at ]]; then
    jq -e --slurpfile damaged "$temp/damaged-state" '
      .damaged_session == $damaged[0].session and (.session.finished_at | type) == "string"
      and .session.guest == null' "$record" >/dev/null
  fi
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
jq '.session.finished_at = [] | .fusion_directory = false | .runner_owner = 42 |
    .start_requested_at = 17 | .session.vm_start_at = 17 | .session.guest.ready_at = false | .blocked_reason = {}' \
  "$record" > "$temp/owned-tart"
jq '.tart_clone_confirmed = "true"' "$temp/owned-tart" > "$record"
: > "$mock_root/tart-commands"
expect_exit 2 exuvia cleanup --run-id "$id"
[[ ! -s "$mock_root/tart-commands" && -e "$state/active/linux" ]]
cp "$temp/owned-tart" "$record"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
exuvia cleanup --run-id "$id" >/dev/null
jq -e --slurpfile original "$temp/owned-tart" '
    .status == "deleted" and (.session.finished_at | type) == "string" and
    .fusion_directory == false and .runner_owner == 42 and
    .start_requested_at == 17 and .damaged_session == $original[0].session and .blocked_reason == {}' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Unsupported records must stay byte-for-byte unchanged, even on cleanup.
id=$(new_run_for linux unknown-schema)
record=$(state_path "$id")
cp "$record" "$temp/valid-state"
for patch in 'del(.state_schema)' '.state_schema = 1' '.state_schema = 3' '.state_schema = null' \
             '.identity_schema = 2' '.recovery_only = false' '.hypervisor = null' \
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

# A valid owner and genuine clone receipt cannot make an unversioned record
# safe to use. Check the guarded finish path as well as direct cleanup.
id=$(new_run_for linux unversioned)
exuvia up --run-id "$id" >/dev/null
record=$(state_path "$id")
mv "$record" "$temp/owned-state"
jq 'del(.state_schema)' "$temp/owned-state" > "$record"
cp "$record" "$temp/unversioned"
: > "$mock_root/ssh-commands"
: > "$mock_root/tart-commands"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Rejected
expect_exit 1 exuvia report --run-id "$id" --status PASS --summary Rejected
expect_exit 2 exuvia cleanup --run-id "$id"
cmp "$temp/unversioned" "$record"
[[ ! -s "$mock_root/ssh-commands" && ! -s "$mock_root/tart-commands" ]]
[[ $(<"$state/active/linux/owner") == "run:$id" ]]
mv "$temp/owned-state" "$record"

# A missing result-directory receipt permits teardown but never adoption
# of a replacement directory for evidence or a later report.
destination=$(result_for "$id")
jq 'del(.result_directory)' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
mv "$destination" "$temp/before-replacement"
exuvia down --run-id "$id" >/dev/null
jq -e '.status == "deleted" and .result_directory == null' "$record" >/dev/null
mkdir "$destination"
touch "$destination/foreign"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Rejected
expect_exit 1 exuvia report --run-id "$id" --status PASS --summary Rejected
[[ $(ls -A "$destination") == foreign && ! -e "$state/active/linux" ]]

# A live address alone cannot authorize commands. Even a matching untyped
# lock cannot be used to connect to the guest or delete it.
id=$(new_run_for linux untyped-owner)
exuvia up --run-id "$id" >/dev/null
mv "$state/active/linux" "$temp/slot"
: > "$mock_root/ssh-commands"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
expect_exit 2 exuvia collect --run-id "$id"
[[ ! -s "$mock_root/ssh-commands" ]]
mv "$temp/slot" "$state/active/linux"
print -r -- "$id" > "$state/active/linux/owner"
: > "$mock_root/tart-commands"
expect_exit 2 exuvia exec --run-id "$id" -- hostname
expect_exit 2 exuvia collect --run-id "$id"
expect_exit 2 exuvia cleanup --run-id "$id"
[[ ! -s "$mock_root/ssh-commands" && ! -s "$mock_root/tart-commands" ]]
[[ $(<"$state/active/linux/owner") == "$id" ]]
print -r -- "run:$id" > "$state/active/linux/owner"
exuvia cleanup --run-id "$id" >/dev/null

# A preflight reservation alone never proves that a same-named destination
# belongs to this run.
for platform in macos linux windows; do
  id=$(new_run_for "$platform" "reserved-$platform")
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
  jq -e '.status == "created" and (has("start_requested_at") or has("session") | not)' "$record" >/dev/null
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
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .session.finished_at and .session.guest == null' "$record" >/dev/null
[[ ! -e "$state/active/linux" ]]
expect_exit 2 exuvia report --run-id "$id" --status PASS_WITH_RETRY --summary Retry

# Read only settings used by the command. UI configuration must not bar
# status or recovery, and a bullet in free text must not break finish.
id=$(new_run_for linux unrelated-timeouts)
expect_exit 2 "${stale[@]}" up --run-id "$id"
exuvia up --run-id "$id" >/dev/null
EXUVIA_UI_TIMEOUT_SECONDS=0 "${stale[@]}" status --run-id "$id" >/dev/null
EXUVIA_UI_TIMEOUT_SECONDS=0 EXUVIA_SESSION_TIMEOUT_SECONDS=invalid \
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
python3 - "$EXUVIA_HOME/bin/exuvia" "$id" <<'PY'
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
jq '.credentials = {status:"pending",uses:[{alias:"fixture.password",used_at:.started_at,field:("a" * 64)}]}' "$record" > "$record.tmp"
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
MOCK_TART_DELAY_CLONE=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$id" >/dev/null 2>&1 &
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
MOCK_TART_DELAY_CLONE=1 "$EXUVIA_HOME/bin/exuvia" up --run-id "$id" >/dev/null &
controller=$!
for i in {1..500}; do [[ ! -e "$mock_root/clone-started" ]] || break; sleep .01; done
[[ -e "$mock_root/clone-started" ]]
kill -KILL "$controller"
wait "$controller" 2>/dev/null || [[ $? == 137 ]]
if exuvia cleanup --run-id "$id" 2>"$temp/orphan-error"; then exit 1; fi
assert_file_contains "$temp/orphan-error" 'cannot claim run'
: > "$mock_root/clone-continue"
vm="exuvia-run-linux-$id"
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
jq '.credentials = {status:"unsafe",uses:[],reason:"clear failed"}' "$record" > "$record.tmp"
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
if [[ $1 == list && -e "$MOCK_EXUVIA_ROOT/deleted" ]]; then exit 1; fi
"$EXUVIA_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then touch "$MOCK_EXUVIA_ROOT/deleted"; fi
MOCK
chmod +x "$temp/lost-inventory"
EXUVIA_TART_BIN="$temp/lost-inventory" expect_exit 2 exuvia cleanup --run-id "$id"
vm="exuvia-run-linux-$id"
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
"$EXUVIA_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then
  print -r -- "$2" >> "$MOCK_EXUVIA_ROOT/vms"
  kill -KILL $$
fi
MOCK
chmod +x "$temp/lost-exit"
EXUVIA_TART_BIN="$temp/lost-exit" expect_exit 2 exuvia cleanup --run-id "$id"
jq -e '.status == "cleanup_failed" and .tart_delete_pending' "$(state_path "$id")" >/dev/null
assert_replacement_preserved "$id" "exuvia-run-linux-$id"

# A VM appearing between the initial inventory and launch job removal
# belongs to someone else. The retry must remember the first absence.
id=$(new_run_for linux reuse-before-delete)
exuvia up --run-id "$id" >/dev/null
vm="exuvia-run-linux-$id"
grep -Fxv "$vm" "$mock_root/vms" > "$mock_root/after-delete"
mv "$mock_root/after-delete" "$mock_root/vms"
cat > "$temp/reappear" <<'MOCK'
#!/bin/zsh
set -eu
if [[ $1 == remove ]]; then echo "$replacement" >> "$MOCK_EXUVIA_ROOT/vms"; fi
exec "$EXUVIA_HOME/tests/mocks/launchctl" "$@"
MOCK
chmod +x "$temp/reappear"
replacement="$vm" EXUVIA_LAUNCHCTL_BIN="$temp/reappear" expect_exit 2 exuvia cleanup --run-id "$id"
assert_replacement_preserved "$id" "$vm"

# If the controller dies after the VM is gone but before the final
# inventory, only cleanup may proceed. Never reconnect to the old address.
id=$(new_run_for linux interrupted-delete)
exuvia up --run-id "$id" >/dev/null
cat > "$temp/dropped-delete" <<'MOCK'
#!/bin/zsh
set -eu
"$EXUVIA_HOME/tests/mocks/tart-platform" "$@"
if [[ $1 == delete ]]; then
  touch "$MOCK_EXUVIA_ROOT/delete-finished"
  for i in {1..500}; do [[ ! -e "$MOCK_EXUVIA_ROOT/delete-continue" ]] || break; sleep .01; done
fi
MOCK
chmod +x "$temp/dropped-delete"
EXUVIA_TART_BIN="$temp/dropped-delete" "$EXUVIA_HOME/bin/exuvia" cleanup --run-id "$id" >/dev/null &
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

# Substituting another live run's exact VM name or launch label must block
# cleanup before it touches either guest.
for platform in macos linux; do
  id=$(new_run_for "$platform" "label-$platform")
  ssh_mock=ssh
  if [[ $platform == linux ]]; then ssh_mock=ssh-linux; fi
  EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/$ssh_mock" exuvia up --run-id "$id" >/dev/null
  cp "$(state_path "$id")" "$temp/valid-$platform"
done
for platform in macos linux; do
  id="label-$platform"
  record=$(state_path "$id")
  other=linux
  if [[ $platform == linux ]]; then other=macos; fi
  for field in vm_name launch_label; do
    jq --arg key "$field" --slurpfile other "$temp/valid-$other" '.[$key] = $other[0][$key]' \
      "$temp/valid-$platform" > "$record"
    : > "$mock_root/tart-commands"
    : > "$mock_root/launchctl-commands"
    expect_exit 2 exuvia cleanup --run-id "$id"
    [[ ! -s "$mock_root/tart-commands" && ! -s "$mock_root/launchctl-commands" ]]
    [[ $(<"$state/active/$platform/owner") == "run:$id" ]]
    grep -Fxq "exuvia-run-$other-label-$other" "$mock_root/vms"
  done
  cp "$temp/valid-$platform" "$record"
done
exuvia cleanup --run-id label-linux >/dev/null
exuvia cleanup --run-id label-macos >/dev/null

print -r -- 'PASS: strict controller state, exclusive writers, evidence loss and interrupted output'
