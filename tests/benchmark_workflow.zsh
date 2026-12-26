#!/bin/zsh
# One VM-free sample. The paired driver stages this exact script and its
# fixtures in both checkouts. Never source helpers from a supplied path.
set -euo pipefail
zmodload zsh/datetime

profiles=(macos linux windows)
zparseopts -D -E -include-x64=x64_options -retry-ssh=retry_options
if (( $# )); then
  print -u2 'usage: benchmark_workflow.zsh [--include-x64] [--retry-ssh]'
  exit 64
fi
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-benchmark.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT
# A stale binary could ignore the mock settings. The launcher can answer
# state-dir itself, so check both before running any setup commands.
for program in bin/exuvia target/release/exuvia; do
  if ! root=$(EXUVIA_STATE_DIR="$temp/state" "$EXUVIA_HOME/$program" state-dir) || [[ $root != "$temp/state" ]]; then
    print -u2 "$program did not select the mock state directory. Rebuild the current checkout."
    exit 2
  fi
done
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export EXUVIA_TARGETS_FILE="$EXUVIA_HOME/config/targets.local.json" EXUVIA_RUNNER_SSH_BIN=/usr/bin/false
export EXUVIA_UI_TIMEOUT_SECONDS=5 EXUVIA_SSH_TIMEOUT_SECONDS=5 MOCK_CONSENT=none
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
  print -r -- "$EXUVIA_LINUX_X64_TEMPLATE_NAME" >> "$mock_root/vms"
  jq --arg template "$EXUVIA_LINUX_X64_TEMPLATE_NAME" \
    --arg hash "$(shasum -a 256 "$temp/fixture.amd64.deb" | cut -d' ' -f1)" \
    '. + {template:$template, translation:"rosetta", x64_proof:"passed", fixture_sha256:$hash}' \
    "$state/template-manifest-linux.json" > "$state/template-manifest-linux-x64.json"
fi

measure() {
  local stage=$1 start value ssh scp
  shift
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
  ssh=$(cat "$mock_root/ssh-commands" "$mock_root/ssh-windows-commands" | wc -l)
  scp=$(wc -l < "$mock_root/scp-commands")
  printf '%s\t%s\t%.1f\t%d\t%d\n' "$profile" "$stage" "$value" "$ssh" "$scp"
  total=$((total + value))
  total_ssh=$((total_ssh + ssh))
  total_scp=$((total_scp + scp))
}

printf 'platform\tstage\tms\tssh\tscp\n'
for profile in "${profiles[@]}"; do
  platform=${profile%-x64}
  flags=()
  case "$platform" in
    macos) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh"; extension=zip ;;
    linux) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-linux"; extension=deb ;;
    windows) export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-windows"; extension=msi ;;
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
  jq -e --arg platform "$platform" --arg vm "exuvia-run-$platform-$id" '
    .state_schema == 2 and .platform == $platform and .vm_name == $vm and .execution_host == "local"
    and .status == "created" and (has("session") | not) and .application == {status:"idle"}
  ' "$(state_path "$id")" >/dev/null || {
    print -u2 "$profile benchmark requires a current Exuvia release and a local mock target."
    exit 2
  }
  input=BENCH_FILE_${profile//-/_} expected=BENCH_SHA_${profile//-/_}
  app=()
  if [[ -n ${(P)input:-} && $platform == windows ]]; then app=(--app-name ExuviaFixture); fi
  measure start start --run-id "$id" --artifact "${(P)input:-$temp/fixture.$extension}" "${app[@]}"
  if [[ -n ${(P)input:-} ]]; then
    [[ $(jq -er .application.installation.sha256 "$(state_path "$id")") == "${(P)expected}" ]] || {
      print -u2 "$profile benchmark input did not match the recorded SHA-256"
      exit 1
    }
  fi
  measure observe observe --run-id "$id" --name ready --window-title 'Exuvia Fixture'
  measure timeline timeline add --run-id "$id" --name ready --status PASS --title Ready --description 'Inspected fixture'
  measure finish finish --run-id "$id" --status PASS --summary Done
  jq -e '.status == "deleted" and .outcome == "PASS" and .collected_at
    and .session.vm_start_at and .session.guest.ready_at and .session.finished_at
    and (.application | .status == "launched" and .setup.status == "confirmed" and .setup.completed_at
      and .installation.installed_at and .launch.launched_at and .launch.token == .installation.token)' \
    "$(state_path "$id")" >/dev/null
  result=$(result_for "$id")
  [[ -s "$result/evidence/ready.png" && -s "$result/evidence/ready.json" && -s "$result/report.md" ]]
  [[ ! -e "$state/active/$platform" ]]
  case "$profile" in
    linux-x64)
      jq -e '.linux_x64 and .session.guest.architecture == "aarch64" and
        (.application.installation | .architecture == "amd64" and .x64_emulated
          and .transferred_sha256 and .transferred_sha256 == .sha256)' "$(state_path "$id")" >/dev/null ;;
    windows-x64)
      jq -e '.session.guest.architecture == "arm64" and
        (.application.installation | .architecture == "x64" and .x64_emulated
          and .transferred_sha256 and .transferred_sha256 == .sha256)' \
        "$(state_path "$id")" >/dev/null ;;
  esac
  printf '%s\ttotal\t%.1f\t%d\t%d\n' "$profile" "$total" "$total_ssh" "$total_scp"
  # Finish includes a report. Measure an independent rerender outside total.
  measure report report --run-id "$id" --status PASS --summary Done
done
