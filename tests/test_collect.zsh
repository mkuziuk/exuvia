#!/bin/zsh
set -euo pipefail
unset MACLAB_TARGETS_FILE
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-collect.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# The mock can spend two seconds waiting for a peer. Give it time to
# report overlap under load. The stalled-probe case sets its own deadline.
export MACLAB_SSH_TIMEOUT_SECONDS=5
export MACLAB_SSH_BIN="$temp/ssh"
cat > "$MACLAB_SSH_BIN" <<'MOCK'
#!/bin/zsh
set -eu
if read -r line; then touch "$bank/read-stdin"; fi
if [[ "$mock" == held ]]; then
  print -r -- $$ > "$bank/child.$$"
  exec /bin/sleep 10
fi
if mkdir "$bank/first" 2>/dev/null; then
  for attempt in {1..100}; do
    [[ -e "$bank/peer" ]] && break
    /bin/sleep 0.02
  done
  [[ ! -e "$bank/peer" ]] || touch "$bank/overlap"
else
  touch "$bank/peer"
fi

case "$*" in
  *'/usr/bin/uname -a'*) print -u2 'probe failed'; exit 1 ;;
  *'/usr/bin/tar -czf '*)
    if [[ -n ${ARCHIVE_STATUS:-} ]]; then exit "$ARCHIVE_STATUS"; fi ;;
  *'/usr/bin/loginctl list-sessions '*)
    [[ ${DROP_SESSION_PROBE:-0} != 1 ]] || exit 255 ;;
  *'/usr/bin/journalctl --user-unit '*)
    # This last read must finish before the adapter marks evidence collected.
    if [[ -n ${swap_logs:-} ]]; then
      mv "$log_dir" "$bank/previous"
      if [[ "$swap_logs" == link ]]; then ln -s "$bank/other" "$log_dir"
      else mv "$bank/other" "$log_dir"; fi
    fi
    /bin/sleep 0.1
    /usr/bin/jq -e '.status == "running" and .collected_at == null' "$record" >/dev/null
    print -r -- 'unit log complete'
    exit 0 ;;
esac
if [[ "$mock" == ssh-windows ]]; then
  # Windows PowerShell can emit progress before and after the JSON on stdout.
  print -ru2 -- '#< CLIXML'
  print -ru2 -- '<Objs><Obj S="progress"/></Objs>'
fi
exec "$MACLAB_HOME/tests/mocks/$mock" "$@"
MOCK
chmod +x "$MACLAB_SSH_BIN"

for platform in macos linux windows; do
  export bank="$temp/$platform"
  mkdir "$bank"
  case "$platform" in
    macos) export mock=ssh ;;
    linux) export mock=ssh-linux ;;
    windows) export mock=ssh-windows ;;
  esac
  id=$(new_run_for "$platform" "collect-$platform")
  mock_platform_owner "$platform" "$id"
  [[ $platform != windows ]] || mock_windows_helpers "$id"
  export record=$(state_path "$id")
  jq '.ip = "192.0.2.20" | .status = "running" | .ready_at = .started_at | .architecture = .expected_architecture' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  result=$(result_for "$id")
  logs="$result/logs"
  exuvia finish --run-id "$id" --app Fixture --status PASS --summary Done \
    <<< 'must not reach a guest' >/dev/null
  [[ -f "$bank/overlap" && ! -e "$bank/read-stdin" ]]
  jq -e '.status == "deleted" and .collected_at and .outcome == "PASS"' "$record" >/dev/null
  case "$platform" in
    macos)
      assert_file_contains "$logs/sw-vers.txt" 'ProductName: macOS'
      [[ -f "$logs/app-unified.log" && -f "$result/crashes/diagnostic-reports.tar.gz" ]] ;;
    linux)
      assert_file_contains "$logs/uname.txt" 'probe failed'
      assert_file_contains "$logs/login-session.txt" 'Type=x11'
      assert_file_contains "$logs/app-unit.log" 'unit log complete' ;;
    windows)
      jq -e '.Caption | contains("Microsoft Windows")' "$logs/windows-version.json" >/dev/null
      jq -e 'length == 1 and .[0].Name == "explorer"' "$logs/processes.json" >/dev/null
      jq -e '.[0].ProviderName == "MaclabFixture"' "$logs/windows-application-events.json" >/dev/null
      jq -e '. == []' "$logs/windows-error-reporting.json" >/dev/null
      for name in windows-version processes windows-application-events windows-error-reporting; do
        assert_file_contains "$logs/$name.stderr.log" '#< CLIXML'
      done
      jq -e '.success' "$logs/interactive-bridge.json" >/dev/null ;;
  esac
done

# Move the log directory while the final SSH command is in flight.
# A regular replacement must be rejected just as a symlink would be.
for swap in link directory; do
  id=$(new_run_for linux "moved-logs-$swap")
  mock_platform_owner linux "$id"
  export bank="$temp/$id" record=$(state_path "$id") mock=ssh-linux
  jq '.status="running" | .ready_at = .started_at | .architecture = .expected_architecture | .ip="192.0.2.10"' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  mkdir -p "$bank/other"
  print original > "$bank/other/app-unit.log"
  logs="$(result_for "$id")/logs"
  log_dir="$logs" swap_logs="$swap" expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Redirected
  [[ -d "$bank/previous" && $(<"$logs/app-unit.log") == original && ! -e "$state/active/linux" ]]
  jq -e '.collected_at == null and .status == "deleted" and .outcome == "BLOCKED"' "$record" >/dev/null
done

# A stale successful timestamp, one dropped SSH call, or a failed archive
# transfer must not let a later report override the failed attempt.
for problem in first-setup retry-setup archive-ssh archive-scp optional-archive login-ssh; do
  platform=macos
  export mock=ssh
  if [[ "$problem" == login-ssh ]]; then platform=linux; mock=ssh-linux; fi
  id=$(new_run_for "$platform" "$problem")
  mock_platform_owner "$platform" "$id"
  export record=$(state_path "$id") bank="$temp/$problem"
  mkdir "$bank"
  jq '.ip = "192.0.2.20" | .status = "running" | .ready_at = .started_at | .architecture = .expected_architecture' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  result=$(result_for "$id")
  finish=(finish --run-id "$id" --status PASS --summary Done)
  case "$problem" in
    *-setup)
      if [[ "$problem" == retry-setup ]]; then
        exuvia collect --run-id "$id" >/dev/null
        mv "$result/crashes" "$bank/previous-crashes"
      fi
      touch "$result/crashes"
      expect_exit 2 exuvia "${finish[@]}" ;;
    archive-ssh) ARCHIVE_STATUS=255 expect_exit 2 exuvia "${finish[@]}" ;;
    archive-scp) MOCK_FAIL_ARCHIVE_PULL=1 expect_exit 2 exuvia "${finish[@]}" ;;
    login-ssh) DROP_SESSION_PROBE=1 expect_exit 2 exuvia "${finish[@]}" ;;
    optional-archive)
      ARCHIVE_STATUS=1 exuvia "${finish[@]}" >/dev/null
      jq -e '.outcome == "PASS" and .collected_at' "$record" >/dev/null
      assert_file_contains "$result/timeline.jsonl" 'no diagnostic archive available'
      continue ;;
  esac
  jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collect_start_at and .collected_at == null' "$record" >/dev/null
  [[ ! -e "$state/active/$platform" && ! -f "$result/crashes/diagnostic-reports.tar.gz" ]]
  expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Retry
  if [[ "$problem" != retry-setup ]]; then
    expect_exit 1 /usr/bin/grep -Fq 'Diagnostics collected' "$result/timeline.jsonl"
  fi
done

# A guest-side probe may fail individually. Losing the connection cannot
# certify collection, even when an earlier attempt had completed.
id=$(new_run_for windows lost-transport)
mock_platform_owner windows "$id"
mock_windows_helpers "$id"
export record=$(state_path "$id") bank="$temp/disconnected" mock=ssh-windows
mkdir "$bank"
jq '.ip = "192.0.2.20" | .status = "running" | .ready_at = .started_at | .architecture = .expected_architecture | .collected_at = .started_at' \
  "$record" > "$record.tmp"
mv "$record.tmp" "$record"
MOCK_WINDOWS_SSH_FAIL=1 expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collected_at == null' "$record" >/dev/null
expect_exit 2 exuvia report --run-id "$id" --status PASS --summary Retry
expect_exit 1 /usr/bin/grep -Fq 'Diagnostics collected' "$(result_for "$id")/timeline.jsonl"

# A malformed flag or a contradiction with other credential evidence must
# block collection without guest calls. Finish still owns teardown.
for problem in malformed missing reset omitted missing-policy missing-uses; do
  id=$(new_run_for linux "invalid-omissions-$problem")
  mock_platform_owner linux "$id"
  export record=$(state_path "$id") bank="$temp/$problem"
  mkdir "$bank"
  jq --arg problem "$problem" '
      .ip = "192.0.2.20" | .status = "running" |
      if $problem == "malformed" then .secret_bearing = "false"
      elif $problem == "missing-policy" then del(.secret_bearing,.secret_uses)
      elif $problem == "missing-uses" then del(.secret_uses)
      elif $problem == "omitted" then .video = {status:"omitted"}
      else .secret_uses = [{alias:"fixture.password",used_at:.started_at}] |
        if $problem == "missing" then del(.secret_bearing) else .secret_bearing = false end
      end' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
  [[ ! -e "$bank/first" && ! -e "$bank/peer" ]]
  jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collected_at == null' "$record" >/dev/null
done

# Interrupt finish during overlapping probes. Every child must be reaped
# and every partial log removed before finish reports the blocked result.
id=$(new_run_for linux interrupted-collection)
mock_platform_owner linux "$id"
export record=$(state_path "$id") bank="$temp/interrupted" mock=held
mkdir "$bank"
jq '.ip = "192.0.2.20" | .status = "running"' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
"$MACLAB_HOME/bin/exuvia" finish --run-id "$id" --status PASS --summary Interrupted >/dev/null 2>&1 &
controller=$!
for attempt in {1..250}; do
  children=("$bank"/child.*(N))
  (( ${#children} < 2 )) || break
  /bin/sleep 0.02
done
(( ${#children} >= 2 ))
kill -TERM "$controller"
rc=0
wait "$controller" || rc=$?
[[ $rc == 143 ]]
for child in "$bank"/child.*; do
  if kill -0 "$(<"$child")" 2>/dev/null; then
    print -u2 'Diagnostic child survived an interrupted finish'
    exit 1
  fi
done
partial=("$(result_for "$id")"/logs/*(ND))
(( ${#partial} == 0 ))
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collected_at == null' "$record" >/dev/null

# A live SSH process can also stop responding without an interrupt. Each
# probe has a deadline, so finish can still reap the group and delete the VM.
id=$(new_run_for linux stalled-collection)
mock_platform_owner linux "$id"
export record=$(state_path "$id") bank="$temp/stalled" mock=held
mkdir "$bank"
jq '.ip = "192.0.2.20" | .status = "running" | .ready_at = .started_at | .architecture = .expected_architecture' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
MACLAB_SSH_TIMEOUT_SECONDS=1 expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Stalled
for child in "$bank"/child.*; do
  if kill -0 "$(<"$child")" 2>/dev/null; then
    print -u2 'Diagnostic child survived a timed-out finish'
    exit 1
  fi
done
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collected_at == null' "$record" >/dev/null

# KVM probes share the worker's lease. Exercise the public command after a
# target change, and require a single renewal and serial calls through its
# tunnel. Older records with no explicit backend also stay serial.
export MACLAB_RUNNER_SSH_BIN="$temp/runner-ssh" MACLAB_SSH_BIN="$temp/serial-ssh"
cat > "$MACLAB_RUNNER_SSH_BIN" <<'MOCK'
#!/bin/zsh
set -eu
print -r -- "$*" >> "$bank/renewals"
jq -ce 'select(.protocol == 1) |
  {protocol:1, success:true, result:({owner, run_id, platform} +
    if .action == "state" then {status:"running", ip:"192.0.2.10"}
    elif .action == "down" then {status:"deleted",
      cleanup_proof:{domain_absent:true, qemu_absent:true, disk_absent:true}}
    else error("unexpected worker action") end)}'
MOCK
cat > "$MACLAB_SSH_BIN" <<'MOCK'
#!/bin/zsh
set -eu
if read -r line; then touch "$bank/read-stdin"; fi
mkdir "$bank/in-flight" || { touch "$bank/parallel"; exit 1; }
trap 'rmdir "$bank/in-flight"' EXIT
print -r -- "$*" >> "$bank/calls"
/bin/sleep 0.02
"$MACLAB_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$MACLAB_RUNNER_SSH_BIN" "$MACLAB_SSH_BIN"
for mode in kvm legacy; do
  export bank="$temp/$mode"
  mkdir "$bank"
  if [[ "$mode" == kvm ]]; then
    export MACLAB_TARGETS_FILE="$temp/kvm.json"
    print -r -- '{"linux":{"host":"mock-runner.invalid","hypervisor":"kvm","architecture":"x86_64"}}' > "$MACLAB_TARGETS_FILE"
  fi
  id=$(new_run_for linux "collect-$mode")
  mock_platform_owner linux "$id"
  unset MACLAB_TARGETS_FILE
  record=$(state_path "$id")
  jq '.ip = "192.0.2.10" | .status = "running" |
      if .hypervisor == "kvm" then .runner_lease_at = 0
      else del(.hypervisor,.execution_host) end' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
  exuvia collect --run-id "$id" <<< 'must not reach a guest' >/dev/null
  [[ ! -e "$bank/parallel" && ! -e "$bank/in-flight" && ! -e "$bank/read-stdin" ]]
  assert_file_contains "$bank/calls" '/usr/bin/uname -a'
  assert_file_contains "$bank/calls" '/usr/bin/journalctl --user-unit'
  jq -e '.collected_at and .status == "running"' "$record" >/dev/null
  if [[ "$mode" == kvm ]]; then
    (( $(wc -l < "$bank/renewals") == 1 ))
    assert_file_contains "$bank/renewals" 'mock-runner.invalid'
    assert_file_contains "$bank/calls" "maclab-tunnel $id $(jq -r .runner_owner "$record")"
    expect_exit 1 grep -vFq 'ProxyCommand=' "$bank/calls"
  else
    [[ ! -e "$bank/renewals" ]]
    expect_exit 1 grep -Fq 'ProxyCommand=' "$bank/calls"
  fi
  exuvia cleanup --run-id "$id" >/dev/null
done
print -r -- 'PASS: overlapping local diagnostics, evidence, and serial remote collection'
