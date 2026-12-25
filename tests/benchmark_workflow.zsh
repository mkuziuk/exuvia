#!/bin/zsh
# One VM-free sample. A trusted source tree argument lets the same driver
# measure an earlier revision with that revision's own matching mocks.
set -euo pipefail
zmodload zsh/datetime

count_jq=false
profiles=(macos linux windows)
migrate_after=""
zparseopts -D -E -count-jq=count_options -include-x64=x64_options -migrate-after:=migration -retry-ssh=retry_options
(( ! $#count_options )) || count_jq=true
if (( $#migration )); then
  (( $# == 2 && $#migration == 2 && ! $#count_options && ! $#retry_options )) && [[ $migration[2] == (create|start|timeline) ]] || {
    print -u2 'usage: benchmark_workflow.zsh [--include-x64] --migrate-after create|start|timeline shell-tree rust-tree'
    exit 64
  }
  migrate_after=$migration[2]
  destination=${2:A}
elif (( $# > 1 )); then
  print -u2 'usage: benchmark_workflow.zsh [--count-jq] [--include-x64] [--retry-ssh] [source-tree]'
  exit 64
fi
root=${1:-${0:A:h:h}}
typeset -gr MACLAB_HOME=${root:A}
temp=$(mktemp -d /tmp/maclab-benchmark.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_TARGETS_FILE="$MACLAB_HOME/config/targets.local.json" MACLAB_RUNNER_SSH_BIN=/usr/bin/false
export MACLAB_UI_TIMEOUT_SECONDS=5 MACLAB_SSH_TIMEOUT_SECONDS=5 MOCK_CONSENT=none
touch "$temp/fixture.zip" "$temp/fixture.msi"
print -r -- 'Architecture: all' > "$temp/control"
/usr/bin/tar -czf "$temp/control.tar.gz" -C "$temp" control
/usr/bin/tar -cf "$temp/fixture.deb" -C "$temp" control.tar.gz
if (( $#x64_options )); then
  profiles+=(linux-x64 windows-x64)
  print -r -- 'Architecture: amd64' > "$temp/control"
  /usr/bin/tar -czf "$temp/control.tar.gz" -C "$temp" control
  /usr/bin/tar -cf "$temp/fixture.amd64.deb" -C "$temp" control.tar.gz
  # Mock only the separate ARM64 template and its verified translation profile.
  print -r -- "$MACLAB_LINUX_X64_TEMPLATE_NAME" >> "$mock_root/vms"
  jq --arg template "$MACLAB_LINUX_X64_TEMPLATE_NAME" \
    --arg hash "$(shasum -a 256 "$temp/fixture.amd64.deb" | cut -d' ' -f1)" \
    '. + {template:$template, translation:"rosetta", x64_proof:"passed", fixture_sha256:$hash}' \
    "$state/template-manifest-linux.json" > "$state/template-manifest-linux-x64.json"
fi

# Counting controller jq processes adds an extra shell per invocation.
# Keep those runs separate so the elapsed times stay comparable.
if [[ "$count_jq" == true ]]; then
  cat > "$temp/jq" <<'JQ'
#!/bin/zsh
print -r -- 1 >> "$MOCK_MACLAB_ROOT/jq-count"
exec /usr/bin/jq "$@"
JQ
  chmod +x "$temp/jq"
  export MACLAB_JQ_BIN="$temp/jq"
  metric=jq
else
  export MACLAB_JQ_BIN=/usr/bin/jq
  metric=ms
fi

measure() {
  local stage=$1 start value ssh scp
  shift
  if [[ -n "$migrate_after" ]]; then
    exuvia "$@" >/dev/null
    return
  fi
  : > "$mock_root/jq-count"
  : > "$mock_root/ssh-commands"
  : > "$mock_root/ssh-windows-commands"
  : > "$mock_root/scp-commands"
  # Only the controller decides when to retry. Reset the mock for each guest
  # and verify the exact sequence outside the timed interval.
  if (( $#retry_options )) && [[ $stage == start ]]; then
    local -x MOCK_SSH_MISS_ONCE=1
    : > "$mock_root/ssh-probes"
  fi
  start=$EPOCHREALTIME
  exuvia "$@" >/dev/null
  value=$(( (EPOCHREALTIME - start) * 1000 ))
  if (( $#retry_options )) && [[ $stage == start && $(<"$mock_root/ssh-probes") != $'miss\nready' ]]; then
    print -u2 "$profile expected exactly one failed SSH readiness probe and one successful retry"
    exit 1
  fi
  if [[ "$count_jq" == true ]]; then value=$(wc -l < "$mock_root/jq-count"); fi
  ssh=$(cat "$mock_root/ssh-commands" "$mock_root/ssh-windows-commands" | wc -l)
  scp=$(wc -l < "$mock_root/scp-commands")
  printf '%s\t%s\t%.1f\t%d\t%d\n' "$profile" "$stage" "$value" "$ssh" "$scp"
  total=$((total + value))
  total_ssh=$((total_ssh + ssh))
  total_scp=$((total_scp + scp))
}

prepare_run() {
  measure create new-run --platform "$platform" "${flags[@]}" --repo "$repo" --run-id "$id"
  [[ $migrate_after != create ]] || return 0
  local input=BENCH_FILE_${profile//-/_} expected=BENCH_SHA_${profile//-/_}
  local -a app=()
  if [[ -n ${(P)input:-} && $platform == windows ]]; then app=(--app-name MaclabFixture); fi
  measure start start --run-id "$id" --artifact "${(P)input:-$temp/fixture.$extension}" "${app[@]}"
  if [[ -n ${(P)input:-} ]]; then
    [[ $(jq -er .artifact_sha256 "$(state_path "$id")") == "${(P)expected}" ]] || {
      print -u2 "$profile benchmark input did not match the recorded SHA-256"
      exit 1
    }
  fi
  [[ $migrate_after != start ]] || return 0
  measure observe observe --run-id "$id" --name ready --window-title 'Maclab Fixture'
  measure timeline timeline add --run-id "$id" --name ready --status PASS --title Ready --description 'Inspected fixture'
}

reject_pass() {
  local rc=0
  "${rust[@]}" report --run-id "$id" --status PASS --summary Legacy >/dev/null 2>&1 || rc=$?
  # Opening a report may fail before the report writer performs its own checks.
  [[ ( $rc == 1 || $rc == 2 ) && ! -e "$result/report.md" ]]
}

check_migration() {
  local record=$(state_path "$id") result=$(result_for "$id")
  local -a rust=(env MACLAB_HOME="$destination" "$destination/bin/exuvia")
  jq -e --arg stage "$migrate_after" '(has("state_schema") | not) and
    (if $stage == "create" then .status == "created"
     else .status == "running" and .ready_at and .installed_at and .app_launched end)' "$record" >/dev/null
  cp "$record" "$temp/original"
  cp "$result/timeline.jsonl" "$temp/ledger"
  if [[ $migrate_after == timeline ]]; then
    [[ -s "$result/evidence/ready.png" && -s "$result/evidence/ready.json" ]]
    cp -R "$result/evidence" "$temp/evidence-$profile"
  fi
  : > "$mock_root/ssh-commands"
  : > "$mock_root/ssh-windows-commands"
  : > "$mock_root/scp-commands"

  # Reading an old run must not migrate it or authorize new guest operations.
  "${rust[@]}" status --run-id "$id" > "$temp/status"
  jq -se 'length == 2 and .[0] == .[1]' "$temp/original" "$temp/status" >/dev/null
  cmp "$temp/original" "$record"
  expect_exit 2 "${rust[@]}" up --run-id "$id"
  expect_exit 2 "${rust[@]}" exec --run-id "$id" -- hostname
  expect_exit 2 "${rust[@]}" collect --run-id "$id"
  expect_exit 2 "${rust[@]}" timeline add --run-id "$id" --title New --description Rejected --status PASS
  expect_exit 2 "${rust[@]}" down --run-id "$id" --keep-on-failure
  reject_pass
  cmp "$temp/ledger" "$result/timeline.jsonl"

  # Only the lifecycle state may change. Check every original pin, receipt
  # and platform-specific field, including the two emulation profiles.
  "${rust[@]}" cleanup --run-id "$id" >/dev/null
  jq -e --slurpfile original "$temp/original" '. as $new |
    .state_schema == 1 and .recovery_only == true and .status == "deleted" and .outcome == null and
    all($original[0] | del(.status) | to_entries[]; .key as $k | ($new | has($k)) and $new[$k] == .value)' \
    "$record" >/dev/null
  [[ ! -e "$state/active/$platform" ]]
  head -n "$(awk 'END {print NR}' "$temp/ledger")" "$result/timeline.jsonl" | cmp "$temp/ledger" -
  cp "$record" "$temp/migrated"
  cp "$result/timeline.jsonl" "$temp/cleaned-ledger"
  "${rust[@]}" cleanup --run-id "$id" >/dev/null
  reject_pass
  cmp "$temp/migrated" "$record"
  cmp "$temp/cleaned-ledger" "$result/timeline.jsonl"
  if [[ $migrate_after == timeline ]]; then
    diff -r "$temp/evidence-$profile" "$result/evidence"
  fi
  [[ ! -s "$mock_root/ssh-commands" && ! -s "$mock_root/ssh-windows-commands" && ! -s "$mock_root/scp-commands" ]]
}

[[ -n "$migrate_after" ]] || printf 'platform\tstage\t%s\tssh\tscp\n' "$metric"
for profile in "${profiles[@]}"; do
  platform=${profile%-x64}
  flags=()
  case "$platform" in
    macos) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh"; extension=zip ;;
    linux) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux"; extension=deb ;;
    windows) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows"; extension=msi ;;
  esac
  case "$profile" in
    linux-x64) flags=(--linux-x64); extension=amd64.deb ;;
    windows-x64) export MOCK_WINDOWS_PE_ARCH=x64 ;;
  esac
  id="bench-$profile"
  total=0
  total_ssh=0
  total_scp=0
  prepare_run
  if [[ -n "$migrate_after" ]]; then
    check_migration
    print -r -- "$profile"
    continue
  fi
  measure finish finish --run-id "$id" --status PASS --summary Done
  jq -e '.ready_at and .installed_at and .app_launched and .collected_at and .status == "deleted" and .outcome == "PASS"' \
    "$(state_path "$id")" >/dev/null
  result=$(result_for "$id")
  [[ -s "$result/evidence/ready.png" && -s "$result/evidence/ready.json" && -s "$result/report.md" ]]
  [[ ! -e "$state/active/$platform" ]]
  case "$profile" in
    linux-x64)
      jq -e '.linux_x64 and .architecture == "aarch64" and .artifact_architecture == "amd64"
        and .x64_emulated_smoke and .artifact_transferred_sha256' "$(state_path "$id")" >/dev/null ;;
    windows-x64)
      jq -e '.architecture == "arm64" and .artifact_architecture == "x64" and .x64_emulated_smoke' \
        "$(state_path "$id")" >/dev/null ;;
  esac
  printf '%s\ttotal\t%.1f\t%d\t%d\n' "$profile" "$total" "$total_ssh" "$total_scp"
  # Finish includes a report. Measure an independent rerender outside total.
  measure report report --run-id "$id" --status PASS --summary Done
done
