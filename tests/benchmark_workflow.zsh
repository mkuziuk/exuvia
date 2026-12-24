#!/bin/zsh
# One VM-free sample. A trusted source tree argument lets the same driver
# measure an earlier revision with that revision's own matching mocks.
set -euo pipefail
zmodload zsh/datetime

count_jq=false
if [[ ${1:-} == --count-jq ]]; then count_jq=true; shift; fi
(( $# <= 1 )) || { print -u2 'usage: benchmark_workflow.zsh [--count-jq] [source-tree]'; exit 64; }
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
  : > "$mock_root/jq-count"
  : > "$mock_root/ssh-commands"
  : > "$mock_root/ssh-windows-commands"
  : > "$mock_root/scp-commands"
  start=$EPOCHREALTIME
  exuvia "$@" >/dev/null
  value=$(( (EPOCHREALTIME - start) * 1000 ))
  if [[ "$count_jq" == true ]]; then value=$(wc -l < "$mock_root/jq-count"); fi
  ssh=$(cat "$mock_root/ssh-commands" "$mock_root/ssh-windows-commands" | wc -l)
  scp=$(wc -l < "$mock_root/scp-commands")
  printf '%s\t%s\t%.1f\t%d\t%d\n' "$platform" "$stage" "$value" "$ssh" "$scp"
  total=$((total + value))
  total_ssh=$((total_ssh + ssh))
  total_scp=$((total_scp + scp))
}

printf 'platform\tstage\t%s\tssh\tscp\n' "$metric"
for platform in macos linux windows; do
  case "$platform" in
    macos) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh"; extension=zip ;;
    linux) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux"; extension=deb ;;
    windows) export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows"; extension=msi ;;
  esac
  id="bench-$platform"
  total=0
  total_ssh=0
  total_scp=0
  measure create new-run --platform "$platform" --repo "$repo" --run-id "$id"
  measure start start --run-id "$id" --artifact "$temp/fixture.$extension"
  measure observe observe --run-id "$id" --name ready --window-title 'Maclab Fixture'
  measure timeline timeline add --run-id "$id" --name ready --status PASS --title Ready --description 'Inspected fixture'
  measure finish finish --run-id "$id" --status PASS --summary Done
  jq -e '.ready_at and .installed_at and .app_launched and .collected_at and .status == "deleted" and .outcome == "PASS"' \
    "$(state_path "$id")" >/dev/null
  result=$(result_for "$id")
  [[ -s "$result/evidence/ready.png" && -s "$result/evidence/ready.json" && -s "$result/report.md" ]]
  printf '%s\ttotal\t%.1f\t%d\t%d\n' "$platform" "$total" "$total_ssh" "$total_scp"
  # Finish includes a report. Measure an independent rerender outside total.
  measure report report --run-id "$id" --status PASS --summary Done
done
