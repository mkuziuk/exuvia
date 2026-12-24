#!/bin/zsh

# Windows 11 ARM64 / VMware Fusion adapter. All desktop work is routed through
# the pre-provisioned InteractiveToken scheduled-task bridge. OpenSSH runs only
# the bridge client, installer, collection commands, and other non-UI work.
#
# The image bakes in the substrate the harness cannot replace over SSH: the
# autologon console, the registered bridge task, and WinApp. The helpers that
# task and those SSH calls execute are uploaded to their fixed guest paths on
# every `up`, so editing one reaches the next run without an image rebuild.

: ${MACLAB_WINDOWS_BRIDGE_TASK_PATH:='\Maclab\'}
: ${MACLAB_WINDOWS_BRIDGE_TASK_NAME:=Interactive}
: ${MACLAB_WINDOWS_BRIDGE_PIPE:=maclab-interactive-v1}
: ${MACLAB_WINDOWS_TEMPLATE_MANIFEST:=$MACLAB_STATE_DIR/template-manifest-windows.json}
typeset -g WINDOWS_CLONE_TYPE=full

source "$MACLAB_HOME/libexec/windows-provision.zsh"
source "$MACLAB_HOME/libexec/windows-fusion.zsh"

_windows_blocked() {
  print -u2 -r -- "BLOCKED: $1"
  return 2
}

_windows_vmrun_bin() {
  windows_fusion_vmrun_bin
}

_windows_template_vmx() {
  local configured=${MACLAB_WINDOWS_TEMPLATE_VMX:-} resolved state_root relative
  if [[ -z "$configured" ]]; then
    relative=${MACLAB_WINDOWS_TEMPLATE_RELATIVE_VMX:-}
    [[ -n "$relative" && "$relative" != /* && "$relative" != ../* \
      && "$relative" != *../* && "$relative" == *.vmx ]] || {
      _windows_blocked "the pinned Windows template VMX path is unsafe"
      return $?
    }
    state_root=$(_windows_state_root) || return $?
    configured="$state_root/$relative"
    _windows_require_state_path_without_symlinks "$configured" || return $?
  fi
  [[ -n "$configured" && "$configured" == /* && "$configured" == *.vmx ]] || {
    _windows_blocked "MACLAB_WINDOWS_TEMPLATE_VMX must name an absolute golden-template VMX"
    return $?
  }
  resolved=${configured:A}
  [[ -f "$resolved" && ! -L "$configured" ]] || {
    _windows_blocked "the configured Windows golden-template VMX is missing or unsafe"
    return $?
  }
  print -r -- "$resolved"
}

_windows_state_root() {
  local raw=${MACLAB_STATE_DIR%/}
  [[ -n "$raw" && "$raw" == /* && ! -L "$raw" ]] || {
    _windows_blocked "the Exuvia state root is missing, relative, or a symlink"
    return $?
  }
  print -r -- "${raw:A}"
}

_windows_require_state_path_without_symlinks() {
  local target=$1 state_root relative component current
  state_root=$(_windows_state_root) || return $?
  [[ "$target" == "$state_root" || "$target" == "$state_root/"* ]] || {
    _windows_blocked "Windows-owned path is outside the Exuvia state root"
    return $?
  }
  relative=${target#"$state_root"/}
  current=$state_root
  for component in ${(s:/:)relative}; do
    [[ -n "$component" && "$component" != . && "$component" != .. ]] || {
      _windows_blocked "Windows-owned path has an unsafe component"
      return $?
    }
    current="$current/$component"
    [[ ! -L "$current" ]] || {
      _windows_blocked "Windows-owned path contains a symlink component: $current"
      return $?
    }
  done
}

_windows_snapshot_name() {
  local snapshot=${MACLAB_WINDOWS_FUSION_SNAPSHOT:-${MACLAB_WINDOWS_TEMPLATE_SNAPSHOT:-maclab-clean}}
  [[ -n "$snapshot" && "$snapshot" != *$'\n'* && "$snapshot" != *$'\r'* && ${#snapshot} -le 80 ]] || {
    _windows_blocked "the configured Fusion snapshot name is unsafe"
    return $?
  }
  print -r -- "$snapshot"
}

_windows_snapshot_exists() {
  local vmx=$1 snapshot=$2
  windows_fusion_snapshot_uid "$vmx" "$snapshot" >/dev/null
}

_windows_clone_dir() {
  local run_id=$1 state_root
  state_root=$(_windows_state_root) || return $?
  print -r -- "$state_root/vms/windows/$run_id"
}

_windows_recorded_vmx() {
  local run_id=$1 allow_legacy=${2:-false} file clone_dir expected_vmx
  validate_run_id "$run_id" || return $?
  file=$(require_state "$run_id") || return $?
  clone_dir=$(_windows_clone_dir "$run_id") || return $?
  # Validate the entire recorded identity in a single snapshot. This check is
  # repeated whenever a caller needs to prove ownership, including teardown.
  expected_vmx=$("$MACLAB_JQ_BIN" -ser --arg id "$run_id" --arg dir "$clone_dir" --argjson legacy "$allow_legacy" '
    select(length == 1) | .[0] |
    select(.platform == "windows" and .vm_dir == $dir) |
    (if .identity_schema == 2 then "maclab-run-windows-" + $id
     elif $legacy and (has("identity_schema") | not) then "maclab-windows-" + $id
     else empty end) as $vm |
    select(.vm_name == $vm and .vmx_path == ($dir + "/" + $vm + ".vmx")) | .vmx_path
  ' "$file") || {
    _windows_blocked "Windows run $run_id does not record its exact owned VMX identity"
    return $?
  }
  _windows_require_state_path_without_symlinks "$expected_vmx" || return $?
  [[ "${clone_dir:A}" == "$clone_dir" && "${expected_vmx:A}" == "$expected_vmx" ]] || {
    _windows_blocked "Windows run $run_id clone identity does not resolve to its exact recorded path"
    return $?
  }
  print -r -- "$expected_vmx"
}

# Takes a run ID, not a VM name: a Fusion clone is identified by its exact
# run-owned path, so this is adapter-private and deliberately not the Tart-style
# platform_has_vm <name> that the macOS and Linux adapters expose.
_windows_clone_exists() {
  local run_id=$1 vmx clone_dir
  vmx=$(_windows_recorded_vmx "$run_id" true) || return $?
  clone_dir=$(_windows_clone_dir "$run_id") || return $?
  [[ -e "$vmx" || -L "$vmx" || -e "$clone_dir" || -L "$clone_dir" ]]
}

_windows_vmx_is_running() {
  local vmrun=$1 vmx=$2 log=${3:-/dev/null} output candidate
  output=$("$vmrun" -T fusion list 2>> "$log") || return 2
  while IFS= read -r candidate; do
    [[ "$candidate" == "$vmx" ]] && return 0
  done <<< "$output"
  return 1
}

_windows_stop_vmx() {
  local vmrun=$1 vmx=$2 log=$3 state deadline stop_timeout
  stop_timeout=$(( MACLAB_VM_TIMEOUT_SECONDS < 30 ? MACLAB_VM_TIMEOUT_SECONDS : 30 ))
  state=$(windows_fusion_power_state "$vmx" 2>> "$log") || return 2
  if [[ "$state" == off ]]; then
    windows_fusion_clear_stopped_process "$vmx" "$stop_timeout" >> "$log" 2>&1
    return $?
  fi
  windows_fusion_vmcli "$vmx" Power Stop --opType requireSoft >> "$log" 2>&1 || true
  deadline=$(( SECONDS + stop_timeout ))
  while (( SECONDS < deadline )); do
    state=$(windows_fusion_power_state "$vmx" 2>> "$log") || return 2
    if [[ "$state" == off ]]; then
      windows_fusion_clear_stopped_process "$vmx" "$stop_timeout" >> "$log" 2>&1
      return $?
    fi
    /bin/sleep 1
  done
  if [[ "$state" == on ]]; then
    windows_fusion_vmcli "$vmx" Power Stop --opType hard >> "$log" 2>&1 || return 2
    state=$(windows_fusion_power_state "$vmx" 2>> "$log") || return 2
  fi
  [[ "$state" == off ]] || return 2
  windows_fusion_clear_stopped_process "$vmx" "$stop_timeout" >> "$log" 2>&1
}

_windows_remove_partial_clone() {
  local run_id=$1 vmrun=$2 vmx clone_dir
  vmx=$(_windows_recorded_vmx "$run_id") || return 2
  clone_dir=$(_windows_clone_dir "$run_id")
  [[ ! -L "$clone_dir" && "$clone_dir" == "${MACLAB_STATE_DIR:A}/vms/windows/$run_id" ]] || return 2
  if [[ -f "$vmx" && ! -L "$vmx" ]]; then
    _windows_stop_vmx "$vmrun" "$vmx" /dev/null || return 2
    windows_fusion_close_window "$vmx" >/dev/null 2>&1 || true
  fi
  [[ ! -e "$clone_dir" || ( -d "$clone_dir" && ! -L "$clone_dir" ) ]] || return 2
  [[ ! -e "$clone_dir" ]] || /bin/rm -rf -- "$clone_dir"
  [[ -z $(windows_fusion_vmx_processes "$vmx") ]] || return 2
  _windows_vmx_is_running "$vmrun" "$vmx" /dev/null
  [[ $? == 1 ]] || return 2
  [[ ! -e "$vmx" && ! -L "$vmx" && ! -e "$clone_dir" && ! -L "$clone_dir" ]]
}

_windows_scp_path() {
  local path=$1
  [[ "$path" =~ '^[A-Za-z]:[\\/][A-Za-z0-9 ._\\/-]+$' && "$path" != *..* ]] || {
    _windows_blocked "Windows guest path is not a safe absolute path: $path"
    return $?
  }
  print -r -- "${path//\\//}"
}

platform_push() {
  local run_id=$1 local_path=$2 remote_path=$3 normalized
  normalized=$(_windows_scp_path "$remote_path") || return $?
  guest_ssh_args "$run_id" || return 2
  local -a recursive
  recursive=()
  [[ -d "$local_path" ]] && recursive=(-r)
  "$MACLAB_SCP_BIN" "${GUEST_SSH_OPTIONS[@]}" "${recursive[@]}" -- "$local_path" "$GUEST_SSH_DEST:$normalized"
}

platform_pull() {
  local run_id=$1 remote_path=$2 destination=$3 normalized
  normalized=$(_windows_scp_path "$remote_path") || return $?
  guest_ssh_args "$run_id" || return 2
  "$MACLAB_SCP_BIN" "${GUEST_SSH_OPTIONS[@]}" -r -- "$GUEST_SSH_DEST:$normalized" "$destination"
}

platform_exec() {
  local run_id=$1
  shift
  remote_exec "$run_id" "$@"
}

# A directory the SSH session creates, and therefore owns and can write. The
# top level of C:\ProgramData\maclab is not writable from a session: those files
# came from the elevated provisioner.
_windows_run_helper_dir() {
  local run_id=$1
  validate_run_id "$run_id" || return $?
  print -r -- 'C:\ProgramData\maclab\runs\'"$run_id"'\helpers'
}

# KVM artifact verification compares the guest hash with the host file.
# An absent or unreadable destination cannot satisfy that comparison.
_windows_guest_file_sha256() {
  local run_id=$1 guest_path=$2 output
  output=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
    '(Get-FileHash -LiteralPath $args[0] -Algorithm SHA256 -ErrorAction Stop).Hash' \
    "$guest_path" 2>/dev/null) || return 2
  print -r -- "${${output//[$'\r\n \t']/}:l}"
}

# Only the fixed scheduled-task runner can already exist in a fresh clone.
# Prepare the run-owned directory and check the runner in one PowerShell
# session. Clear the ISO's read-only attribute only when replacement is needed.
_windows_prepare_helpers() {
  local run_id=$1 helper_dir=$2 runner_sha=$3
  remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command '
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $dir, $runner, $expected = $args
    [void](New-Item -ItemType Directory -Path $dir -Force)
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { exit 1 }
    if (Test-Path -LiteralPath $runner -PathType Leaf) {
      $hash = (Get-FileHash -LiteralPath $runner -Algorithm SHA256).Hash
      if ($hash -ne $expected) {
        $item = Get-Item -LiteralPath $runner -Force
        if ($item.IsReadOnly) { $item.IsReadOnly = $false }
      }
      $hash
    } else { "absent" }
  ' "$helper_dir" "$MACLAB_WINDOWS_RUNNER" "$runner_sha"
}

# Asks the guest why a transfer failed, instead of leaving the operator to infer
# it from a suppressed scp error. Writes evidence beside the run's other
# readiness artifacts and echoes a one-line summary for the BLOCKED message.
_windows_diagnose_helper_write() {
  local run_id=$1 result=$2 guest_path=$3 dir=${3%\\*} report
  report=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
    "\$ProgressPreference='SilentlyContinue'; \
     \$d='$dir'; \$f='$guest_path'; \$probe = Join-Path \$d ('write-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp'); \
     \$canWrite = \$false; \$writeError = ''; \
     try { Set-Content -LiteralPath \$probe -Value 'probe' -ErrorAction Stop; \$canWrite = \$true; Remove-Item -LiteralPath \$probe -Force -ErrorAction SilentlyContinue } catch { \$writeError = \$_.Exception.Message }; \
     [ordered]@{ directory=\$d; directoryExists=(Test-Path -LiteralPath \$d -PathType Container); \
       fileExists=(Test-Path -LiteralPath \$f -PathType Leaf); \
       fileReadOnly=[bool](Get-Item -LiteralPath \$f -Force -ErrorAction SilentlyContinue).IsReadOnly; \
       directoryWritable=\$canWrite; writeError=\$writeError; \
       whoami=(whoami); elevated=([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } | ConvertTo-Json -Compress" \
    2>&1) || report="{\"error\":\"the guest could not be asked about $guest_path\"}"
  print -r -- "$report" > "$result/windows-helpers-blocked.json" 2>/dev/null || true
  print -r -- "${report//$'\n'/ }"
}

# Uploads the current working-tree run-time helpers and proves each landed
# byte-for-byte before anything invokes them. The proof is the point: a silent
# no-op here would leave every later step exercising whatever code the image was
# built with, so the run would report a verdict about stale helper code.
_windows_ship_runtime_helpers() {
  local run_id=$1 result=$2 spec name placement guest_path source_path expected record shipped helper_dir
  local runner_sha="" actual index push_error diagnosis proof
  local -a records sources guest_paths
  helper_dir=$(_windows_run_helper_dir "$run_id") || return $?
  _windows_scp_path "$helper_dir" >/dev/null || return $?
  for spec in ${(f)"$(windows_runtime_helper_specs)"}; do
    name=${spec%%$'\t'*}
    placement=${spec#*$'\t'}
    source_path=$(windows_runtime_helper_source "$name") || {
      _windows_blocked "Windows run-time guest helper is missing or unsafe: $name"
      return $?
    }
    expected=$(/usr/bin/shasum -a 256 -- "$source_path" | /usr/bin/awk '{print $1}') || return 2
    [[ "$expected" =~ '^[0-9a-f]{64}$' ]] || {
      _windows_blocked "Windows run-time guest helper could not be hashed: $name"
      return $?
    }
    if [[ "$placement" == fixed ]]; then
      guest_path=$MACLAB_WINDOWS_RUNNER
      runner_sha=$expected
    else
      guest_path="$helper_dir\\$name"
    fi
    _windows_scp_path "$guest_path" >/dev/null || return $?
    sources+=("$source_path")
    guest_paths+=("$guest_path")
    record=$("$MACLAB_JQ_BIN" -cn --arg source "$name" --arg guest_path "$guest_path" \
      --arg sha256 "$expected" --arg placement "$placement" \
      '{source:$source,guest_path:$guest_path,sha256:$sha256,placement:$placement}') || return 2
    records+=("$record")
  done
  [[ -n "$runner_sha" ]] || {
    _windows_blocked "no fixed Windows run-time guest helper was declared"
    return $?
  }
  actual=$(_windows_prepare_helpers "$run_id" "$helper_dir" "$runner_sha") || {
    _windows_blocked "Windows helper directory or scheduled-task runner preparation failed"
    return $?
  }
  actual=${actual%$'\r'}
  [[ "$actual" == absent || "$actual" =~ '^[0-9A-Fa-f]{64}$' ]] || {
    _windows_blocked "invalid Windows scheduled-task runner hash response"
    return $?
  }
  for (( index = 1; index <= ${#sources}; index++ )); do
    source_path=${sources[$index]}
    guest_path=${guest_paths[$index]}
    [[ "$guest_path" == "$MACLAB_WINDOWS_RUNNER" && "${actual:l}" == "$runner_sha" ]] && continue
    if ! push_error=$(platform_push "$run_id" "$source_path" "$guest_path" 2>&1 >/dev/null); then
      diagnosis=$(_windows_diagnose_helper_write "$run_id" "$result" "$guest_path")
      _windows_blocked "Windows run-time guest helper could not be uploaded: ${source_path:t}. scp: ${push_error//$'\n'/ } guest: $diagnosis"
      return $?
    fi
  done

  # Read every path back after SCP, including an unchanged runner. The guest
  # receives only paths. Require one complete response in the requested order.
  proof=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command '
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $proof = foreach ($file in $args) {
      $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
      @{ guest_path = $file; sha256 = $hash.ToLowerInvariant() }
    }
    ConvertTo-Json -InputObject @($proof) -Compress
  ' "${guest_paths[@]}") || {
    _windows_blocked "Windows run-time guest helper hash readback failed"
    return $?
  }
  shipped=$("$MACLAB_JQ_BIN" -cse --argjson helpers "[${(j:,:)records}]" '
    select(length == 1 and .[0] == ($helpers | map({guest_path,sha256}))) |
    {schema:2,verified:"guest-sha256-readback",helpers:$helpers}
  ' <<< "$proof") || {
    _windows_blocked "Windows guest helper hashes did not match their working-tree sources"
    return $?
  }
  print -r -- "$shipped" > "$result/windows-helpers-ready.json" || return 2
  state_set "$run_id" '.windows_runtime_helpers = $helpers' --argjson helpers "[${(j:,:)records}]"
}

# Where this run actually invokes a helper from. Falls back to the baked path so
# a run created before helper shipping existed still works.
_windows_guest_helper_path() {
  local run_id=$1 name=$2 fallback=$3 file recorded
  file=$(require_state "$run_id") || return 2
  recorded=$("$MACLAB_JQ_BIN" -r --arg name "$name" '
    (.windows_runtime_helpers // []) | map(select(.source == $name))
    | if length == 1 then .[0].guest_path else "" end
  ' "$file") || return 2
  [[ -n "$recorded" ]] || { print -r -- "$fallback"; return 0; }
  _windows_scp_path "$recorded" >/dev/null || return $?
  print -r -- "$recorded"
}

_windows_bridge_payload() {
  local action=$1
  shift
  "$MACLAB_JQ_BIN" -nr --arg action "$action" --arg winappPath "$MACLAB_WINDOWS_UI" \
    '{version:1,action:$action,arguments:$ARGS.positional,winappPath:$winappPath} | @base64' --args -- "$@"
}

_windows_bridge_call() {
  local run_id=$1 timeout=$2 action=$3 payload timeout_ms outer_timeout bridge_client console
  local -a console_args=()
  shift 3
  payload=$(_windows_bridge_payload "$action" "$@") || return 2
  bridge_client=$(_windows_guest_helper_path "$run_id" bridge-client.ps1 "$MACLAB_WINDOWS_BRIDGE_CLIENT") || return 2
  # Only ordinary UI calls may use the live console. Credentials always use
  # the registered one-shot task, after the recorder has stopped.
  if [[ "${MACLAB_SELECTED_RECORD_VIDEO:-false}" == true && "$action" == (launch|winapp|see|health) ]]; then
    console=$("$MACLAB_JQ_BIN" -er '
      if .video.status != "recording" then "task"
      else select(.secret_bearing == false) | .video.console |
        select((.id | test("^[a-f0-9]{32}$")) and
               (.pid | type == "number" and . > 0 and . < 2147483648 and . == floor)) |
        "\(.id):\(.pid)"
      end' "$(require_state "$run_id")") || return 2
    [[ "$console" == task ]] || console_args=(-ConsoleId "${console%:*}" -ConsolePid "${console#*:}")
  fi
  timeout_ms=$(( timeout * 1000 ))
  (( timeout_ms > 60000 )) && timeout_ms=60000
  outer_timeout=$(( timeout_ms / 1000 + 5 ))
  remote_exec_timed "$run_id" "$outer_timeout" powershell.exe -NoLogo -NoProfile -NonInteractive \
    -ExecutionPolicy Bypass -File "$bridge_client" \
    -RequestBase64 "$payload" -TaskPath "$MACLAB_WINDOWS_BRIDGE_TASK_PATH" \
    -TaskName "$MACLAB_WINDOWS_BRIDGE_TASK_NAME" -PipeName "$MACLAB_WINDOWS_BRIDGE_PIPE" \
    -ExpectedUser "$(run_ssh_user "$run_id")" -WinAppPath "$MACLAB_WINDOWS_UI" -TimeoutMs "$timeout_ms" "${console_args[@]}"
}

_windows_bridge_health() {
  local run_id=$1 timeout=${2:-15} response user code
  response=$(_windows_bridge_call "$run_id" "$timeout" health)
  code=$?
  (( code == 0 )) || { notice "InteractiveToken health exit $code"; return 1; }
  user=$(run_ssh_user "$run_id") || return 1
  "$MACLAB_JQ_BIN" -se --arg version "$MACLAB_WINAPP_VERSION" --arg user "$user" '
    select(length == 1) | .[0] |
    .success == true and ([.session.pid, .session.sessionId] | all(type == "number" and . > 0 and . == floor))
    and .session.sessionId == .session.activeConsoleSessionId
    and (.session.user | split("\\")[-1] | ascii_downcase) == ($user | ascii_downcase)
    and .output.interactive == true and .output.pipeFirstInstance == true
    and .output.pipeRejectRemoteClients == true and .output.pipeInstances == 1
    and (.output.pipeAclSids | type == "array" and length == 2)
    and (.output.winappVersion | type == "string" and contains($version))
  ' <<< "$response" >/dev/null || return 1
  print -r -- "$response"
}

# Called only during startup, before installation or credential entry. Report
# console and task state without reading credentials or process command lines.
_windows_console_diagnostics() {
  local run_id=$1 result=$2 vmx=$3 client
  client=$(_windows_guest_helper_path "$run_id" bridge-client.ps1 "$MACLAB_WINDOWS_BRIDGE_CLIENT") || return 1
  if [[ ! -s "$result/evidence/windows-console.png" ]]; then
    windows_fusion_vmcli "$vmx" MKS captureScreenshot "$result/evidence/windows-console.png" \
      >> "$result/windows-bridge.log" 2>&1 || true
  fi
  remote_exec_timed "$run_id" 15 powershell.exe -NoLogo -NoProfile -NonInteractive -Command '
    $ProgressPreference="SilentlyContinue"
    $task = Get-ScheduledTask -TaskPath "\Maclab\" -TaskName Interactive
    $info = $task | Get-ScheduledTaskInfo
    $user = Get-LocalUser -Name admin
    $scripts = foreach ($file in @($args[0], "C:\ProgramData\maclab\interactive-runner.ps1")) {
      $tokens = $errors = $null
      [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
      [ordered]@{ name=[IO.Path]::GetFileName($file); errors=@($errors | ForEach-Object {
        @{ line=$_.Extent.StartLineNumber; id=$_.ErrorId }
      }) }
    }
    [ordered]@{
      taskState=[string]$task.State; lastTaskResult=$info.LastTaskResult
      explorerSessions=@(Get-Process explorer -ErrorAction SilentlyContinue | ForEach-Object { $_.SessionId })
      logonUI=[bool](Get-Process LogonUI -ErrorAction SilentlyContinue)
      passwordExpired=($null -ne $user.PasswordExpires -and $user.PasswordExpires -le (Get-Date))
      scripts=@($scripts)
    } | ConvertTo-Json -Compress -Depth 6' "$client" \
    > "$result/windows-console.json" 2>> "$result/windows-bridge.log"
}

platform_doctor() {
  local run_id=${1:-} host_only=${2:-false} vmrun vmcli template_vmx snapshot snapshot_uid manifest
  local vmx_hash provision_hash
  [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "BLOCKED: Windows Exuvia requires Apple Silicon macOS" 2
  need_command "$MACLAB_JQ_BIN"
  need_command "$MACLAB_SSH_BIN"
  need_command "$MACLAB_SCP_BIN"
  need_command /usr/bin/iconv
  need_command /usr/bin/perl
  vmrun=$(_windows_vmrun_bin) || return $?
  vmcli=$(windows_fusion_vmcli_bin) || return $?
  [[ "$MACLAB_WINAPP_VERSION" == 0.5.0 ]] \
    || fail "BLOCKED: Windows automation is pinned to WinApp 0.5.0" 2
  # A minimum version plus a live capability probe, rather than one exact build.
  # windows_fusion_capabilities prints its own BLOCKED reason naming the specific
  # capability that is missing.
  if [[ -z ${MACLAB_VMRUN_BIN:-} ]]; then
    windows_fusion_capabilities >/dev/null || return 2
  fi
  [[ -f "$MACLAB_SSH_KEY" && -f "$MACLAB_SSH_KEY.pub" ]] \
    || fail "BLOCKED: dedicated SSH key is missing; run bin/bootstrap-host" 2
  if [[ "$host_only" != true ]]; then
    template_vmx=$(_windows_template_vmx) || return $?
    snapshot=$(_windows_snapshot_name) || return $?
    snapshot_uid=$(windows_fusion_snapshot_uid "$template_vmx" "$snapshot") \
      || fail "BLOCKED: the exact Windows template snapshot could not be resolved" 2
    manifest=$MACLAB_WINDOWS_TEMPLATE_MANIFEST
    [[ -f "$manifest" ]] || fail "BLOCKED: Windows template has not passed verification" 2
    vmx_hash=$(windows_fusion_vmx_configuration_sha256 "$template_vmx") \
      || fail "BLOCKED: Windows template VMX configuration could not be fingerprinted" 2
    # Substrate only. The run-time helpers are uploaded and proven during `up`,
    # so they are not part of what the image is asked to match.
    provision_hash=$(windows_provision_payload_sha256) \
      || fail "BLOCKED: Windows provisioning payload could not be hashed" 2
    "$MACLAB_JQ_BIN" -e --arg vmx "$template_vmx" --arg snapshot "$snapshot" \
      --arg snapshot_uid "$snapshot_uid" \
      --arg vmx_hash "$vmx_hash" \
      --arg iso_hash "$MACLAB_WINDOWS_ISO_SHA256" --arg winapp "$MACLAB_WINAPP_VERSION" \
      --arg winapp_hash "$MACLAB_WINAPP_ARM64_SHA256" \
      --arg provision_schema "$MACLAB_WINDOWS_PROVISION_SCHEMA" --arg provision_hash "$provision_hash" '
      .vmx == $vmx and .snapshot == $snapshot and .snapshot_uid == $snapshot_uid
      and .clone_strategy == "full"
      and .vmx_configuration_sha256 == $vmx_hash
      # Fusion identity is recorded as provenance, not asserted against the
      # installed build. Requiring equality here is what made a Fusion
      # auto-update invalidate a template that had not changed at all; the live
      # capability probe above is what actually gates the run.
      and (.fusion_bundle_version | type == "string" and length > 0)
      and (.fusion_build | type == "string" and length > 0)
      and .vmcli_full_clone_probe == "passed"
      and .iso.sha256 == $iso_hash
      and .guest.success == true and .guest.architecture == "ARM64"
      and .winapp.version == $winapp and .winapp.sha256 == $winapp_hash
      and .provision.schema == $provision_schema and .provision.sha256 == $provision_hash
      and (.guest.vmwareToolsVersion | length > 0)
      and .guest.bridge.logonType == "InteractiveToken"
      and .guest.bridge.localOnly == true and .guest.bridge.oneShot == true
      and .guest.uiProof.listWindows == true and .guest.uiProof.inspect == true
      and .guest.uiProof.click == true and .guest.uiProof.sendKeys == true
      and .guest.uiProof.markerObserved == true
      and .guest.uiProof.nonblank == true and .vision_proof == "passed"
    ' "$manifest" >/dev/null || fail "BLOCKED: Windows template verification manifest is stale or invalid" 2
  fi
  print -r -- "PASS: Windows host prerequisites"
  print -r -- "HYPERVISOR=VMware Fusion"
  print -r -- "WINAPP_VERSION=$MACLAB_WINAPP_VERSION"
  [[ "$host_only" == true ]] || print -r -- "TEMPLATE_VMX=$template_vmx"
}

_windows_up_failure() {
  local run_id=$1 vmrun=$2 reason=$3
  _windows_remove_partial_clone "$run_id" "$vmrun" || true
  rollback_up "$run_id" "$reason"
}

_windows_readiness_fail() {
  local result=$1 step=$2
  print -r -- "FAILED_STEP=$step" >> "$result/windows-ui-readiness.log"
  return 1
}

_windows_clone_ui_readiness() {
  local run_id=$1 result=$2 fixture='C:\ProgramData\maclab\runs\template\apps\notepad.exe'
  local ready_dir='C:\ProgramData\maclab\runs\'"$run_id"
  local screenshot="$ready_dir\readiness.png" proof_script="$ready_dir\prove-image.ps1" marker="maclab windows per-run proof $run_id"
  local launch proof step screenshot_width screenshot_height inspect capture variance normalized local_png
  : > "$result/windows-ui-readiness.log"
  # One console task owns the fixed fixture from launch through disposal.
  if ! proof=$(_windows_bridge_call "$run_id" 45 readiness "$run_id" 2>>"$result/windows-ui-readiness.log"); then
    step=$("$MACLAB_JQ_BIN" -r 'select(.error.code == "readiness_failed") | .error.message' <<< "$proof" 2>/dev/null)
    case "$step" in
      launch-fixture|fixture-window) ;;
      *) step=interactive-proof ;;
    esac
    _windows_readiness_fail "$result" "$step"
    return 1
  fi
  launch=$("$MACLAB_JQ_BIN" -cse --arg fixture "$fixture" '
    select(length == 1) | .[0] |
    select(.success == true and .exitCode == 0 and (.session.sessionId | type == "number" and . > 0 and . == floor) and
      .session.sessionId == .session.activeConsoleSessionId) | .output.launch |
    select(.filePath == $fixture and (.processId | type == "number" and . > 0 and . == floor))
  ' <<< "$proof") || { _windows_readiness_fail "$result" launch-process-id; return 1; }
  # Typing may add a * to Notepad's title. Require the exact launched process
  # and HWND throughout, then independently check the actual marker readback.
  proof=$("$MACLAB_JQ_BIN" -ce --argjson launch "$launch" --arg marker "$marker" --arg path "$screenshot" '
    $launch.processId as $pid | .output |
    .window as $w | (.inspect | fromjson) as $tree | (.screenshot | fromjson) as $shot |
    (.wait | fromjson) as $wait |
    select($w.processId == $pid and ($w.hwnd | tostring | test("^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$")) and
      ($w.title | type == "string" and length > 0) and
      ($tree.windows | type == "array" and length == 1) and
      $tree.windows[0].hwnd == $w.hwnd and $tree.windows[0].title == $w.title and
      $wait.found == true and ($wait.timedOut // false) == false and (.value | fromjson | .text) == $marker and
      $shot.processId == $pid and $shot.hwnd == $w.hwnd and ($shot.filePath // $shot.path) == $path and
      ([$w.width, $w.height, $shot.width, $shot.height] | all(type == "number" and . > 0)) and
      ([$w.width - $shot.width, $w.height - $shot.height] | all(. >= 0 and . <= 64))) |
    {window:$w,inspect:$tree,screenshot:$shot}
  ' <<< "$proof") || { _windows_readiness_fail "$result" inconsistent-input-or-capture; return 1; }
  "$MACLAB_JQ_BIN" -c '[.window]' <<< "$proof" > "$result/windows-ui-readiness-list.json" || return 1
  inspect=$("$MACLAB_JQ_BIN" -c '.inspect' <<< "$proof")
  capture=$("$MACLAB_JQ_BIN" -c '.screenshot' <<< "$proof")
  print -r -- "$capture" > "$result/windows-ui-readiness-capture.json" || return 1
  screenshot_width=$(print -r -- "$capture" | "$MACLAB_JQ_BIN" -r '.width')
  screenshot_height=$(print -r -- "$capture" | "$MACLAB_JQ_BIN" -r '.height')
  platform_push "$run_id" "$MACLAB_HOME/libexec/guest/windows/prove-image.ps1" "$proof_script" \
    >/dev/null 2>&1 || { _windows_readiness_fail "$result" stage-pixel-proof; return 1; }
  variance=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive \
    -ExecutionPolicy Bypass -File "$proof_script" -Path "$screenshot" \
    -ExpectedWidth "$screenshot_width" -ExpectedHeight "$screenshot_height" \
    2> "$result/windows-pixel-variance.stderr.log") \
    || { _windows_readiness_fail "$result" pixel-variance; return 1; }
  print -r -- "$variance" | "$MACLAB_JQ_BIN" -e \
    --argjson width "$screenshot_width" --argjson height "$screenshot_height" \
    '.nonblank == true and .sampledColors > 1 and .width == $width and .height == $height' >/dev/null || { _windows_readiness_fail "$result" pixel-variance-schema; return 1; }
  print -r -- "$variance" > "$result/windows-capture-ready.json" || { _windows_readiness_fail "$result" capture-evidence; return 1; }
  local_png="$result/evidence/windows-readiness.png"
  platform_pull "$run_id" "$screenshot" "$local_png" >/dev/null 2>&1 || { _windows_readiness_fail "$result" pull-screenshot; return 1; }
  [[ -f "$local_png" && $(/usr/bin/stat -f %z "$local_png" 2>/dev/null) -ge 1024 ]] || { _windows_readiness_fail "$result" local-screenshot; return 1; }
  normalized=$(print -r -- "$inspect" | _windows_normalize_winapp "$run_id" inspect true) || { _windows_readiness_fail "$result" normalize-inspect; return 1; }
  normalized=$(print -r -- "$normalized" | "$MACLAB_JQ_BIN" -c \
    --argjson screenshot "$capture" --argjson launch "$launch" \
    '.command = "readiness" | .data.screenshot = $screenshot
     | .data.launch = $launch
     | .data.input_proof = {click:true,send_input:true,unlocked_console:true,marker_observed:true,nonblank:true,pixel_variance:true}') || { _windows_readiness_fail "$result" normalize-readiness; return 1; }
  print -r -- "$normalized" > "$result/windows-ui-ready.json" || { _windows_readiness_fail "$result" ui-evidence; return 1; }
  # The guest closed this fixture. Its HWND belongs only in the proof.
  return 0
}

platform_up() {
  local run_id=$1 file run_status vm vmx clone_dir result template_vmx snapshot snapshot_uid manifest_snapshot_uid vmrun ip deadline start_epoch health system_json recorded_template recorded_snapshot
  file=$(require_state "$run_id")
  run_status=$("$MACLAB_JQ_BIN" -r '.status' "$file")
  [[ "$run_status" == created ]] || fail "BLOCKED: run $run_id has status $run_status" 2
  platform_doctor "$run_id" false >/dev/null
  acquire_lock "$run_id" windows
  vm=$(state_get "$run_id" vm_name)
  vmx=$(_windows_recorded_vmx "$run_id") || { release_lock "$run_id" windows; return 2; }
  clone_dir=$(_windows_clone_dir "$run_id")
  result=$(state_get "$run_id" result_dir)
  template_vmx=$(_windows_template_vmx) || { release_lock "$run_id" windows; return 2; }
  snapshot=$(_windows_snapshot_name) || { release_lock "$run_id" windows; return 2; }
  recorded_template=$("$MACLAB_JQ_BIN" -r '.template_vmx // ""' "$file")
  recorded_snapshot=$("$MACLAB_JQ_BIN" -r '.fusion_snapshot // ""' "$file")
  [[ "${recorded_template:A}" == "$template_vmx" && "$recorded_snapshot" == "$snapshot" ]] \
    || { release_lock "$run_id" windows; fail "BLOCKED: recorded Windows template VMX or snapshot drifted from the pinned configuration" 2; }
  _windows_clone_exists "$run_id"
  case $? in
    0) release_lock "$run_id" windows; fail "BLOCKED: Windows clone path already exists" 2 ;;
    1) ;;
    *) release_lock "$run_id" windows; fail "BLOCKED: Windows clone destination identity could not be verified" 2 ;;
  esac
  vmrun=$(_windows_vmrun_bin) || { release_lock "$run_id" windows; return 2; }
  snapshot_uid=$(windows_fusion_snapshot_uid "$template_vmx" "$snapshot") \
    || { release_lock "$run_id" windows; fail "BLOCKED: the exact Windows template snapshot could not be resolved" 2; }
  manifest_snapshot_uid=$("$MACLAB_JQ_BIN" -r '.snapshot_uid // ""' "$MACLAB_WINDOWS_TEMPLATE_MANIFEST")
  [[ -n "$manifest_snapshot_uid" && "$snapshot_uid" == "$manifest_snapshot_uid" ]] \
    || { release_lock "$run_id" windows; fail "BLOCKED: the verified Windows template snapshot identity changed" 2; }
  mkdir -p "${clone_dir:h}"
  if ! /bin/mkdir "$clone_dir"; then
    release_lock "$run_id" windows
    fail "BLOCKED: the exact Windows clone destination could not be reserved" 2
  fi
  if ! windows_fusion_vmcli "$template_vmx" Snapshot Clone "$snapshot_uid" "$vmx" "$vm" \
    >> "$result/fusion.clone.log" 2>&1; then
    _windows_up_failure "$run_id" "$vmrun" "Fusion could not create the authorized full Windows clone"
  fi
  [[ -f "$vmx" && ! -L "$vmx" ]] \
    || _windows_up_failure "$run_id" "$vmrun" "Fusion clone did not produce the recorded run-owned VMX"
  state_set "$run_id" '.status = "starting" | .vm_start_at = $started | .clone_type = $clone_type' \
    --arg started "$(date -u +%FT%TZ)" --arg clone_type "$WINDOWS_CLONE_TYPE"
  start_epoch=$(date +%s)
  # --soft starts the clone through the Fusion service, which is what puts it in
  # the inventory vmcli and vmrun answer from. Started without it, the guest runs
  # and SSH works, but `Power query` reports it "off" and `vmrun list` never
  # names it — so two of teardown's three deletion proofs would pass on a VM that
  # is still running, leaving only the vmware-vmx process check doing real work.
  windows_fusion_vmcli "$vmx" Power Start --soft >> "$result/fusion.start.log" 2>&1 \
    || _windows_up_failure "$run_id" "$vmrun" "Fusion could not start the Windows clone"
  deadline=$(( SECONDS + MACLAB_VM_TIMEOUT_SECONDS ))
  ip=""
  until ip=$(windows_fusion_dhcp_ip "$vmx" "$template_vmx" "$start_epoch" 2>> "$result/fusion.start.log"); do
    (( SECONDS < deadline )) || _windows_up_failure "$run_id" "$vmrun" "Windows guest did not receive an IP address"
    /bin/sleep 2
  done
  [[ -n "$ip" && "$ip" != *[!0-9.]* ]] \
    || _windows_up_failure "$run_id" "$vmrun" "Windows guest received an invalid DHCP address"
  state_set "$run_id" '.ip = $ip' --arg ip "$ip"
  wait_for_guest_ssh "$run_id" "$result" \
    || _windows_up_failure "$run_id" "$vmrun" "key-only Windows OpenSSH did not become ready"
  # Ship the run-time helpers before the first call that runs one. The bridge
  # health probe below starts \Maclab\Interactive, which executes the runner, so
  # anything after this point would otherwise be testing the image's copy.
  _windows_ship_runtime_helpers "$run_id" "$result" \
    || _windows_up_failure "$run_id" "$vmrun" "the current Windows run-time guest helpers could not be shipped to the clone and proven"
  # sshd answers before autologon has finished producing the interactive console
  # session the bridge has to match, so a single probe here fails on a guest that
  # is merely still starting. The health call is a read-only check, so polling it
  # is safe; the deadline is the same one the Linux session gate uses.
  deadline=$(( SECONDS + MACLAB_SESSION_TIMEOUT_SECONDS ))
  health=""
  local attempts=0
  while (( SECONDS < deadline )); do
    health=$(_windows_bridge_health "$run_id" 15 2>>"$result/windows-bridge.log") && break
    health=""
    (( ++attempts ))
    if (( attempts == 2 )); then
      _windows_console_diagnostics "$run_id" "$result" "$vmx" || true
      if "$MACLAB_JQ_BIN" -e '.passwordExpired == true and .logonUI == true and .explorerSessions == []' \
          "$result/windows-console.json" >/dev/null 2>&1; then
        _windows_up_failure "$run_id" "$vmrun" "Windows guest admin logon expired before InteractiveToken startup (see windows-console.json)"
      fi
    fi
    (( SECONDS < deadline )) || break
    /bin/sleep $(( deadline - SECONDS > 5 ? 5 : 1 ))
  done
  if [[ -z "$health" ]]; then
    _windows_console_diagnostics "$run_id" "$result" "$vmx" || true
    _windows_up_failure "$run_id" "$vmrun" "the InteractiveToken bridge did not match the active admin console session (see windows-console.json and windows-bridge.log)"
  fi
  print -r -- "$health" > "$result/windows-bridge-ready.json"
  system_json=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command '
    $ProgressPreference = "SilentlyContinue"
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $tools = Get-Service VMTools -ErrorAction Stop
    $toolsBinary = Get-Item "$env:ProgramFiles\VMware\VMware Tools\vmtoolsd.exe" -ErrorAction SilentlyContinue
    $video = Get-CimInstance Win32_VideoController | Where-Object {
      $null -ne $_.CurrentHorizontalResolution -and $null -ne $_.CurrentVerticalResolution
    } | Select-Object -First 1
    if ((Get-Service sshd).Status -ne "Running" -or $null -eq $video) { exit 21 }
    [ordered]@{
      caption=$os.Caption; version=$os.Version; build=$os.BuildNumber; updateLevel=$os.CSDVersion
      architecture=if ($cpu.Architecture -eq 12) { "arm64" } else { "unsupported" }
      toolsStatus=[string]$tools.Status; toolsVersion=[string]$toolsBinary.VersionInfo.FileVersion
      displayWidth=[int]$video.CurrentHorizontalResolution; displayHeight=[int]$video.CurrentVerticalResolution
    } | ConvertTo-Json -Compress') \
    || _windows_up_failure "$run_id" "$vmrun" "Windows OS, OpenSSH, or VMware Tools readiness failed"
  print -r -- "$system_json" | "$MACLAB_JQ_BIN" -e \
    --argjson width "${MACLAB_WINDOWS_DISPLAY%x*}" --argjson height "${MACLAB_WINDOWS_DISPLAY#*x}" \
    '.architecture == "arm64" and .toolsStatus == "Running" and .displayWidth == $width and .displayHeight == $height' >/dev/null \
    || _windows_up_failure "$run_id" "$vmrun" "Windows ARM64 guest architecture, VMware Tools, or display readiness failed"
  print -r -- "$system_json" > "$result/windows-system-ready.json"
  _windows_clone_ui_readiness "$run_id" "$result" \
    || _windows_up_failure "$run_id" "$vmrun" "per-clone WinApp inspect, real input, and nonblank 1440x900 screenshot proof failed"
  state_set "$run_id" '
    .status = "running" | .ready_at = $ready | .architecture = "arm64"
    | .guest_version = ($system.caption + " " + $system.version) | .guest_build = $system.build
    | .guest_update_level = ($system.updateLevel // "") | .guest_tools_version = ($system.toolsVersion // "")
    | .ui_driver_version = $winapp | .guest_session = "interactive-console"
  ' --arg ready "$(date -u +%FT%TZ)" --argjson system "$system_json" --arg winapp "$MACLAB_WINAPP_VERSION"
  add_timeline_entry "$run_id" "Windows VM ready" "The fresh Fusion clone passed key-only OpenSSH, ARM64, VMware Tools, and active-console InteractiveToken bridge gates." PASS
  print -r -- "RUN_ID=$run_id"
  print -r -- "VM_NAME=$vm"
  print -r -- "IP=$ip"
  print -r -- "RESULT_DIR=$result"
}

_windows_normalize_winapp() {
  local run_id=$1 command=$2 success=$3
  local snapshot_id="windows-$run_id-$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM"
  "$MACLAB_JQ_BIN" -c --arg command "$command" --arg snapshot "$snapshot_id" --argjson success "$success" '
    # Only object nodes. A UIA tree is not uniformly objects: a full Notepad
    # tree carries descendants that are bare strings, and indexing one for
    # boundingRectangle aborts the whole normalization, so `see` failed with
    # "WinApp inspect JSON could not be normalized" for every window whose tree
    # contained one. It reproduced only without --interactive, which is exactly
    # the form docs/runner.md prescribes for a checkpoint capture, so the
    # documented Windows UI step was the broken one.
    def nodes: ., (.children[]? | select(type == "object") | nodes);
    def number_or_zero: if type == "number" then . else 0 end;
    . as $raw |
    if $command == "set-value" or $command == "send-keys" or $command == "type" then
      if $success then
        {success:true,platform:"windows",command:$command,data:{value_omitted:true}}
      else
        {success:false,platform:"windows",command:$command,data:{value_omitted:true},
         error:($raw.error // {code:"winapp_failed",message:"WinApp command failed"})}
      end
    elif $success == false then
      {success:false,platform:"windows",command:$command,data:$raw,error:($raw.error // {code:"winapp_failed",message:"WinApp command failed"})}
    elif $command == "inspect" or $command == "see" then
      # WinApp can put x, y, width and height directly on an element.
      [ $raw.windows[]? as $w | $w.elements[]? | select(type == "object") | nodes | . as $e |
        (($e.boundingRectangle // $e.bounds // $e) | {
          x:((.x // .left // 0)|number_or_zero), y:((.y // .top // 0)|number_or_zero),
          width:((.width // ((.right // 0)-(.left // 0)) // 0)|number_or_zero),
          height:((.height // ((.bottom // 0)-(.top // 0)) // 0)|number_or_zero)
        }) as $b |
        ($e.selector // "") as $selector | ($e.automationId // "") as $automation |
        {id:$selector,selector:$selector,automation_id:$automation,name:($e.name // ""),
         role_description:(if (($e.isPassword // false) == true and $automation != "" and $selector == $automation)
           then "secure text field" else (($e.controlType // $e.type // "unknown")|ascii_downcase) end),
         is_actionable:(($selector != "") and ($e.isEnabled == null or $e.isEnabled == true)
           and ($e.isOffscreen == null or $e.isOffscreen == false)
           and $b.width > 0 and $b.height > 0),bounds:$b,raw:$e,window_hwnd:$w.hwnd,window_title:$w.title}
      ] as $flat |
      {success:true,platform:"windows",command:$command,
       data:($raw + {snapshot_id:$snapshot,window_title:(if ($raw.windows|length)==1 then $raw.windows[0].title else "" end),ui_elements:$flat})}
    elif $command == "list-windows" then
      {success:true,platform:"windows",command:$command,data:{snapshot_id:$snapshot,windows:$raw}}
    else
      {success:true,platform:"windows",command:$command,data:$raw}
    end
  '
}

_windows_persist_exact_window() {
  local run_id=$1 command=$2 app=${3:-} window
  # Read the window once, regardless of the size of its accessibility tree.
  # A list can be ambiguous, but a targeted observation cannot.
  window=$("$MACLAB_JQ_BIN" -c --arg command "$command" '
    (if $command == "list-windows" then . else .windows end) |
    select(type == "array" and length == 1) | .[0] |
    {hwnd:(.hwnd | tostring),title} |
    select((.hwnd | test("^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$")) and
      (.title | type == "string" and length > 0))
  ') || return 2
  if [[ -z "$window" ]]; then
    [[ "$command" == list-windows ]] && return 0
    fail "BLOCKED: WinApp $command requires one unambiguous window" 2
  fi
  state_set "$run_id" '
    .windows_hwnd = $window.hwnd | .windows_window_title = $window.title |
    if $app != "" then .windows_app = $app else . end
  ' --argjson window "$window" --arg app "$app"
}

_windows_unwrap_winapp_output() {
  "$MACLAB_JQ_BIN" -ce '
    if type == "object" and has("value") and has("Count") then
        if (.Count | type) != "number" then error("invalid WinApp Count")
        elif (.value | type) == "array" and .Count == (.value | length) then .value
        elif (.value | type) != "array" and .Count == 1 then .value
        else error("inconsistent WinApp value wrapper")
        end
      else .
      end
  '
}

_windows_ui_see() {
  local run_id=$1 timeout=$2 app="" window_title="" image_path="" arg response observation normalized
  shift 2
  local -a inspect_options
  inspect_options=()
  while (( $# )); do
    arg=$1
    case "$arg" in
      --app|-a) app=${2:-}; shift 2 ;;
      --window-title) window_title=${2:-}; shift 2 ;;
      --path|--output) image_path=${2:-}; shift 2 ;;
      --json) shift ;;
      --depth) inspect_options+=(--depth "${2:-}"); shift 2 ;;
      --interactive|--hide-disabled|--hide-offscreen) inspect_options+=("$arg"); shift ;;
      *) fail "BLOCKED: unsupported Windows see option: $arg" 2 ;;
    esac
  done
  [[ -n "$app" && -n "$image_path" ]] || fail "Windows see requires --app and --path" 64
  _windows_scp_path "$image_path" >/dev/null || return $?
  response=$(_windows_bridge_call "$run_id" "$timeout" see "$app" "title=$window_title" "$image_path" "${inspect_options[@]}") \
    || fail "BLOCKED: WinApp could not observe one exact visible window" 2
  observation=$("$MACLAB_JQ_BIN" -cse --arg path "$image_path" --arg title "$window_title" '
    select(length == 1) | .[0] | select(.success == true and .exitCode == 0) | .output |
    (.inspect | fromjson) as $tree | (.screenshot | fromjson) as $image |
    select((.hwnd | test("^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$")) and
      (.title | type == "string" and length > 0) and ($title == "" or .title == $title) and
      ($tree.windows | type == "array" and length == 1) and
      ($tree.windows[0].hwnd | tostring) == .hwnd and $tree.windows[0].title == .title and
      ($image.hwnd | tostring) == .hwnd and $image.windowTitle == .title and
      ($image.filePath // $image.path) == $path and
      ([$image.width, $image.height] | all(type == "number" and . > 0))) |
    $tree + {screenshot:$image}
  ' <<< "$response") || fail "BLOCKED: inconsistent window or screenshot evidence" 2
  normalized=$(_windows_normalize_winapp "$run_id" see true <<< "$observation") \
    || fail "BLOCKED: WinApp inspect JSON could not be normalized" 2
  _windows_persist_exact_window "$run_id" see "$app" <<< "$observation" || return 2
  print -r -- "$normalized"
}

# A single bridge request is capped at 60 seconds. For longer caller-supplied
# waits, keep the launch separate and repeat only read-only PID queries.
_windows_wait_for_launch_window() {
  local run_id=$1 timeout=$2 launch=$3 result=$4 pid deadline budget reply windows count code
  pid=$("$MACLAB_JQ_BIN" -er '.data.processId' <<< "$launch") || return 1
  deadline=$(( SECONDS + timeout ))
  while (( SECONDS + 5 < deadline )); do
    budget=$(( deadline - SECONDS - 5 ))
    (( budget <= 30 )) || budget=30
    reply=$(_windows_bridge_call "$run_id" "$budget" winapp list-windows -a "$pid" --json)
    code=$?
    count=0
    if (( code == 0 )); then
      windows=$("$MACLAB_JQ_BIN" -cse --argjson launch "$launch" '
        select(length == 1) | .[0] |
        select(.success == true and .exitCode == 0 and
          .session.sessionId == $launch.session.sessionId and
          .session.sessionId == .session.activeConsoleSessionId) | .output
      ' <<< "$reply" | _windows_unwrap_winapp_output) || return 1
      count=$("$MACLAB_JQ_BIN" -er 'select(type == "array") | length' <<< "$windows") || return 1
    fi
    "$MACLAB_JQ_BIN" -cn --argjson pid "$pid" --argjson budget "$budget" --argjson code "$code" --argjson count "$count" '
      {process_id:$pid,timeout_seconds:$budget,bridge_status:$code,window_count:$count}
    ' >> "$result/windows-launch-probes.jsonl" || return 1
    (( count == 0 )) || {
      "$MACLAB_JQ_BIN" -ce --argjson launch "$launch" '
        select(length == 1) | .[0] as $w |
        select($w.processId == $launch.data.processId and
          ($w.hwnd | tostring | test("^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$")) and
          ($w.title | type == "string" and length > 0)) |
        $launch | .data.hwnd = ($w.hwnd | tostring) | .data.windowTitle = $w.title
      ' <<< "$windows"
      return
    }
    /bin/sleep 1
  done
  return 1
}

_windows_ui_launch() {
  local run_id=$1 timeout=$2 executable=$3 action=exec wait_for_window=false option response code result launch
  shift 3
  [[ -n "$executable" ]] || fail "Windows app launch requires INSTALLED_APP" 64
  for option in "$@"; do
    case "$option" in
      --wait-until-ready) wait_for_window=true ;;
      --json) ;;
      *) fail "BLOCKED: unsupported Windows app launch option: $option" 2 ;;
    esac
  done
  [[ "$timeout" == <1-999> ]] || fail "invalid UI timeout: $timeout" 64
  if [[ "$wait_for_window" == true ]]; then
    result=$(state_get "$run_id" result_dir) || return 2
    (( timeout > 60 )) || action=launch
  fi
  response=$(_windows_bridge_call "$run_id" "$timeout" "$action" "$executable")
  code=$?
  if [[ "$action" == launch ]]; then
    # Retain only numeric probe metadata, including when window selection
    # failed. Titles and accessibility data never belong in the probe log.
    "$MACLAB_JQ_BIN" -c '
      .output | .processId as $pid | .probes[]? |
      {process_id:$pid,timeout_seconds,bridge_status,window_count} |
      select(all(.[]; type == "number"))' <<< "$response" >> "$result/windows-launch-probes.jsonl" \
      || fail "BLOCKED: invalid Windows launch diagnostics" 2
  fi
  (( code == 0 )) || fail "BLOCKED: interactive Windows application launch failed" 2
  launch=$("$MACLAB_JQ_BIN" -cse --arg action "$action" --arg executable "$executable" '
    select(length == 1) | .[0] |
    select(.success == true and .exitCode == 0 and .output.filePath == $executable and
      ([.output.processId, .session.sessionId] | all(type == "number" and . > 0 and . == floor)) and
      .session.sessionId == .session.activeConsoleSessionId) |
    if $action == "launch" then
      .output.window as $w | .output.probes[-1] as $last |
      select($last.bridge_status == 0 and $last.window_count == 1 and
        $w.processId == .output.processId and
        ($w.hwnd | tostring | test("^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$")) and
        ($w.title | type == "string" and length > 0)) |
      .output |= {processId,filePath,hwnd:($w.hwnd | tostring),windowTitle:$w.title}
    else . end |
    {success:true,platform:"windows",command:"launch",data:.output,session:.session}
  ' <<< "$response") || fail "BLOCKED: Windows application launch or exact window was not proven" 2
  if [[ "$wait_for_window" == true ]]; then
    if [[ "$action" == exec ]]; then
      launch=$(_windows_wait_for_launch_window "$run_id" "$timeout" "$launch" "$result") \
        || fail "BLOCKED: launched Windows application did not expose one exact window" 2
    fi
    state_set "$run_id" '
      .windows_hwnd = $launch.data.hwnd | .windows_window_title = $launch.data.windowTitle
      | .windows_app = ($launch.data.processId | tostring)' --argjson launch "$launch"
  fi
  print -r -- "$launch"
}

platform_ui() {
  local run_id=$1 timeout=$2 command public_command raw bridge_status output normalized
  shift 2
  (( $# > 0 )) || fail "Windows UI command is required" 64
  if [[ "$1" == see ]]; then
    shift
    _windows_ui_see "$run_id" "$timeout" "$@"
    return
  fi
  if [[ "$1" == app && ${2:-} == launch ]]; then
    _windows_ui_launch "$run_id" "$timeout" "${3:-}" "${@:4}"
    return
  fi
  command=$1
  public_command=$command
  shift
  case "$command" in
    status|inspect|search|get-property|get-value|get-text|screenshot|invoke|click|set-value|focus|scroll|scroll-into-view|wait-for|list-windows|get-focused|send-keys) ;;
    type)
      (( $# > 0 )) || fail "Windows type requires text" 64
      command=send-keys
      set -- "$1" --verbatim "${@:2}"
      ;;
    *) fail "BLOCKED: unsupported WinApp UI command: $command" 2 ;;
  esac
  local state_file persisted_hwnd token target_value
  local -i token_index
  local saw_window=false
  state_file=$(require_state "$run_id") || return $?
  persisted_hwnd=$("$MACLAB_JQ_BIN" -r '.windows_hwnd // ""' "$state_file") || return 2
  if [[ -n "$persisted_hwnd" ]]; then
    [[ "$persisted_hwnd" =~ '^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$' ]] \
      || fail "BLOCKED: persisted Windows HWND is invalid" 2
  fi
  if [[ -n "$persisted_hwnd" && "$command" != status && "$command" != list-windows ]]; then
    for (( token_index = 1; token_index <= $#; token_index++ )); do
      token=${@[$token_index]}
      case "$token" in
        -a|--app)
          fail "BLOCKED: post-see Windows UI commands must use the persisted exact HWND, not an app target" 2
          ;;
        -w|--window)
          (( token_index < $# )) || fail "BLOCKED: Windows window target requires a value" 2
          target_value=${@[$(( token_index + 1 ))]}
          [[ "$target_value" == "$persisted_hwnd" ]] \
            || fail "BLOCKED: Windows UI target does not match the persisted exact HWND" 2
          [[ "$saw_window" == false ]] || fail "BLOCKED: duplicate Windows window target" 2
          saw_window=true
          ;;
      esac
    done
    [[ "$saw_window" == true ]] || set -- "$@" -w "$persisted_hwnd"
  fi
  local -a args
  args=("$command" "$@")
  [[ " ${args[*]} " == *' --json '* ]] || args+=(--json)
  raw=$(_windows_bridge_call "$run_id" "$timeout" winapp "${args[@]}" 2>/dev/null)
  bridge_status=$?
  [[ -n "$raw" ]] || fail "BLOCKED: interactive WinApp bridge returned no JSON" 2
  output=$("$MACLAB_JQ_BIN" -cs '
    if length != 1 or (.[0] | type) != "object" then error("invalid bridge response") else .[0] end |
    if .output != null then .output elif .error != null then {error:.error} else {} end
  ' <<< "$raw") || fail "BLOCKED: interactive WinApp bridge returned invalid JSON" 2
  if (( bridge_status == 0 )); then
    output=$(_windows_unwrap_winapp_output <<< "$output") \
      || fail "BLOCKED: WinApp returned an inconsistent value wrapper" 2
    normalized=$(_windows_normalize_winapp "$run_id" "$public_command" true <<< "$output") \
      || fail "BLOCKED: WinApp JSON could not be normalized" 2
    case "$public_command" in
      inspect|list-windows) _windows_persist_exact_window "$run_id" "$public_command" <<< "$output" || return 2 ;;
    esac
    print -r -- "$normalized"
    return 0
  fi
  print -r -- "$output" | _windows_normalize_winapp "$run_id" "$public_command" false
  return 1
}

platform_install() {
  local run_id=$1 artifact=$2 app_name=${3:-} extension result remote_dir remote_path output code installed architecture kind
  local remote_install_log="" local_install_log=""
  local -a installer_args
  artifact=${artifact:A}
  [[ -f "$artifact" && ! -L "$artifact" ]] || fail "BLOCKED: Windows artifact must be a regular non-symlink file" 2
  extension=${artifact:e:l}
  case "$extension" in
    exe)
      [[ "$app_name" =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' ]] \
        || fail "BLOCKED: portable Windows EXE requires --app-name with a safe executable basename" 2
      ;;
    msi)
      [[ -z "$app_name" || "$app_name" =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' ]] \
        || fail "BLOCKED: Windows --app-name must be a safe executable basename when supplied" 2
      ;;
    msix|appx|zip) fail "BLOCKED: .$extension artifacts are not supported by the deterministic Windows installer" 2 ;;
    *) fail "BLOCKED: unsupported Windows artifact type: ${artifact:t}" 2 ;;
  esac
  result=$(state_get "$run_id" result_dir)
  remote_dir='C:\ProgramData\maclab\runs\'"$run_id"'\staging'
  remote_path="$remote_dir\artifact.$extension"
  state_set "$run_id" '.install_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  /usr/bin/shasum -a 256 "$artifact" > "$result/install/artifact.sha256" || fail "BLOCKED: could not hash the Windows artifact" 2
  # Prove creation in the same PowerShell session, before submitting SCP.
  remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command '
    [void](New-Item -ItemType Directory -Path $args[0] -Force -ErrorAction Stop)
    if (-not (Test-Path -LiteralPath $args[0] -PathType Container)) { exit 1 }
  ' "$remote_dir" || fail "BLOCKED: could not prepare Windows artifact staging" 2
  platform_push "$run_id" "$artifact" "$remote_path" \
    || fail "BLOCKED: could not transfer Windows artifact" 2
  runner_verify_artifact "$run_id" "$result" "$remote_path" || return 2
  local installer
  installer=$(_windows_guest_helper_path "$run_id" install-artifact.ps1 "$MACLAB_WINDOWS_INSTALLER") \
    || fail "BLOCKED: the Windows installer helper path could not be resolved" 2
  installer_args=(-File "$installer" -RunId "$run_id" -Artifact "$remote_path")
  [[ -z "$app_name" ]] || installer_args+=(-AppName "$app_name")
  output=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    "${installer_args[@]}" 2>&1)
  code=$?
  # Capture the original CRLF transcript, then emit the validated fields once.
  print -r -- "$output" > "$result/install/install.txt" || fail "BLOCKED: cannot retain Windows install evidence" 2
  # The verbose Windows Installer log is the evidence that separates "the
  # payload landed somewhere unexpected" from "components were skipped", so it
  # must be retained on the failure path too, before this function exits. Its
  # guest path mirrors the deterministic run directory the installer derives.
  if [[ "$extension" == msi ]]; then
    remote_install_log='C:\ProgramData\maclab\runs\'"$run_id"'\install\msiexec.log'
    local_install_log="$result/install/msiexec.log"
    platform_pull "$run_id" "$remote_install_log" "$local_install_log" >/dev/null 2>&1 || true
  fi
  (( code == 0 )) || fail "$output" "$code"
  # Carriage returns stripped first. The guest helper is PowerShell, so every
  # line it prints ends CRLF, and sed strips only the newline — leaving
  # "arm64\r", which matches neither arm64 nor x64, so a correct install was
  # rejected as a non-deterministic one. The launch path carried a trailing
  # carriage return for the same reason and would have been wrong even had the
  # architecture check passed. Everything else that reads guest output parses
  # JSON, where jq treats the carriage return as whitespace; this is the one
  # line-oriented parser, which is why it is the one that broke.
  local install_lines
  install_lines=$(print -r -- "$output" | /usr/bin/tr -d '\r')
  installed=$(print -r -- "$install_lines" | /usr/bin/sed -n 's/^INSTALLED_APP=//p')
  architecture=$(print -r -- "$install_lines" | /usr/bin/sed -n 's/^ARTIFACT_ARCHITECTURE=//p')
  kind=$(print -r -- "$install_lines" | /usr/bin/sed -n 's/^ARTIFACT_TYPE=//p')
  [[ -n "$installed" && "$installed" != *$'\n'* && ( "$architecture" == arm64 || "$architecture" == x64 ) ]] \
    || fail "BLOCKED: Windows installer did not return a deterministic executable and architecture" 2
  state_set "$run_id" '
    .artifact = $artifact | .installed_app = $installed | .artifact_type = $kind
    | .artifact_architecture = $architecture | .x64_emulated_smoke = ($architecture == "x64" and (.architecture // "arm64") != "x86_64")
    | .installed_at = $installed_at
  ' --arg artifact "$artifact" --arg installed "$installed" --arg kind "$kind" \
    --arg architecture "$architecture" --arg installed_at "$(date -u +%FT%TZ)"
  add_timeline_entry "$run_id" "Artifact installed" "Installed the supplied Windows artifact with a deterministic launch path and validated ARM64/x64 architecture." PASS
  print -r -- "$install_lines" | /usr/bin/grep -E '^(INSTALLED_APP|ARTIFACT_TYPE|ARTIFACT_ARCHITECTURE|X64_EMULATED_SMOKE)='
}

_windows_purge_sensitive_evidence() {
  local result=$1
  # The verbose Windows Installer log records package property values and the
  # full installed file inventory, so it belongs with the other Windows
  # evidence a secret-bearing run must not retain.
  /bin/rm -f "$result/logs/windows-application-events.json" "$result/logs/windows-error-reporting.json" \
    "$result/logs/windows-application-events.stderr.log" "$result/logs/windows-error-reporting.stderr.log" \
    "$result/logs/app-events.json" "$result/logs/process-command-lines.json" \
    "$result/install/msiexec.log"
  /bin/rm -rf "$result/crashes"
}

platform_secret_type() {
  local run_id=$1 app=$2 automation_id=$3 result hwnd title response transport_status
  result=$(state_get "$run_id" result_dir)
  _windows_purge_sensitive_evidence "$result"
  hwnd=$("$MACLAB_JQ_BIN" -r '.windows_hwnd // 0' "$(require_state "$run_id")")
  title=$("$MACLAB_JQ_BIN" -r '.windows_window_title // ""' "$(require_state "$run_id")")
  [[ "$hwnd" =~ '^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$' && -n "$title" && "$title" == "$SECRET_WINDOW_TITLE" ]] || return 10
  [[ "$automation_id" =~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$' ]] || return 10
  _windows_bridge_call "$run_id" 15 secret-type "$app" "$title" "$automation_id" "$hwnd" >/dev/null
  transport_status=$?
  _windows_purge_sensitive_evidence "$result"
  return $transport_status
}

platform_secret_clear() {
  local run_id=$1 app=$2 automation_id=$3 hwnd title
  hwnd=$("$MACLAB_JQ_BIN" -r '.windows_hwnd // 0' "$(require_state "$run_id")")
  title=$("$MACLAB_JQ_BIN" -r '.windows_window_title // ""' "$(require_state "$run_id")")
  [[ "$hwnd" =~ '^(0x[0-9A-Fa-f]+|[1-9][0-9]*)$' && -n "$title" && "$title" == "$SECRET_WINDOW_TITLE" ]] || return 11
  [[ "$automation_id" =~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$' ]] || return 11
  _windows_bridge_call "$run_id" 15 secret-clear "$app" "$title" "$automation_id" "$hwnd" </dev/null >/dev/null
}

platform_collect() {
  local run_id=$1 result=$2 secret_bearing=$3 health
  mkdir -p "$result/logs"
  collect_log "$run_id" "$result/logs/windows-version.json" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
    'Get-CimInstance Win32_OperatingSystem|Select-Object Caption,Version,BuildNumber,LastBootUpTime|ConvertTo-Json -Compress'
  collect_log "$run_id" "$result/logs/processes.json" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
    'ConvertTo-Json -InputObject @(Get-Process | Select-Object Name,Id,SessionId,Path) -Compress'
  collect_log "$run_id" "$result/logs/listening-ports.txt" 'C:\Windows\System32\netstat.exe' -ano
  health=$(_windows_bridge_health "$run_id" 15 2>/dev/null || true)
  [[ -z "$health" ]] || print -r -- "$health" > "$result/logs/interactive-bridge.json"
  wait
  if [[ "$secret_bearing" == true ]]; then
    _windows_purge_sensitive_evidence "$result"
    print -r -- "Windows event logs, WER/crash artifacts, application logs, process command lines, and the verbose Windows Installer log were omitted because this run entered a Keychain credential." \
      > "$result/logs/sensitive-evidence-skipped.txt"
  else
    mkdir -p "$result/crashes"
    collect_log "$run_id" "$result/logs/windows-application-events.json" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
      'ConvertTo-Json -InputObject @(Get-WinEvent -FilterHashtable @{LogName="Application";StartTime=(Get-Date).AddHours(-1)} -MaxEvents 500 | Select-Object TimeCreated,Id,LevelDisplayName,ProviderName,Message) -Compress -Depth 3'
    collect_log "$run_id" "$result/logs/windows-error-reporting.json" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
      'ConvertTo-Json -InputObject @(Get-ChildItem "$env:ProgramData\Microsoft\Windows\WER" -File -Recurse -ErrorAction SilentlyContinue | Select-Object FullName,Length,LastWriteTime) -Compress'
    wait
  fi
  state_set "$run_id" '.collected_at = $collected' --arg collected "$(date -u +%FT%TZ)"
  if [[ "$secret_bearing" == true ]]; then
    add_timeline_entry "$run_id" "Safe diagnostics collected" "Collected Windows version, process, network, and bridge health evidence; event logs, WER, crashes, application logs, and the verbose installer log were omitted." PASS
  else
    add_timeline_entry "$run_id" "Diagnostics collected" "Collected Windows version, process, network, bridge health, Application event, and WER metadata evidence." PASS
  fi
  print -r -- "$result"
}

platform_template_prepare() {
  local replace=${1:-false}
  local -a args
  args=(prepare --platform windows)
  [[ "$replace" == true ]] && args+=(--replace)
  exec "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh" "${args[@]}"
}

platform_template_verify() {
  local replace=${1:-false} refresh=${2:-false}
  local -a args
  args=(verify --platform windows)
  [[ "$replace" == true ]] && args+=(--replace)
  [[ "$refresh" == true ]] && args+=(--refresh)
  exec "$MACLAB_HOME/libexec/template/windows/bootstrap-template.zsh" "${args[@]}"
}

platform_stop_and_delete() {
  local run_id=$1 keep=${2:-false} file result log vmx clone_dir vmrun ip deadline inventory_status
  vmx=$(_windows_recorded_vmx "$run_id" true) || return $?
  file=$(require_state "$run_id") || return $?
  result=$("$MACLAB_JQ_BIN" -r '.result_dir // ""' "$file") || return 2
  [[ -n "$result" && -d "$result" ]] || { _windows_blocked "run has no valid result directory for cleanup evidence"; return $?; }
  log="$result/cleanup.log"
  clone_dir=$(_windows_clone_dir "$run_id") || return $?
  vmrun=$(_windows_vmrun_bin) || return $?
  if [[ ! -e "$vmx" && ! -L "$vmx" && ! -e "$clone_dir" && ! -L "$clone_dir" ]]; then
    [[ -z $(windows_fusion_vmx_processes "$vmx") ]] || {
      _windows_blocked "the exact Windows VM process still exists although its disk path is absent"
      return $?
    }
    _windows_vmx_is_running "$vmrun" "$vmx" "$log"
    inventory_status=$?
    case "$inventory_status" in
      1) return 0 ;;
      0) _windows_blocked "Fusion still reports the exact Windows VMX running although its disk path is absent"; return $? ;;
      *) _windows_blocked "Fusion could not be queried to prove the exact Windows VMX is not running"; return $? ;;
    esac
  fi
  [[ -f "$vmx" && ! -L "$vmx" ]] || {
    _windows_blocked "the Windows clone still exists but its recorded VMX cannot be safely addressed"
    return $?
  }
  ip=$("$MACLAB_JQ_BIN" -r '.ip // ""' "$file") || return 2
  if [[ -n "$ip" && -n $(windows_fusion_vmx_processes "$vmx") ]]; then
    remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive \
      -Command 'Stop-Computer -Force' >/dev/null 2>&1 || true
    deadline=$(( SECONDS + 30 ))
    while [[ -n $(windows_fusion_vmx_processes "$vmx") && SECONDS -lt deadline ]]; do
      /bin/sleep 1
    done
  fi
  _windows_stop_vmx "$vmrun" "$vmx" "$log" || {
    _windows_blocked "VMware Fusion failed to stop the recorded Windows VM"
    return $?
  }
  if [[ "$keep" == true ]]; then
    [[ $(windows_fusion_power_state "$vmx" 2>> "$log") == off ]] \
      || { _windows_blocked "could not verify that the retained Windows VM is stopped"; return $?; }
    return 0
  fi
  [[ -d "$clone_dir" && ! -L "$clone_dir" ]] || {
    _windows_blocked "the recorded Windows clone directory is not safe to delete"
    return $?
  }
  windows_fusion_close_window "$vmx" >> "$log" 2>&1 || true
  /bin/rm -rf -- "$clone_dir"
  [[ -z $(windows_fusion_vmx_processes "$vmx") ]] || {
    _windows_blocked "the exact Windows VM process remains after deletion"
    return $?
  }
  _windows_vmx_is_running "$vmrun" "$vmx" "$log"
  inventory_status=$?
  case "$inventory_status" in
    1) ;;
    0) _windows_blocked "Fusion still reports the exact Windows VMX running after disk deletion"; return $? ;;
    *) _windows_blocked "Fusion could not be queried after disk deletion; deletion cannot be proven"; return $? ;;
  esac
  [[ ! -e "$vmx" && ! -L "$vmx" && ! -e "$clone_dir" && ! -L "$clone_dir" ]] || {
    _windows_blocked "the recorded Windows VMX or clone directory still exists after deletion"
    return $?
  }
  return 0
}
