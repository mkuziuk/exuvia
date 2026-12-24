#!/bin/zsh
# Loaded after the guest OS adapter. UI, installation, secrets, and collection
# continue to use that adapter; only host lifecycle and template work change.

platform_doctor() {
  local run_id=${1:-} host_only=${2:-false} platform host request response result
  if [[ -n "$run_id" ]]; then
    platform=$(run_platform "$run_id")
    host=$(state_get "$run_id" execution_host)
  else
    platform=$MACLAB_SELECTED_PLATFORM
    host=$(runner_target "$platform" | "$MACLAB_JQ_BIN" -r '.host')
  fi
  [[ -f "$MACLAB_SSH_KEY" && -f "$MACLAB_SSH_KEY.pub" ]] || fail 'BLOCKED: dedicated guest SSH key is missing' 2
  request=$("$MACLAB_JQ_BIN" -cn --arg platform "$platform" --arg hash "$(runner_fingerprint)" \
    --argjson host_only "$host_only" '{protocol:1,action:"doctor",payload_sha256:$hash}
    + (if $host_only then {} else {platform:$platform} end)')
  response=$(runner_call "$host" "$request") || return 2
  print -r -- "$response" | "$MACLAB_JQ_BIN" -e '.architecture == "x86_64" and .hypervisor == "kvm"' >/dev/null \
    || fail 'BLOCKED: runner platform proof is invalid' 2
  if [[ "$host_only" != true ]]; then
    local key_hash
    key_hash=$(print -rn -- "$(cat "$MACLAB_SSH_KEY.pub")" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')
    print -r -- "$response" | "$MACLAB_JQ_BIN" -e --arg key "$key_hash" --arg platform "$platform" \
      '.manifest.platform == $platform and .manifest.controller_public_key_sha256 == $key' >/dev/null \
      || fail 'BLOCKED: template does not authorize this controller guest key' 2
  fi
  if [[ -n "$run_id" && "$host_only" != true ]]; then
    result=$(state_get "$run_id" result_dir)
    print -r -- "$response" > "$result/runner-doctor.json"
    state_set "$run_id" '.runner_template_sha256 = $hash' \
      --arg hash "$(print -r -- "$response" | "$MACLAB_JQ_BIN" -r '.template_sha256')"
  fi
  print -r -- "PASS: $platform x64 prerequisites on $host"
}

platform_up() {
  local run_id=$1 platform result extra response ip deadline code info architecture
  [[ $(state_get "$run_id" status) == created && $(state_get "$run_id" identity_schema) == 2 ]] \
    || fail 'BLOCKED: only fresh schema-2 runs may start on KVM' 2
  platform=$(run_platform "$run_id")
  result=$(state_get "$run_id" result_dir)
  platform_doctor "$run_id" false || return 2
  acquire_lock "$run_id"
  state_set "$run_id" '.status = "starting" | .vm_start_at = $at' --arg at "$(date -u +%FT%TZ)"
  extra=$("$MACLAB_JQ_BIN" -cn --arg platform "$platform" --arg hash "$(runner_fingerprint)" \
    --arg template "$(state_get "$run_id" runner_template_sha256)" \
    --argjson lease "$(state_get "$run_id" runner_lease_seconds)" \
    '{platform:$platform,payload_sha256:$hash,template_sha256:$template,lease_seconds:$lease}')
  response=$(runner_run_call "$run_id" up "$extra") \
    || rollback_up "$run_id" 'remote VM creation was not confirmed'
  print -r -- "$response" > "$result/runner-created.json"
  deadline=$(( SECONDS + MACLAB_VM_TIMEOUT_SECONDS ))
  ip=""
  while (( SECONDS < deadline )); do
    response=$(runner_run_call "$run_id" state) || break
    ip=$(print -r -- "$response" | "$MACLAB_JQ_BIN" -r '.ip // ""')
    [[ "$ip" =~ '^192\.168\.153\.[0-9]{1,3}$' ]] && break
    /bin/sleep 2
  done
  [[ -n "$ip" && "$ip" =~ '^192\.168\.153\.[0-9]{1,3}$' ]] \
    || rollback_up "$run_id" 'no unique live DHCP lease for the recorded guest'
  state_set "$run_id" '.ip = $ip | .runner_lease_at = $now' --arg ip "$ip" --argjson now "$(date +%s)"
  wait_for_guest_ssh "$run_id" "$result" \
    || rollback_up "$run_id" 'guest key-only SSH did not become ready'
  if [[ "$platform" == linux ]]; then
    architecture=$(remote_exec "$run_id" /usr/bin/uname -m)
    [[ "$architecture" == x86_64 ]] || rollback_up "$run_id" 'guest architecture is not x86_64'
    linux_readiness "$run_id" || rollback_up "$run_id" 'Linux desktop, accessibility, input, or capture readiness failed'
    info=$(linux_guest_version "$result")
    state_set "$run_id" '.guest_session = "x11"'
  else
    architecture=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
      '[Console]::Write($env:PROCESSOR_ARCHITECTURE)')
    [[ "$architecture" == AMD64 ]] || rollback_up "$run_id" 'Windows guest architecture is not AMD64'
    _windows_ship_runtime_helpers "$run_id" "$result" || rollback_up "$run_id" 'Windows helper upload could not be proved'
    deadline=$(( SECONDS + MACLAB_SESSION_TIMEOUT_SECONDS ))
    while (( SECONDS < deadline )); do
      _windows_bridge_health "$run_id" > "$result/windows-bridge-ready.json" 2>/dev/null && break
      /bin/sleep 2
    done
    (( SECONDS < deadline )) || rollback_up "$run_id" 'Windows console bridge did not become ready'
    _windows_clone_ui_readiness "$run_id" "$result" || rollback_up "$run_id" 'Windows console input and screenshot proof failed'
    info=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
      '[Console]::Write((Get-CimInstance Win32_OperatingSystem).Caption)')
    local license
    license=$(remote_exec "$run_id" powershell.exe -NoLogo -NoProfile -NonInteractive -Command \
      '$items=@(Get-CimInstance SoftwareLicensingProduct | Where-Object { $_.ApplicationID -eq "55c92734-d682-4d71-983e-d6ec3f16059f" -and -not $_.LicenseIsAddon -and -not [string]::IsNullOrWhiteSpace($_.PartialProductKey) }); if ($items.Count -ne 1) { throw "Ambiguous Windows license" }; $items[0] | Select-Object LicenseStatus,GracePeriodRemaining,EvaluationEndDate | ConvertTo-Json -Compress') \
      || rollback_up "$run_id" 'Windows license status is unavailable'
    print -r -- "$license" > "$result/windows-license.json"
    print -r -- "$license" | "$MACLAB_JQ_BIN" -e \
      '.LicenseStatus == 1 or ((.LicenseStatus == 2 or .LicenseStatus == 3 or .LicenseStatus == 6) and .GracePeriodRemaining > 0)' >/dev/null \
      || rollback_up "$run_id" 'Windows evaluation is not activated or has expired'
  fi
  state_set "$run_id" '.status = "running" | .architecture = "x86_64" | .guest_version = $version | .ready_at = $at' \
    --arg version "$info" --arg at "$(date -u +%FT%TZ)"
  add_timeline_entry "$run_id" 'Remote x64 VM ready' 'The fresh KVM guest passed key-only SSH, desktop, accessibility, screenshot, and input checks.' PASS
  print -r -- "RUN_ID=$run_id"
  print -r -- "IP=$ip"
  print -r -- "RESULT_DIR=$result"
}

platform_stop_and_delete() {
  local run_id=$1 keep=${2:-false} response result
  response=$(runner_run_call "$run_id" down "{\"keep\":$keep}") || return 2
  result=$(state_get "$run_id" result_dir)
  print -r -- "$response" > "$result/runner-cleanup.json"
  if [[ "$keep" == true ]]; then
    print -r -- "$response" | "$MACLAB_JQ_BIN" -e '.status == "kept"' >/dev/null
  else
    print -r -- "$response" | "$MACLAB_JQ_BIN" -e '.status == "deleted" and
      .cleanup_proof.domain_absent == true and .cleanup_proof.qemu_absent == true and .cleanup_proof.disk_absent == true' >/dev/null
  fi
}

platform_template_prepare() {
  kvm_template prepare "$@"
}

platform_template_verify() {
  kvm_template verify "$@"
}

kvm_template() {
  local action=$1 replace=${2:-false} refresh=${3:-false} platform=$MACLAB_SELECTED_PLATFORM host request
  [[ "$refresh" != true ]] || fail 'BLOCKED: KVM templates require verification or explicit replacement, not Fusion refresh' 2
  host=$(runner_target "$platform" | "$MACLAB_JQ_BIN" -r '.host')
  request=$("$MACLAB_JQ_BIN" -cn --arg action "template-$action" --arg platform "$platform" \
    --arg hash "$(runner_fingerprint)" --arg key "$(cat "$MACLAB_SSH_KEY.pub")" --argjson replace "$replace" \
    '{protocol:1,action:$action,platform:$platform,payload_sha256:$hash,public_key:$key,replace:$replace}')
  runner_call "$host" "$request"
}
