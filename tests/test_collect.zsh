#!/bin/zsh
set -euo pipefail
unset MACLAB_TARGETS_FILE
typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-collect.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# Require two actual in-flight SSH calls, without a wall-time assertion. Each
# platform's first probe waits for a peer to arrive before it can return.
export MACLAB_SSH_BIN="$temp/ssh"
cat > "$MACLAB_SSH_BIN" <<'MOCK'
#!/bin/zsh
set -eu
if read -r line; then touch "$bank/read-stdin"; fi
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
  *'/usr/bin/journalctl --user-unit '*)
    # This last read must finish before the adapter marks evidence collected.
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
  export record=$(state_path "$id")
  jq '.ip = "192.0.2.20" | .status = "running"' "$record" > "$record.tmp"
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

# A bad omission flag must not turn a failed state read into permission to
# collect sensitive logs. Finish still owns teardown after that failure.
id=$(new_run_for linux invalid-omissions)
export record=$(state_path "$id") bank="$temp/invalid"
mkdir "$bank"
jq '.ip = "192.0.2.20" | .status = "running" | .secret_bearing = "false"' "$record" > "$record.tmp"
mv "$record.tmp" "$record"
expect_exit 2 exuvia finish --run-id "$id" --status PASS --summary Done
[[ ! -e "$bank/first" && ! -e "$bank/peer" ]]
jq -e '.status == "deleted" and .outcome == "BLOCKED" and .collected_at == null' "$record" >/dev/null

# Remote reads must run in this shell so two requests cannot renew the same
# lease together. A background child cannot change this caller's counter.
source "$MACLAB_HOME/libexec/workflow.zsh"
typeset -i requests=0
remote_exec() { (( ++requests )); }
MACLAB_SELECTED_BACKEND=kvm
collect_log remote "$temp/output" test
(( requests == 1 ))
unset MACLAB_SELECTED_BACKEND
collect_log legacy "$temp/output" test
(( requests == 2 ))
print -r -- 'PASS: overlapping local diagnostics, evidence, and serial remote collection'
