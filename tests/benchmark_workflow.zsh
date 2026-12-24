#!/bin/zsh
# One VM-free sample. A trusted source tree argument lets the same driver
# measure an earlier revision with that revision's own matching mocks.
set -euo pipefail
zmodload zsh/datetime

count_jq=false
profiles=(macos linux windows)
handoff_after=""
zparseopts -D -E -count-jq=count_options -include-x64=x64_options -handoff-after:=handoff
(( ! $#count_options )) || count_jq=true
if (( $#handoff )); then
  (( $# == 2 && $#handoff == 2 && ! $#count_options )) && [[ $handoff[2] == (create|start|timeline) ]] || {
    print -u2 'usage: benchmark_workflow.zsh [--include-x64] --handoff-after create|start|timeline first-tree second-tree'
    exit 64
  }
  handoff_after=$handoff[2]
  destination=${2:A}
elif (( $# > 1 )); then
  print -u2 'usage: benchmark_workflow.zsh [--count-jq] [--include-x64] [source-tree]'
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
  : > "$mock_root/jq-count"
  : > "$mock_root/ssh-commands"
  : > "$mock_root/ssh-windows-commands"
  : > "$mock_root/scp-commands"
  start=$EPOCHREALTIME
  if [[ -n "$continuation" ]]; then
    env MACLAB_HOME="$continuation" "$continuation/bin/exuvia" "$@" >/dev/null
  else
    exuvia "$@" >/dev/null
  fi
  value=$(( (EPOCHREALTIME - start) * 1000 ))
  [[ "$stage" != "$handoff_after" ]] || continuation=$destination
  if [[ "$count_jq" == true ]]; then value=$(wc -l < "$mock_root/jq-count"); fi
  ssh=$(cat "$mock_root/ssh-commands" "$mock_root/ssh-windows-commands" | wc -l)
  scp=$(wc -l < "$mock_root/scp-commands")
  printf '%s\t%s\t%.1f\t%d\t%d\n' "$profile" "$stage" "$value" "$ssh" "$scp"
  total=$((total + value))
  total_ssh=$((total_ssh + ssh))
  total_scp=$((total_scp + scp))
}

printf 'platform\tstage\t%s\tssh\tscp\n' "$metric"
for profile in "${profiles[@]}"; do
  continuation=""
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
  measure create new-run --platform "$platform" "${flags[@]}" --repo "$repo" --run-id "$id"
  measure start start --run-id "$id" --artifact "$temp/fixture.$extension"
  measure observe observe --run-id "$id" --name ready --window-title 'Maclab Fixture'
  measure timeline timeline add --run-id "$id" --name ready --status PASS --title Ready --description 'Inspected fixture'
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
