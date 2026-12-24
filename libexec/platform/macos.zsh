#!/bin/zsh

# macOS platform operations. This file is sourced by bin/exuvia after the
# platform has been selected from command arguments or persisted run state.

platform_has_vm() {
  local name=$1 binary listing candidate
  binary=$(tart_bin) || return 2
  listing=$("$binary" list --source local --quiet 2>/dev/null) || return 2
  while IFS= read -r candidate; do
    [[ "$candidate" == "$name" ]] && return 0
  done <<< "$listing"
  return 1
}

platform_vm_is_running() {
  local name=$1 binary listing
  binary=$(tart_bin) || return 2
  listing=$("$binary" list --source local --format json 2>/dev/null) || return 2
  print -r -- "$listing" | "$MACLAB_JQ_BIN" -e --arg name "$name" \
    'any(.[]; .Name == $name and .Running == true)' >/dev/null 2>&1
  local query_status=$?
  (( query_status == 0 )) && return 0
  (( query_status == 1 )) && return 1
  return 2
}

platform_doctor() {
  local run_id=${1:-} host_only=${2:-false}
  [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "BLOCKED: Exuvia requires Apple Silicon macOS" 2
  need_command "$MACLAB_JQ_BIN"
  need_command "$MACLAB_SSH_BIN"
  need_command "$MACLAB_SCP_BIN"
  need_command "$MACLAB_SECURITY_BIN"
  need_command /usr/bin/perl
  need_command codex
  local codex_version binary tart_version
  codex_version=$(codex --version | /usr/bin/awk '{print $NF}')
  version_ge "$codex_version" "$MACLAB_MIN_CODEX_VERSION" || fail "BLOCKED: Codex $MACLAB_MIN_CODEX_VERSION or newer is required" 2
  binary=$(tart_bin) || return $?
  tart_version=$("$binary" --version)
  [[ "$tart_version" == "$MACLAB_TART_VERSION" ]] || fail "BLOCKED: Tart $MACLAB_TART_VERSION is pinned; found $tart_version" 2
  [[ -f "$MACLAB_SSH_KEY" && -f "$MACLAB_SSH_KEY.pub" ]] || fail "BLOCKED: dedicated SSH key is missing; run bin/bootstrap-host" 2
  [[ -f "$MACLAB_HOME/skills/exuvia/SKILL.md" ]] || fail "BLOCKED: checkout is missing skills/exuvia/SKILL.md" 2
  if [[ "$host_only" == false ]]; then
    tart_has_vm "$MACLAB_TEMPLATE_NAME" || fail "BLOCKED: template $MACLAB_TEMPLATE_NAME is missing; see docs/template-setup.md" 2
    local manifest="$MACLAB_STATE_DIR/template-manifest.json"
    [[ -f "$manifest" ]] || fail "BLOCKED: template has not passed the live vision proof; run bin/exuvia template verify" 2
    "$MACLAB_JQ_BIN" -e \
      --arg template "$MACLAB_TEMPLATE_NAME" \
      --arg tart "$MACLAB_TART_VERSION" \
      --arg peekaboo "$MACLAB_PEEKABOO_VERSION" \
      '.template == $template and .tart_version == $tart and .peekaboo_version == $peekaboo and .vision_proof == "passed"' \
      "$manifest" >/dev/null || fail "BLOCKED: template verification manifest is stale or invalid" 2
  fi
  print -r -- "PASS: host prerequisites"
  print -r -- "CODEX_VERSION=$codex_version"
  print -r -- "TART_VERSION=$tart_version"
  [[ "$host_only" == false ]] && print -r -- "TEMPLATE=$MACLAB_TEMPLATE_NAME"
  return 0
}

platform_up() {
  local run_id=$1 vm label result binary exists_status ip deadline
  local -a reply
  recorded_tart_identity "$run_id" macos start || return 2
  platform_doctor "$run_id" false >/dev/null
  acquire_lock "$run_id" macos
  # A second controller may have finished the same run during doctor.
  recorded_tart_identity "$run_id" macos start || { release_lock "$run_id" macos; return 2; }
  vm=$reply[1] label=$reply[2] result=$reply[3]
  binary=$(tart_bin)
  platform_has_vm "$vm"
  exists_status=$?
  case "$exists_status" in
    0) release_lock "$run_id" macos; fail "BLOCKED: recorded macOS VM destination already exists; cleanup must be explicit" 2 ;;
    1) ;;
    *) release_lock "$run_id" macos; fail "BLOCKED: Tart inventory could not prove the macOS VM destination absent" 2 ;;
  esac

  if ! "$binary" clone "$MACLAB_TEMPLATE_NAME" "$vm" >> "$result/tart.clone.log" 2>&1; then
    rollback_up "$run_id" "Tart could not clone $MACLAB_TEMPLATE_NAME"
  fi
  "$binary" set "$vm" --random-mac >> "$result/tart.clone.log" 2>&1 || rollback_up "$run_id" "failed to randomize VM MAC address"
  state_set "$run_id" '.status = "starting" | .vm_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  if ! "$MACLAB_LAUNCHCTL_BIN" submit -l "$label" -o "$result/tart.stdout.log" -e "$result/tart.stderr.log" -- \
    "$binary" run --no-graphics --no-audio --no-clipboard "$vm"; then
    rollback_up "$run_id" "launchctl could not start Tart"
  fi
  "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$label" >/dev/null 2>&1 || true
  ip=$("$binary" ip "$vm" --wait "$MACLAB_VM_TIMEOUT_SECONDS" 2>> "$result/tart.stderr.log" || true)
  [[ -n "$ip" ]] || rollback_up "$run_id" "VM did not receive an IP within ${MACLAB_VM_TIMEOUT_SECONDS} seconds"
  state_set "$run_id" '.ip = $ip' --arg ip "$ip"

  wait_for_guest_ssh "$run_id" "$result" \
    || rollback_up "$run_id" "SSH did not become ready within ${MACLAB_SSH_TIMEOUT_SECONDS} seconds (see ssh-last-error.txt)"
  local bridge_json permissions_json
  deadline=$(( SECONDS + MACLAB_BRIDGE_TIMEOUT_SECONDS ))
  while true; do
    bridge_json=$(remote_exec "$run_id" /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$MACLAB_REMOTE_BRIDGE" "$MACLAB_REMOTE_PEEKABOO" bridge status --json 2>/dev/null || true)
    print -r -- "$bridge_json" > "$result/peekaboo-bridge-ready.json"
    if print -r -- "$bridge_json" | "$MACLAB_JQ_BIN" -e '.data.selected.source == "remote" and .data.selected.handshake.hostKind == "gui"' >/dev/null 2>&1; then
      break
    fi
    (( SECONDS < deadline )) || rollback_up "$run_id" "Peekaboo did not select the app-owned Bridge within ${MACLAB_BRIDGE_TIMEOUT_SECONDS} seconds"
    /bin/sleep 2
  done
  deadline=$(( SECONDS + MACLAB_BRIDGE_TIMEOUT_SECONDS ))
  while true; do
    permissions_json=$(remote_exec "$run_id" /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$MACLAB_REMOTE_BRIDGE" "$MACLAB_REMOTE_PEEKABOO" permissions status --json 2>/dev/null || true)
    print -r -- "$permissions_json" > "$result/peekaboo-permissions-ready.json"
    if print -r -- "$permissions_json" | "$MACLAB_JQ_BIN" -e '.data.permissions | length >= 3 and all(.isGranted == true)' >/dev/null 2>&1; then
      break
    fi
    (( SECONDS < deadline )) || rollback_up "$run_id" "Peekaboo permissions were not all available within ${MACLAB_BRIDGE_TIMEOUT_SECONDS} seconds"
    /bin/sleep 2
  done
  # Read the architecture and complete sw_vers evidence over one connection.
  local ready guest_version architecture
  ready=$(date -u +%FT%TZ)
  remote_exec "$run_id" /bin/sh -c '/usr/bin/uname -m 2>/dev/null || echo unknown; /usr/bin/sw_vers' \
    2>"$result/guest-sw-vers.stderr.log" | {
    IFS= read -r architecture
    /bin/cat > "$result/guest-sw-vers.txt"
  } || true
  guest_version=$(/usr/bin/awk '$1 == "ProductVersion:" {print $2; exit}' "$result/guest-sw-vers.txt")
  state_set "$run_id" '.status = "running" | .ready_at = $ready | .guest_version = $version | .architecture = $architecture' \
    --arg ready "$ready" --arg version "${guest_version:-unknown}" --arg architecture "${architecture:-unknown}"
  add_timeline_entry "$run_id" "Tahoe VM ready" "The fresh clone booted and passed SSH, Peekaboo Bridge, and permission checks." PASS
  print -r -- "RUN_ID=$run_id"
  print -r -- "VM_NAME=$vm"
  print -r -- "IP=$ip"
  print -r -- "RESULT_DIR=$result"
}

platform_ui() {
  local run_id=$1 timeout=$2
  shift 2
  local -a ui_args transport
  ui_args=("$@")
  # The pinned CLI defaults observation to a local snapshot store unless the
  # bridge is explicit. Actions must resolve the same GUI-owned snapshots.
  if [[ " ${ui_args[*]} " != *' --bridge-socket '* ]]; then
    ui_args+=(--bridge-socket "$MACLAB_REMOTE_BRIDGE")
  fi
  # A GUI bridge click can return success while a late system dialog owns
  # keyboard focus. Never follow it by typing into that other application.
  local app="" title="" window="" response i
  if [[ "$1" == (click|type|scroll) && ${ui_args[(Ie)--foreground]} -gt 0 && ${ui_args[(Ie)--no-auto-focus]} -gt 0 ]]; then
    for (( i = 2; i < ${#ui_args}; i++ )); do
      case "$ui_args[$i]" in
        --app) app=$ui_args[$(( i + 1 ))] ;;
        --window-title) title=$ui_args[$(( i + 1 ))] ;;
        --window-id) window=$ui_args[$(( i + 1 ))] ;;
      esac
    done
    if [[ -n "$app" && -n "$window" ]]; then
      macos_prepare_target "$run_id" "$app" "$title" "$window" "$1" >/dev/null
    fi
  fi
  transport=(remote_exec_timed "$run_id" "$timeout" /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$MACLAB_REMOTE_BRIDGE" "$MACLAB_REMOTE_PEEKABOO")
  if [[ "$1" == click && -n "$app" && -n "$window" && ${ui_args[(Ie)--json]} -gt 0 ]]; then
    response=$("${transport[@]}" "${ui_args[@]}") || {
      local code=$?
      [[ -z "$response" ]] || print -r -- "$response"
      return "$code"
    }
    "$MACLAB_JQ_BIN" -e --arg app "$app" --arg window "$window" '
      .success == true and .data.targetApp == $app and (.data.targetWindowId | tostring) == $window
    ' <<< "$response" >/dev/null || fail "BLOCKED: macOS click was not delivered to the requested app and window" 2
    print -r -- "$response"
  else
    "${transport[@]}" "${ui_args[@]}"
  fi
}

platform_install() {
  local run_id=$1 artifact=$2 app_name=${3:-}
  local result staged remote_name remote_path temp_dir="" output
  result=$(state_get "$run_id" result_dir)
  state_set "$run_id" '.install_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  staged=$artifact
  if [[ -d "$artifact" && "$artifact" == *.app ]]; then
    temp_dir=$(mktemp -d /tmp/maclab-app.XXXXXX)
    staged="$temp_dir/${artifact:t:r}.zip"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$artifact" "$staged" || fail "failed to package app bundle for transfer"
    [[ -n "$app_name" ]] || app_name=${artifact:t:r}
  elif [[ -d "$artifact" ]]; then
    fail "BLOCKED: only .app directories are supported" 2
  fi
  /usr/bin/shasum -a 256 "$staged" > "$result/install/artifact.sha256"
  remote_name=${staged:t}
  remote_path="/tmp/maclab-artifacts/$remote_name"
  if ! remote_exec "$run_id" /bin/mkdir -p /tmp/maclab-artifacts ||
    ! cmd_push --run-id "$run_id" "$staged" "$remote_path" ||
    ! cmd_push --run-id "$run_id" "$MACLAB_HOME/libexec/install-artifact.zsh" /tmp/maclab-install-artifact.zsh; then
    [[ -z "$temp_dir" ]] || /bin/rm -rf "$temp_dir"
    fail "BLOCKED: failed to stage the macOS artifact or installer" 2
  fi
  output=$(remote_exec "$run_id" /bin/zsh /tmp/maclab-install-artifact.zsh "$remote_path" "$app_name" 2>&1)
  local exit_code=$?
  print -r -- "$output" | /usr/bin/tee "$result/install/install.txt"
  [[ -n "$temp_dir" ]] && /bin/rm -rf "$temp_dir"
  (( exit_code == 0 )) || fail "$output" "$exit_code"
  # The guest installer runs file on CFBundleExecutable, including for ZIP/DMG.
  local mach architecture=""
  mach=$(print -r -- "$output" | /usr/bin/sed -n 's/^.*: Mach-O /Mach-O /p')
  if [[ "$mach" == *arm64* && "$mach" == *x86_64* ]]; then architecture=universal
  elif [[ "$mach" == *arm64* ]]; then architecture=arm64
  elif [[ "$mach" == *x86_64* ]]; then architecture=x86_64
  fi
  state_set "$run_id" '.artifact = $artifact | .artifact_architecture = $arch | .installed_at = $installed' \
    --arg artifact "$artifact" --arg arch "$architecture" --arg installed "$(date -u +%FT%TZ)"
  add_timeline_entry "$run_id" "Artifact installed" "Transferred and installed the supplied application artifact in the guest." PASS
}

platform_secret_type() {
  local run_id=$1 app=$2 element_id=$3
  platform_macos_push_secret_helper "$run_id"
  platform_macos_remote_secret_action "$run_id" type "$app" "$element_id"
}

platform_secret_clear() {
  local run_id=$1 app=$2 element_id=$3
  platform_macos_push_secret_helper "$run_id"
  platform_macos_remote_secret_action "$run_id" clear "$app" "$element_id"
}

platform_macos_push_secret_helper() {
  local run_id=$1
  cmd_push --run-id "$run_id" "$MACLAB_HOME/libexec/type-secret.zsh" /tmp/maclab-type-secret.zsh >/dev/null 2>&1 \
    || fail "BLOCKED: could not transfer the secret typing helper" 2
  remote_exec "$run_id" /bin/chmod 700 /tmp/maclab-type-secret.zsh >/dev/null 2>&1 \
    || fail "BLOCKED: could not prepare the secret typing helper" 2
}

platform_macos_remote_secret_action() {
  local run_id=$1 action=$2 app=$3 element_id=$4
  remote_exec "$run_id" /tmp/maclab-type-secret.zsh "$action" "$MACLAB_REMOTE_PEEKABOO" \
    "$MACLAB_REMOTE_BRIDGE" "$app" "$SECRET_SNAPSHOT_ID" "$element_id" "$SECRET_WINDOW_TITLE" "$SECRET_COORDS"
}

platform_collect() {
  local run_id=$1 result=$2 secret_bearing=$3 app=$4 bundle_id=$5
  state_set "$run_id" '.collect_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  mkdir -p "$result/logs"
  collect_log "$run_id" "$result/logs/sw-vers.txt" /usr/bin/sw_vers
  collect_log "$run_id" "$result/logs/processes.txt" /bin/ps auxww
  collect_log "$run_id" "$result/logs/listening-ports.txt" /usr/sbin/lsof -nP -iTCP -sTCP:LISTEN
  # Keep the two Peekaboo requests to the same GUI bridge in order.
  collect_log_sync "$run_id" "$result/logs/peekaboo-bridge.json" /usr/bin/env \
    "PEEKABOO_BRIDGE_SOCKET=$MACLAB_REMOTE_BRIDGE" "$MACLAB_REMOTE_PEEKABOO" bridge status --json
  collect_log_sync "$run_id" "$result/logs/peekaboo-permissions.json" /usr/bin/env \
    "PEEKABOO_BRIDGE_SOCKET=$MACLAB_REMOTE_BRIDGE" "$MACLAB_REMOTE_PEEKABOO" permissions status --all-sources --json
  wait
  if [[ "$secret_bearing" == true ]]; then
    print -r -- "Application unified logs and diagnostic-report archives were omitted because this run entered a Keychain credential." > "$result/logs/sensitive-evidence-skipped.txt"
  else
    mkdir -p "$result/crashes"
    collect_log "$run_id" "$result/logs/recent-crashes.txt" /usr/bin/find "/Users/$MACLAB_SSH_USER/Library/Logs/DiagnosticReports" -type f -mmin -30 -maxdepth 1 -print
    if [[ -n "$app" ]]; then
      collect_log "$run_id" "$result/logs/app-unified.log" /usr/bin/log show --last 20m --style compact --predicate "process == '$app'"
    elif [[ -n "$bundle_id" ]]; then
      collect_log "$run_id" "$result/logs/app-unified.log" /usr/bin/log show --last 20m --style compact --predicate "subsystem BEGINSWITH '$bundle_id'"
    fi
    if remote_exec "$run_id" /usr/bin/tar -czf /tmp/maclab-diagnostic-reports.tar.gz -C "/Users/$MACLAB_SSH_USER/Library/Logs/DiagnosticReports" . >/dev/null 2>&1; then
      cmd_pull --run-id "$run_id" /tmp/maclab-diagnostic-reports.tar.gz crashes/diagnostic-reports.tar.gz >/dev/null 2>&1 || true
    fi
    wait
  fi
  state_set "$run_id" '.collected_at = $collected' --arg collected "$(date -u +%FT%TZ)"
  if [[ "$secret_bearing" == true ]]; then
    add_timeline_entry "$run_id" "Safe diagnostics collected" "Collected lifecycle, process, network, guest-version, Bridge, and permission evidence; application logs and crash archives were omitted." PASS
  else
    add_timeline_entry "$run_id" "Diagnostics collected" "Collected guest version, process, network, permission, log, and crash evidence." PASS
  fi
  print -r -- "$result"
}

platform_template_prepare() {
  local replace=${1:-false}
  local -a args
  args=(prepare --platform macos)
  [[ "$replace" == true ]] && args+=(--replace)
  exec "$MACLAB_HOME/bin/bootstrap-template" "${args[@]}"
}

platform_template_verify() {
  local replace=${1:-false}
  local -a args
  args=(verify --platform macos)
  [[ "$replace" == true ]] && args+=(--replace)
  exec "$MACLAB_HOME/bin/bootstrap-template" "${args[@]}"
}

platform_stop_and_delete() {
  local run_id=$1 keep=${2:-false} vm label result binary
  local -a reply
  recorded_tart_identity "$run_id" macos cleanup || return 2
  vm=$reply[1] label=$reply[2] result=$reply[3]
  case "$vm" in
    "$MACLAB_TEMPLATE_NAME"|"$MACLAB_TEMPLATE_STAGING_NAME"|"$MACLAB_LINUX_TEMPLATE_NAME"|"$MACLAB_LINUX_TEMPLATE_STAGING_NAME"|\
    "$MACLAB_LINUX_X64_TEMPLATE_NAME"|"$MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME"|\
    "$MACLAB_TEMPLATE_NAME-backup-"*|"$MACLAB_LINUX_TEMPLATE_NAME-backup-"*|"$MACLAB_LINUX_X64_TEMPLATE_NAME-backup-"*|\
    "$MACLAB_LINUX_TEMPLATE_STAGING_NAME-interrupted-"*|"$MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME-interrupted-"*)
      print -u2 -r -- "refusing to clean up a legacy run identity that aliases pinned Tart template $vm"
      return 1
      ;;
  esac
  binary=$(tart_bin) || return $?

  if [[ -n "$vm" ]]; then
    [[ -n "$label" ]] && "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$label" >> "$result/cleanup.log" 2>&1 || true
    local grace=5
    [[ "$keep" != true ]] || grace=30
    "$binary" stop "$vm" --timeout "$grace" >> "$result/cleanup.log" 2>&1 || true
  fi
  [[ -n "$label" ]] && "$MACLAB_LAUNCHCTL_BIN" remove "$label" >> "$result/cleanup.log" 2>&1 || true
  if [[ "$keep" == true ]]; then
    platform_vm_is_running "$vm"
    local running_status=$?
    (( running_status == 1 )) || return 1
    return
  fi
  platform_has_vm "$vm"
  local exists_status=$?
  if (( exists_status == 0 )); then
    "$binary" delete "$vm" >> "$result/cleanup.log" 2>&1 || true
    platform_has_vm "$vm"
    exists_status=$?
  fi
  (( exists_status == 1 )) || return 1
  return
}
