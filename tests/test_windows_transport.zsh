#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-windows-transport.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows"

new_run_for windows windows-transport >/dev/null
exuvia up --run-id windows-transport >/dev/null
state_file=$(state_path windows-transport)
tmp_state="$state_file.tmp.test"
/usr/bin/jq '
  .secret_bearing = true
  | .secret_uses = [{alias:"fixture.password",used_at:.started_at}]
  | .secret_pending_fields = ["a" * 64]
  | .guest_version = "Windows 11 Pro"
  | .guest_build = "26100.1742"
  | .architecture = "arm64"
  | .guest_tools_version = "13.0"
  | .ui_driver_version = "0.5.0"
' "$state_file" > "$tmp_state"
/bin/mv "$tmp_state" "$state_file"

# The packed arguments must preserve empty values, metacharacters, Unicode
# and embedded line breaks without exposing them as shell or PowerShell code.
sentinel='semi;$(touch NEVER)-雪-"quotes"-$env:USERPROFILE'
words=('C:\Program Files\Maclab\fixture.exe' '' '' "$sentinel" 'plain value' $'two\nlines\n' '')
: > "$mock_root/windows-argv-lines"
exuvia exec --run-id windows-transport -- "${words[@]}" >/dev/null
printf '%s\n' "${words[@]}" '--' > "$temp/expected-argv"
cmp "$temp/expected-argv" "$mock_root/windows-argv-lines"
if /usr/bin/grep -Fq -- "$sentinel" "$mock_root/ssh-windows-commands" "$mock_root/powershell-decoded"; then
  print -u2 -r -- 'Raw arguments appeared in a transport command'
  exit 1
fi
assert_file_contains "$mock_root/powershell-decoded" '[Convert]::FromBase64String'
assert_file_contains "$mock_root/powershell-decoded" '[ScriptBlock]::Create($source)'
assert_file_contains "$mock_root/powershell-decoded" '.Split([char]0)'
assert_file_contains "$mock_root/powershell-decoded" 'if ($null -eq $rest) { $rest = @() }'
assert_file_contains "$mock_root/powershell-decoded" 'if ($null -eq $scriptArgs) { $scriptArgs = @() }'
assert_file_contains "$mock_root/ssh-windows-commands" 'powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand'

# Every call resolves a fresh, complete connection record before using
# either transport. An unsafe user, shell or field separator blocks both.
cp "$state_file" "$temp/valid-state.json"
: > "$mock_root/ssh-windows-commands"
: > "$mock_root/scp-commands"
for invalid in '.ssh_user = "-invalid"' '.remote_shell = "unknown"' '.ip = "192.0.2.20\u0000more"'; do
  jq "$invalid" "$temp/valid-state.json" > "$state_file"
  expect_exit 2 exuvia exec --run-id windows-transport -- hostname
  expect_exit 2 exuvia push --run-id windows-transport "$repo/README.md" 'C:\Windows\Temp\sample.txt'
done
[[ ! -s "$mock_root/ssh-windows-commands" && ! -s "$mock_root/scp-commands" ]]
mv "$temp/valid-state.json" "$state_file"

# A PE magic number alone is not a program. This was previously accepted as
# a complete portable application despite missing all section bytes.
first="$temp/first.exe"
second="$temp/second.exe"
mock_pe "$first" arm64
mock_pe "$second" x64
head -c 90 "$first" > "$temp/truncated.exe"
install_args=(install --run-id windows-transport --app-name MaclabFixture --artifact)
expect_exit 2 exuvia "$install_args[@]" "$temp/truncated.exe"
[[ ! -s "$mock_root/ssh-windows-commands" && ! -s "$mock_root/scp-commands" ]]

# A later failure before or after transfer must not pair the previous path
# with a new checksum, installation time or architecture in the report.
for bad in 'C:\ProgramData\maclab\runs\template\apps\MaclabFixture.exe' \
           'C:\ProgramData\maclab\runs\windows-transport\apps\Other.exe'; do
  MOCK_PORTABLE_PATH="$bad" expect_exit 2 exuvia "$install_args[@]" "$first"
  jq -e '.installed_app == null' "$state_file" >/dev/null
done
exuvia install --run-id windows-transport --artifact "$first" --app-name MaclabFixture.EXE >/dev/null
exuvia "$install_args[@]" "$first" >/dev/null
first_hash=$(shasum -a 256 "$first" | awk '{print $1}')
second_hash=$(shasum -a 256 "$second" | awk '{print $1}')
checksum="$(result_for windows-transport)/install/artifact.sha256"
jq -e --arg path "${first:A}" --arg hash "$first_hash" '
  .artifact == $path and .artifact_sha256 == $hash and .artifact_architecture == "arm64"
  and .artifact_transferred_sha256 == $hash and .installed_at and .install_start_at
' "$state_file" >/dev/null
jq -e --arg hash "$first_hash" '
  .verified == "guest-sha256-readback" and .sha256 == $hash
  and (.guest_path | startswith("C:\\ProgramData\\maclab\\runs\\windows-transport\\staging\\"))
' "$(result_for windows-transport)/install/transfer-proof.json" >/dev/null
cp "$state_file" "$temp/installed.json"
MOCK_WINDOWS_FAIL_STAGING=1 expect_exit 2 exuvia "$install_args[@]" "$second"
cmp "$state_file" "$temp/installed.json"
[[ $(<"$checksum") == "$first_hash  ${first:A}" ]]
# The mock guest reports ARM64 for an x64 file after the transfer.
expect_exit 2 exuvia "$install_args[@]" "$second"
jq -e --slurpfile previous "$temp/installed.json" \
  '.install_pending and (del(.install_pending) == $previous[0])' "$state_file" >/dev/null
[[ $(<"$checksum") == "$first_hash  ${first:A}" ]]
MOCK_WINDOWS_CORRUPT_ARTIFACT=1 expect_exit 2 exuvia "$install_args[@]" "$first"
# A missing, conflicting or duplicated guest hash cannot publish a receipt.
for mode in wrong missing duplicate; do
  MOCK_WINDOWS_ARTIFACT_RECEIPT="$mode" expect_exit 2 exuvia "$install_args[@]" "$first"
  jq -e --arg hash "$first_hash" '.install_pending.installer_exited and .artifact_transferred_sha256 == $hash' \
    "$state_file" >/dev/null
done
# A new verified installation is required before this run can pass.
exuvia "$install_args[@]" "$first" >/dev/null
jq -e 'has("install_pending") | not' "$state_file" >/dev/null
: > "$mock_root/ssh-windows-commands"
: > "$mock_root/scp-commands"

# Stale IPs survive in reports. They must not be used for a later connection.
exuvia down --run-id windows-transport >/dev/null
expect_exit 2 exuvia exec --run-id windows-transport -- hostname
expect_exit 2 exuvia push --run-id windows-transport "$repo/README.md" 'C:\Windows\Temp\sample.txt'
expect_exit 2 exuvia pull --run-id windows-transport 'C:\Windows\Temp\sample.txt' evidence/sample.txt
expect_exit 2 exuvia collect --run-id windows-transport
[[ ! -s "$mock_root/ssh-windows-commands" && ! -s "$mock_root/scp-commands" ]]

# No VMware credentials may appear in any lifecycle invocation.
if /usr/bin/grep -Eq -- '(^| )-(vp|gu|gp)( |$)' "$mock_root"/{vmrun,vmcli}-commands 2>/dev/null ||
   /usr/bin/grep -Fq -- 'available-secret' "$mock_root/vmcli-commands" 2>/dev/null; then
  print -u2 -r -- 'Unexpected Fusion credential argument'
  exit 1
fi

# Windows report fidelity is explicit and secret-bearing omission language is
# platform-correct rather than inherited from macOS.
report=$(exuvia report --run-id windows-transport --status PASS --summary 'Windows mock smoke gate completed.')
assert_file_contains "$report" "${first:A}"
assert_file_contains "$report" "$first_hash"
expect_exit 1 /usr/bin/grep -Fq -- "$second_hash" "$report"
assert_file_contains "$report" 'Platform: `windows`'
assert_file_contains "$report" 'Hypervisor: `fusion`'
assert_file_contains "$report" 'Remote shell: `powershell.exe`'
assert_file_contains "$report" 'UI driver: `winapp`'
assert_file_contains "$report" 'UI driver version: `0.5.0`'
assert_file_contains "$report" 'Fidelity: Windows 11 ARM smoke gate only'
assert_file_contains "$report" 'native x64 drivers, shell extensions, native libraries, GPU behavior, or performance'
assert_file_contains "$report" 'Windows Event Logs, Windows Error Reporting (WER), PowerShell logs, and application logs omitted'
if /usr/bin/grep -Fq 'application unified logs and diagnostic-report archives omitted' "$report"; then exit 1; fi

# Fusion requires a matching guest proof to publish a passing report.
cp "$state_file" "$temp/verified.json"
jq 'del(.artifact_transferred_sha256)' "$state_file" > "$tmp_state"
mv "$tmp_state" "$state_file"
expect_exit 2 exuvia report --run-id windows-transport --status PASS --summary Unverified
assert_file_contains "$report" 'The installed artifact checksum could not be verified.'
mv "$temp/verified.json" "$state_file"

# Preserve false flags and the inclusive timing boundary even across midnight.
for duration in 720 721; do
  jq --argjson seconds "$duration" '
    .started_at = "2026-01-31T23:59:59Z"
    | .finished_at = ((.started_at | fromdateiso8601) + $seconds | todateiso8601)
    | .x64_emulated_smoke = false
  ' "$state_file" > "$tmp_state"
  mv "$tmp_state" "$state_file"
  exuvia report --run-id windows-transport --status PASS --summary 'Smoke test ✓' >/dev/null
  assert_file_contains "$report" 'Smoke test ✓'
  assert_file_contains "$report" 'x64-emulated smoke: `false`'
  assert_file_contains "$report" "(${duration}s total)"
  if (( duration == 720 )); then
    assert_file_contains "$report" 'within 12-minute functional baseline'
  else
    assert_file_contains "$report" 'exceeded the 12-minute functional baseline'
  fi
done

# Failed rendering must leave the preceding complete report intact.
cp "$report" "$temp/preceding.md"
jq '.platform = "unknown"' "$state_file" > "$tmp_state"
mv "$tmp_state" "$state_file"
expect_exit 1 exuvia report --run-id windows-transport --status FAIL --summary Invalid
cmp "$report" "$temp/preceding.md"

print -r -- 'PASS: Windows PowerShell argv encoding and report fidelity'
