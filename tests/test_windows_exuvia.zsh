#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-windows-unit.XXXXXX)
if [[ ${MACLAB_TEST_KEEP_TEMP:-0} == 1 ]]; then
  print -u2 -r -- "MACLAB_TEST_TEMP=$temp"
else
  trap '/bin/rm -rf "$temp"' EXIT INT TERM
fi
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-windows"
windows_manifest="$state/template-manifest-windows.json"
/usr/bin/jq '.guest.uiProof.markerObserved = true' "$windows_manifest" > "$windows_manifest.tmp"
/bin/mv "$windows_manifest.tmp" "$windows_manifest"

update_state() {
  local id=$1 filter=$2 file tmp
  file=$(state_path "$id")
  tmp="$file.tmp.test"
  /usr/bin/jq "$filter" "$file" > "$tmp"
  /bin/mv "$tmp" "$file"
}

prepare_mock_windows_vm() {
  local id=$1 file vmx
  file=$(state_path "$id")
  vmx=$(/usr/bin/jq -r .vmx_path "$file")
  mkdir -p "${vmx:h}" "$state/active/windows"
  : > "$vmx"
  print -r -- "$vmx" >> "$mock_root/vmcli-powered"
  print -r -- "run:$id" > "$state/active/windows/owner"
}

# Doctor consumes the verified golden-template manifest and resolves the exact
# snapshot UID through vmcli. Encrypted VM operations receive the repository-
# scoped Fusion password only on stdin; clone creation is fixed to full.
doctor_id=windows-doctor
new_run_for windows "$doctor_id" >/dev/null
# With no configured vmcli and no discoverable Fusion installation, Windows
# doctor fails closed instead of silently selecting another hypervisor.
if [[ ! -x '/Applications/VMware Fusion.app/Contents/Library/vmcli' ]] \
  && ! command -v vmcli >/dev/null 2>&1; then
  expect_exit 2 env -u MACLAB_VMCLI_BIN "$MACLAB_HOME/bin/exuvia" doctor --run-id "$doctor_id" --host-only
fi
doctor=$(exuvia doctor --run-id "$doctor_id")
[[ "$doctor" == *'HYPERVISOR=VMware Fusion'* ]]
[[ "$doctor" == *'WINAPP_VERSION=0.5.0'* ]]
assert_file_contains "$mock_root/vmcli-commands" \
  "$MACLAB_WINDOWS_TEMPLATE_VMX Snapshot query --format json"

bad_manifest="$state/template-manifest-windows.json.bad"
/bin/cp "$state/template-manifest-windows.json" "$bad_manifest"
/usr/bin/jq '.vmx_configuration_sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' \
  "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.clone_strategy = "linked"' "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
# Fusion provenance must be recorded. It is deliberately not compared against
# the installed build — that comparison is what made a Fusion auto-update
# invalidate an unchanged template — but a manifest that records nothing at all
# cannot support a report.
/usr/bin/jq '.fusion_bundle_version = ""' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq 'del(.fusion_build)' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.vmcli_full_clone_probe = "failed"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.snapshot_uid = "999"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.guest.uiProof.markerObserved = false' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
# The substrate gate stays closed: a payload the image did not bake, and the
# superseded schema-1 payload definition, are both stale manifests.
/usr/bin/jq '.provision.sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  "$bad_manifest" > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/usr/bin/jq '.provision.schema = "1"' "$bad_manifest" \
  > "$state/template-manifest-windows.json"
expect_exit 2 exuvia doctor --run-id "$doctor_id"
/bin/mv "$bad_manifest" "$state/template-manifest-windows.json"
# An unavailable Keychain no longer blocks Windows. It used to, because every
# vmcli call streamed the Fusion encryption password; the golden VM is now
# unencrypted and doctor reads no Keychain item at all. Application-login
# aliases are unaffected and still checked by `exuvia secret`.
env MOCK_SECURITY_FAIL=1 "$MACLAB_HOME/bin/exuvia" doctor --run-id "$doctor_id" >/dev/null

# Failed starts must remove their partial run-owned clone, mark the run
# deleted, and release only the Windows platform lock.
typeset -A faults
faults=(
  MOCK_VMCLI_FAIL_CLONE clone
  MOCK_VMCLI_FAIL_START start
  MOCK_WINDOWS_FAIL_IP IP
  MOCK_WINDOWS_AMBIGUOUS_IP IP
  MOCK_WINDOWS_INACTIVE_LEASE IP
  MOCK_WINDOWS_TEMPLATE_IDENTITY_REUSED IP
  MOCK_WINDOWS_SSH_FAIL OpenSSH
  MOCK_WINDOWS_FAIL_BRIDGE InteractiveToken
  MOCK_WINDOWS_FAIL_SESSION InteractiveToken
  MOCK_WINDOWS_HELPER_UPLOAD_FAIL helpers
  MOCK_WINDOWS_HELPER_WRONG_PATH helpers
  MOCK_WINDOWS_FAIL_SYSTEM readiness
  MOCK_WINDOWS_UNSUPPORTED_GUEST_ARCH ARM64
  MOCK_WINDOWS_DROP_TYPED_TEXT per-clone
  MOCK_READINESS_BAD_PID per-clone
  MOCK_READINESS_BAD_VALUE per-clone
  MOCK_READINESS_LAUNCH_FAIL per-clone
  MOCK_READINESS_LAUNCH_PID per-clone
  MOCK_READINESS_WRONG_SESSION per-clone
  MOCK_WINDOWS_AMBIGUOUS per-clone
)
for fault expected in ${(kv)faults}; do
  id="windows-fault-${fault:l}"
  new_run_for windows "$id" >/dev/null
  : > "$mock_root/windows-bridge-requests"
  expect_exit 2 env MACLAB_SESSION_TIMEOUT_SECONDS=1 "$fault=1" "$MACLAB_HOME/bin/exuvia" up --run-id "$id"
  file=$(state_path "$id")
  [[ $(/usr/bin/jq -r .status "$file") == deleted ]]
  [[ $(/usr/bin/jq -r .blocked_reason "$file") == *"$expected"* ]]
  if [[ "$expected" == helpers ]]; then
    [[ ! -s "$mock_root/windows-bridge-requests" && ! -e "$(result_for "$id")/windows-helpers-ready.json" ]]
    /usr/bin/jq -e '.windows_runtime_helpers == null' "$file" >/dev/null
  elif [[ "$fault" == MOCK_WINDOWS_FAIL_BRIDGE ]]; then
    blocked=$(result_for "$id")
    assert_file_contains "$blocked/windows-bridge.log" 'InteractiveToken health exit 1'
    assert_file_contains "$blocked/windows-console.json" '"taskState":"Ready"'
    [[ -s "$blocked/evidence/windows-console.png" ]]
  elif [[ "$fault" == MOCK_READINESS_LAUNCH_FAIL ]]; then
    assert_file_contains "$(result_for "$id")/windows-ui-readiness.log" 'FAILED_STEP=launch-fixture'
  fi
  clone_dir=$(/usr/bin/jq -r .vm_dir "$file")
  [[ ! -e "$clone_dir" ]]
  [[ ! -e "$state/active/windows" ]]
done

# A helper that lands with contents other than the working-tree source is a run
# that would silently test stale code, so it is BLOCKED rather than warned about.
stale_id=windows-helper-stale
new_run_for windows "$stale_id" >/dev/null
expect_exit 2 env MOCK_WINDOWS_HELPER_STALE=bridge-client.ps1 \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$stale_id"
[[ $(/usr/bin/jq -r .blocked_reason "$(state_path "$stale_id")") == *helpers* ]]
[[ ! -e "$(/usr/bin/jq -r .vm_dir "$(state_path "$stale_id")")" ]]

# The runner is the one helper whose guest path is baked into the scheduled
# task. When the image's copy already matches the working tree there is nothing
# to replace, so a read-only guest path is irrelevant and the run proceeds.
readonly_ok_id=windows-runner-readonly-current
new_run_for windows "$readonly_ok_id" >/dev/null
: > "$mock_root/guest-helper-checks"
: > "$mock_root/guest-readonly-cleared"
: > "$mock_root/scp-commands"
env MOCK_WINDOWS_RUNNER_READONLY=1 "$MACLAB_HOME/bin/exuvia" up --run-id "$readonly_ok_id" >/dev/null
[[ $(<"$mock_root/guest-helper-checks") == $'prepare\nverify' ]]
[[ ! -s "$mock_root/guest-readonly-cleared" && $(<"$mock_root/scp-commands") != *'interactive-runner.ps1'* ]]
/usr/bin/jq -e '
  [.helpers[] | select(.source == "interactive-runner.ps1")]
  | length == 1 and .[0].placement == "fixed"
' "$(result_for "$readonly_ok_id")/windows-helpers-ready.json" >/dev/null
exuvia down --run-id "$readonly_ok_id" >/dev/null

# When it differs, it is replaced in place. The image's copy came off the tools
# ISO carrying the read-only attribute, which blocks the write until cleared —
# so clearing it is what makes an edit to the runner reach a run at all.
: > "$mock_root/guest-readonly-cleared"
: > "$mock_root/guest-helper-checks"
replace_id=windows-runner-replaced
new_run_for windows "$replace_id" >/dev/null
env MOCK_WINDOWS_RUNNER_STALE=1 MOCK_WINDOWS_RUNNER_READONLY=1 \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$replace_id" >/dev/null
[[ $(<"$mock_root/guest-helper-checks") == $'prepare\nverify' ]]
assert_file_contains "$mock_root/guest-readonly-cleared" 'interactive-runner.ps1'
assert_file_contains "$mock_root/scp-commands" \
  "$MACLAB_HOME/libexec/guest/windows/interactive-runner.ps1"
/usr/bin/jq -e '
  [.helpers[] | select(.source == "interactive-runner.ps1")] | length == 1
' "$(result_for "$replace_id")/windows-helpers-ready.json" >/dev/null
exuvia down --run-id "$replace_id" >/dev/null

ready_id=windows-ready
new_run_for windows "$ready_id" >/dev/null
: > "$mock_root/scp-commands"
: > "$mock_root/windows-bridge-requests"
: > "$mock_root/windows-argv-lines"
: > "$mock_root/ssh-windows-commands"
exuvia up --run-id "$ready_id" >/dev/null
assert_file_contains "$mock_root/ssh-windows-commands" 'cmd.exe /d /c exit 0'

# Every run-time helper is proven by guest hash readback before the bridge —
# which executes one of them — is first called. The two the host addresses
# itself live in a directory the session creates and therefore owns; the runner
# stays at the path the scheduled task names.
/usr/bin/jq -e '
  .schema == 2 and .verified == "guest-sha256-readback"
  and (.helpers | length == 3)
  and ([.helpers[].source] | sort == ["bridge-client.ps1","install-artifact.ps1","interactive-runner.ps1"])
  and (.helpers | all(.sha256 | test("^[0-9a-f]{64}$")))
  and ([.helpers[] | select(.placement == "run-owned") | .guest_path]
       | all(startswith("C:\\ProgramData\\maclab\\runs\\")))
  and ([.helpers[] | select(.source == "interactive-runner.ps1") | .guest_path]
       == ["C:\\ProgramData\\maclab\\interactive-runner.ps1"])
' "$(result_for "$ready_id")/windows-helpers-ready.json" >/dev/null
/usr/bin/jq -e '.windows_runtime_helpers | length == 3' "$(state_path "$ready_id")" >/dev/null
for helper in bridge-client.ps1 install-artifact.ps1; do
  assert_file_contains "$mock_root/scp-commands" \
    "$MACLAB_HOME/libexec/guest/windows/$helper"
  [[ $(/usr/bin/jq -r --arg helper "$helper" \
    '.helpers[] | select(.source == $helper) | .sha256' \
    "$(result_for "$ready_id")/windows-helpers-ready.json") \
    == $(/usr/bin/shasum -a 256 -- "$MACLAB_HOME/libexec/guest/windows/$helper" | /usr/bin/awk '{print $1}') ]]
done
# Nothing is written to the top of C:\ProgramData\maclab, which an unelevated
# session cannot write. The runner matched, so it was never re-uploaded.
expect_exit 1 /usr/bin/grep -Eq 'C:/ProgramData/maclab/[A-Za-z-]+\.ps1' "$mock_root/scp-commands"
ready_file=$(state_path "$ready_id")
ready_result=$(result_for "$ready_id")
/usr/bin/jq -e '
  .status == "running" and .clone_type == "full" and .architecture == "arm64"
  and .guest_session == "interactive-console" and .ui_driver_version == "0.5.0"
  and .guest_tools_version == "13.0.0"
  and .windows_hwnd == null and .windows_window_title == null and .windows_app == null
' "$ready_file" >/dev/null
/usr/bin/jq -e '
  .success == true and .session.sessionId == .session.activeConsoleSessionId
  and .output.pipeFirstInstance == true and .output.pipeRejectRemoteClients == true
  and .output.pipeInstances == 1 and (.output.pipeAclSids | length == 2)
' "$ready_result/windows-bridge-ready.json" >/dev/null
/usr/bin/jq -e '.architecture == "arm64" and .toolsStatus == "Running"' \
  "$ready_result/windows-system-ready.json" >/dev/null
/usr/bin/jq -e '
  .success == true and .command == "readiness"
  and .data.launch.filePath == "C:\\ProgramData\\maclab\\runs\\template\\apps\\notepad.exe"
  and .data.launch.processId == 5150 and .data.screenshot.processId == .data.launch.processId
  and .data.input_proof.click == true and .data.input_proof.send_input == true
  and .data.input_proof.unlocked_console == true
  and .data.input_proof.marker_observed == true
  and .data.input_proof.nonblank == true
  and .data.input_proof.pixel_variance == true
  and .data.screenshot.width == 1426 and .data.screenshot.height == 893
  and (.data.ui_elements | length > 0)
' "$ready_result/windows-ui-ready.json" >/dev/null
/usr/bin/jq -e '
  .nonblank == true and .sampledColors > 1 and .width == 1426 and .height == 893
' "$ready_result/windows-capture-ready.json" >/dev/null
[[ $(/usr/bin/stat -f %z "$ready_result/evidence/windows-readiness.png") -ge 1024 ]]
jq -se --arg run "$ready_id" 'map(.action) == ["health", "readiness"] and .[1].arguments == [$run]' \
  "$mock_root/windows-bridge-requests" >/dev/null
[[ $(<"$mock_root/windows-argv-lines") != *'Stop-Process'* ]]
assert_file_contains "$mock_root/winapp-commands" \
  "send-keys maclab windows per-run proof $ready_id --verbatim --via send-input -w 0x00123456 --json"
assert_file_contains "$mock_root/winapp-commands" \
  "wait-for Text editor -w 0x00123456 --value maclab windows per-run proof $ready_id --timeout 5000 --json"
assert_file_contains "$mock_root/winapp-commands" \
  'get-value Text editor -w 0x00123456 --json'
ready_vmx=$(/usr/bin/jq -r .vmx_path "$ready_file")
ready_vm=$(/usr/bin/jq -r .vm_name "$ready_file")
assert_file_contains "$mock_root/vmrun-commands" \
  '-T fusion list'
assert_file_contains "$mock_root/vmcli-commands" \
  "$MACLAB_WINDOWS_TEMPLATE_VMX Snapshot Clone 42 $ready_vmx $ready_vm"
expect_exit 1 /usr/bin/grep -Eq -- '(^| )(-l|--linked)( |$)' "$mock_root/vmcli-commands"
expect_exit 1 /usr/bin/grep -Fq -- 'available-secret' "$mock_root/vmcli-commands"
expect_exit 1 /usr/bin/grep -Eqv -- '^-T fusion list$' "$mock_root/vmrun-commands"
[[ $(<"$state/active/windows/owner") == "run:$ready_id" ]]
exuvia down --run-id "$ready_id" >/dev/null
[[ $(/usr/bin/jq -r .status "$ready_file") == deleted ]]
[[ ! -e "${ready_vmx:h}" && ! -e "$state/active/windows" ]]
assert_file_contains "$mock_root/vmcli-commands" \
  "$ready_vmx Power Stop --opType requireSoft"
assert_file_contains "$mock_root/vmcli-commands" "$ready_vmx Power query"
expect_exit 1 /usr/bin/grep -Fxq "$ready_vmx" "$mock_root/vmrun-running"
expect_exit 1 /usr/bin/grep -Fxq "$ready_vmx" "$mock_root/vmcli-powered"

# Installer dispatch is deterministic: MSI and portable EXE only, safe app
# token, and PE arm64/x64 metadata with x64 explicitly marked as emulation.
exe="$temp/Fixture.exe"
msi="$temp/fixture.msi"
msix="$temp/fixture.msix"
appx="$temp/fixture.appx"
zip="$temp/fixture.zip"
unknown="$temp/fixture.bin"
for artifact in "$exe" "$msi" "$msix" "$appx" "$zip" "$unknown"; do
  print -r -- fixture > "$artifact"
done

install_id=windows-install
new_run_for windows "$install_id" >/dev/null
update_state "$install_id" '.ip = "192.0.2.20" | .status = "running"'
: > "$mock_root/scp-commands"
MOCK_WINDOWS_FAIL_STAGING=1 expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name MaclabFixture
[[ ! -s "$mock_root/scp-commands" ]]
: > "$mock_root/ssh-windows-commands"
exe_output=$(exuvia install --run-id "$install_id" --artifact "$exe" --app-name MaclabFixture)
(( $(wc -l < "$mock_root/ssh-windows-commands") == 2 )) # staging and install
[[ $(grep -c '^INSTALLED_APP=' <<< "$exe_output") == 1 && "$exe_output" != *$'\r'* ]]
[[ "$exe_output" == *'INSTALLED_APP=C:\ProgramData\maclab\apps\MaclabFixture.exe'* ]]
/usr/bin/jq -e '.artifact_type == "portable-exe" and .artifact_architecture == "arm64" and .x64_emulated_smoke == false' \
  "$(state_path "$install_id")" >/dev/null
# A portable EXE runs no Windows Installer transaction and therefore has no log.
[[ ! -e "$(result_for "$install_id")/install/msiexec.log" ]]
: > "$mock_root/windows-argv-lines"
: > "$mock_root/scp-commands"
msi_output=$(exuvia install --run-id "$install_id" --artifact "$msi")
[[ $(grep -c '^INSTALLED_APP=' <<< "$msi_output") == 1 && "$msi_output" != *$'\r'* ]]
[[ "$msi_output" == *'INSTALLED_APP=C:\Program Files\Maclab Fixture\MaclabFixture.exe'* ]]
expect_exit 1 /usr/bin/grep -Fxq -- '-AppName' "$mock_root/windows-argv-lines"
# An MSI install retains the verbose Windows Installer log beside install.txt.
# Status 0 alone cannot say whether a component was skipped, and the previous
# blocked run had no log to answer that with.
[[ -f "$(result_for "$install_id")/install/msiexec.log" ]]
assert_file_contains "$mock_root/scp-commands" \
  'C:/ProgramData/maclab/runs/windows-install/install/msiexec.log'
env MOCK_WINDOWS_PE_ARCH=x64 "$MACLAB_HOME/bin/exuvia" install --run-id "$install_id" \
  --artifact "$exe" --app-name MaclabFixture >/dev/null
/usr/bin/jq -e '.artifact_architecture == "x64" and .x64_emulated_smoke == true' \
  "$(state_path "$install_id")" >/dev/null
expect_exit 2 env MOCK_WINDOWS_PE_ARCH=x86_64 "$MACLAB_HOME/bin/exuvia" install \
  --run-id "$install_id" --artifact "$exe" --app-name MaclabFixture
for artifact in "$msix" "$appx" "$zip" "$unknown"; do
  : > "$mock_root/scp-commands"
  expect_exit 2 exuvia install --run-id "$install_id" --artifact "$artifact" --app-name MaclabFixture
  [[ ! -s "$mock_root/scp-commands" ]]
done
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe" --app-name '--quiet'
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$exe"

# Launch and identify the window in one console task. No-wait exec still
# works. A wrong process or ambiguity must never publish a window identity.
token='C:\ProgramData\maclab\runs\windows-install\apps\MaclabFixture.exe'
launch=(exuvia ui --run-id "$install_id" --timeout 60 -- app launch "$token" --json)
"${launch[@]}" | jq -e '.data.processId == 5150 and .data.hwnd == null' >/dev/null
for patch in '{"output":{"filePath":"wrong.exe"}}' '{"output":{"filePath":null}}' \
  '{"output":{"processId":1.5}}' '{"session":null}' '{"session":{"activeConsoleSessionId":2}}'; do
  MOCK_LAUNCH_PATCH="$patch" expect_exit 2 "${launch[@]}"
done
MOCK_LAUNCH_WINDOW_PID=987 expect_exit 2 "${launch[@]}" --wait-until-ready
MOCK_LAUNCH_WINDOW_COUNT=2 expect_exit 2 "${launch[@]}" --wait-until-ready
jq -e '.windows_hwnd == null' "$(state_path "$install_id")" >/dev/null
: > "$mock_root/windows-bridge-requests"
"${launch[@]}" --wait-until-ready | jq -e '.data.hwnd == "0x00123456" and .data.processId == 5150' >/dev/null
jq -se --arg token "$token" 'length == 1 and .[0].action == "launch" and .[0].arguments == [$token]' \
  "$mock_root/windows-bridge-requests" >/dev/null
jq -se 'length == 3 and .[1].window_count == 2 and all(.[][]; type == "number")' \
  "$(result_for "$install_id")/windows-launch-probes.jsonl" >/dev/null
: > "$mock_root/windows-bridge-requests"
exuvia ui --run-id "$install_id" --timeout 90 -- app launch "$token" --wait-until-ready --json \
  | jq -e '.data.hwnd == "0x00123456" and .data.processId == 5150' >/dev/null
jq -se 'map(.action) == ["exec", "winapp"] and .[1].arguments == ["list-windows","-a","5150","--json"]' \
  "$mock_root/windows-bridge-requests" >/dev/null

# Common `see` is one exact HWND across list, inspect, and screenshot. The
# normalized snapshot preserves WinApp v0.5 data and exposes exactly one
# actionable AutomationId-based password field.
before=$(wc -l < "$mock_root/ssh-windows-commands")
snapshot=$(exuvia ui --run-id "$install_id" -- see --app MaclabFixture \
  --window-title 'Maclab Fixture' --path 'C:\Temp\fixture.png' --json)
[[ $(( $(wc -l < "$mock_root/ssh-windows-commands") - before )) == 1 ]]
MOCK_SHOT_HWND=0x9 expect_exit 2 exuvia ui --run-id "$install_id" -- see --app MaclabFixture \
  --window-title 'Maclab Fixture' --path 'C:\Temp\other.png' --json
expect_exit 2 exuvia ui --run-id "$install_id" -- see --app MaclabFixture \
  --window-title 'Other' --path 'C:\Temp\other.png' --json
print -r -- "$snapshot" | /usr/bin/jq -e '
  .success == true and .command == "see"
  and .data.windows[0].hwnd == "0x00123456"
  and .data.screenshot.hwnd == "0x00123456"
  and .data.screenshot.filePath == "C:\\Temp\\fixture.png"
  and .data.screenshot.width == 1426 and .data.screenshot.height == 893
  and ([.data.ui_elements[] | select(
    .id == "PasswordInput" and .automation_id == "PasswordInput"
    and .role_description == "secure text field" and .is_actionable == true
  )] | length == 1)
' >/dev/null
[[ $(/usr/bin/jq -r .windows_hwnd "$(state_path "$install_id")") == 0x00123456 ]]
print -r -- "$snapshot" > "$(result_for "$install_id")/evidence/login-form.json"
listed=$(exuvia ui --run-id "$install_id" -- list-windows -a MaclabFixture --json)
print -r -- "$listed" | /usr/bin/jq -e '.data.windows | type == "array" and length == 1' >/dev/null
invoked=$(exuvia ui --run-id "$install_id" -- invoke SubmitButton --json)
print -r -- "$invoked" | /usr/bin/jq -e '.success == true and .data.action == "invoke"' >/dev/null

# Secrets enter only through stdin and the interactive UIA ValuePattern pipe.
# Secret-bearing runs purge/omit Windows event, WER, crash, app, command-line,
# and verbose Windows Installer evidence.
secret_result=$(result_for "$install_id")
mkdir -p "$secret_result/crashes"
for relative in logs/windows-application-events.json logs/windows-error-reporting.json \
  logs/windows-application-events.stderr.log logs/windows-error-reporting.stderr.log \
  logs/app-events.json logs/process-command-lines.json crashes/fixture.dmp \
  install/msiexec.log; do
  print -r -- sensitive-placeholder > "$secret_result/$relative"
done
sentinel='windows secret snow-雪 $dollars "quotes"'
secret_output=$(env MOCK_MACLAB_VALUE="$sentinel" "$MACLAB_HOME/bin/exuvia" secret type \
  --run-id "$install_id" --name fixture.password --app MaclabFixture \
  --snapshot evidence/login-form.json --element-id PasswordInput)
[[ "$secret_output" == PASS ]]
print -r -- "$sentinel" | /usr/bin/shasum -a 256 | /usr/bin/cmp -s - "$mock_root/windows-secret-stdin.sha256"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/windows-secret-argv"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/windows-bridge-requests"
[[ $(/usr/bin/jq -r .secret_bearing "$(state_path "$install_id")") == true ]]
for relative in logs/windows-application-events.json logs/windows-error-reporting.json \
  logs/windows-application-events.stderr.log logs/windows-error-reporting.stderr.log \
  logs/app-events.json logs/process-command-lines.json crashes install/msiexec.log; do
  [[ ! -e "$secret_result/$relative" ]]
done
exuvia secret clear --run-id "$install_id" --app MaclabFixture \
  --snapshot evidence/login-form.json --element-id PasswordInput >/dev/null
[[ $(/usr/bin/jq -r .secret_cleanup "$(state_path "$install_id")") == safe ]]

: > "$mock_root/ssh-windows-commands"
exuvia collect --run-id "$install_id" --app MaclabFixture >/dev/null
[[ -f "$secret_result/logs/sensitive-evidence-skipped.txt" ]]
expect_exit 1 /usr/bin/grep -Eq 'Get-WinEvent|Windows\\\\WER' "$mock_root/ssh-windows-commands"
[[ ! -e "$secret_result/logs/windows-application-events.json" ]]
[[ ! -e "$secret_result/logs/windows-error-reporting.json" ]]

# If both uncertain entry and secure clear fail, cleanup dispatches to Fusion
# and deletes the Windows clone before any further capture.
unsafe_id=windows-secret-unsafe
new_run_for windows "$unsafe_id" >/dev/null
update_state "$unsafe_id" '.ip = "192.0.2.20" | .status = "running" | .windows_hwnd = "0x00123456" | .windows_window_title = "Maclab Fixture"'
unsafe_result=$(result_for "$unsafe_id")
/bin/cp "$secret_result/evidence/login-form.json" "$unsafe_result/evidence/login-form.json"
prepare_mock_windows_vm "$unsafe_id"
expect_exit 2 env MOCK_WINDOWS_SECRET_TYPE_FAIL=1 MOCK_WINDOWS_SECRET_CLEAR_FAIL=1 \
  "$MACLAB_HOME/bin/exuvia" secret type --run-id "$unsafe_id" --name fixture.password \
  --app MaclabFixture --snapshot evidence/login-form.json --element-id PasswordInput
[[ $(/usr/bin/jq -r .status "$(state_path "$unsafe_id")") == deleted ]]
[[ $(/usr/bin/jq -r .secret_cleanup "$(state_path "$unsafe_id")") == unsafe ]]
[[ ! -e "$(/usr/bin/jq -r .vm_dir "$(state_path "$unsafe_id")")" ]]

# Non-secret collection retains the expected baseline Windows diagnostic set.
diagnostic_id=windows-diagnostics
new_run_for windows "$diagnostic_id" >/dev/null
update_state "$diagnostic_id" '.ip = "192.0.2.20" | .status = "running"'
diagnostic_result=$(result_for "$diagnostic_id")
exuvia collect --run-id "$diagnostic_id" --app MaclabFixture >/dev/null
for relative in logs/windows-version.json logs/processes.json logs/listening-ports.txt \
  logs/interactive-bridge.json logs/windows-application-events.json logs/windows-error-reporting.json; do
  [[ -f "$diagnostic_result/$relative" ]]
done

exuvia cleanup --run-id "$install_id" >/dev/null
exuvia cleanup --run-id "$diagnostic_id" >/dev/null
report=$(exuvia report --run-id "$install_id" --status PASS --summary 'Mock Windows gate completed.')
assert_file_contains "$report" 'Windows 11 ARM smoke gate only'
assert_file_contains "$report" 'native x64 drivers, shell extensions, native libraries, GPU behavior, or performance'
assert_file_contains "$report" 'Windows Event Logs, Windows Error Reporting (WER), PowerShell logs, and application logs omitted'
# The build is unattended: no GUI checklist, the answer file rides the tools
# ISO, and the media is rebuilt around the no-prompt EFI boot image because
# nothing headless can answer "Press any key to boot from CD".
bootstrap="$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh"
assert_file_contains "$bootstrap" 'autounattend.xml'
assert_file_contains "$bootstrap" 'autounattend-provision.ps1'
assert_file_contains "$bootstrap" 'efisys_noprompt.bin'
expect_exit 1 /usr/bin/grep -Fq 'MANUAL_ACTION_REQUIRED' "$bootstrap"
# The VM it writes has neither a vTPM nor encryption. Fusion mandates
# encryption for a virtual TPM, and that requirement is the only reason a
# Keychain password was ever in the Windows path.
expect_exit 1 /usr/bin/grep -Eq '^vtpm\.present|^encryption\.(data|encryptedKey)' "$bootstrap"
answer="$MACLAB_HOME/libexec/template/windows/autounattend.xml"
assert_file_contains "$answer" 'BypassTPMCheck'
# Without this component OOBE still stops on the country/region page, which is
# where an otherwise clean unattended run stalls forever.
assert_file_contains "$answer" 'Microsoft-Windows-International-Core"'
/usr/bin/python3 -c "import sys,xml.dom.minidom;xml.dom.minidom.parse('$answer')"

# --refresh re-proves an existing verified image; it is not a second spelling of
# --replace, does not apply to prepare, and exists only where a manifest can go
# stale against an unchanged image.
expect_exit 64 exuvia template verify --platform windows --replace --refresh
expect_exit 64 exuvia template prepare --platform windows --refresh
expect_exit 64 exuvia template verify --platform linux --refresh
expect_exit 64 exuvia template verify --platform macos --refresh
refresh_manifest="$state/template-manifest-windows.json"
/bin/mv "$refresh_manifest" "$refresh_manifest.saved"
expect_exit 2 "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh" \
  verify --platform windows --refresh
/bin/mv "$refresh_manifest.saved" "$refresh_manifest"
[[ ! -e "$state/active/windows" ]]

# Replacement no longer keeps a state file to deadlock on. `prepare` builds a
# whole VM beside the live template and activates it with a rename, so there is
# no in-progress record, no full-clone backup, and nothing for a later --refresh
# to be blocked by. Prove that machinery is gone rather than merely unused.
bootstrap_source="$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh"
expect_exit 1 /usr/bin/grep -Fq 'replacement.json' "$bootstrap_source"
expect_exit 1 /usr/bin/grep -Fq 'create_replacement_backup' "$bootstrap_source"
expect_exit 1 /usr/bin/grep -Fq 'template-backups' "$bootstrap_source"
# Staging and activation are what replaced it.
assert_file_contains "$bootstrap_source" 'prepare_staging'
assert_file_contains "$bootstrap_source" 'activate_staging'
assert_file_contains "$bootstrap_source" 'template-retired'
/bin/rm -rf "$state/active/windows"

# No vmcli call streams a Keychain value any more: the golden VM is unencrypted,
# so there is no Fusion password to consume, and the mock workspace holds no
# persisted copy of one.
expect_exit 1 /usr/bin/grep -Fq 'keychain_secret_stream' "$MACLAB_HOME/libexec/windows-fusion.zsh"
expect_exit 1 /usr/bin/grep -Fq 'MACLAB_WINDOWS_FUSION_PASSWORD_ALIAS' "$MACLAB_HOME/config/pins.zsh"
expect_exit 1 /usr/bin/grep -R -Fq -- 'available-secret' "$temp"
expect_exit 1 /usr/bin/grep -R -Fq -- "$sentinel" "$temp"

# Fusion is gated on a floor plus a capability probe, never an exact build.
expect_exit 1 /usr/bin/grep -Fq 'MACLAB_FUSION_BUILD' "$MACLAB_HOME/bin/bootstrap-host"
expect_exit 1 /usr/bin/grep -Fq 'MACLAB_FUSION_BUILD' "$MACLAB_HOME/libexec/platform/windows.zsh"
assert_file_contains "$MACLAB_HOME/config/pins.zsh" 'MACLAB_FUSION_MIN_BUNDLE_VERSION'
assert_file_contains "$MACLAB_HOME/libexec/windows-fusion.zsh" 'windows_fusion_capabilities'

print -r -- 'PASS: Windows unencrypted-template lifecycle, readiness, full-clone rollback, artifact policy, exact-window UI, secrets, diagnostics, and reporting'
