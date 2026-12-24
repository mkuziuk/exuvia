#!/bin/zsh

# Ubuntu 24.04/ARM64 platform adapter. This file is sourced by bin/exuvia after
# shared state, SSH, lock, timeline, and transfer helpers have been defined.

typeset -gr MACLAB_LINUX_UI=${MACLAB_LINUX_UI:-/usr/local/bin/maclab-linux-ui}
typeset -gr MACLAB_LINUX_INSTALLER=${MACLAB_LINUX_INSTALLER:-/usr/local/libexec/maclab/install-artifact.sh}
typeset -gr MACLAB_LINUX_SECRET_HELPER=${MACLAB_LINUX_SECRET_HELPER:-/usr/local/libexec/maclab/type-secret.sh}

# Pick one immutable profile from new-run's recorded choice or an explicit
# template command. Both profiles share the Linux VM slot.
if [[ ${MACLAB_SELECTED_LINUX_X64:-false} == true ]]; then
  typeset -gr LINUX_TEMPLATE_KIND=linux-x64 LINUX_TEMPLATE_FLAG=' --linux-x64'
  typeset -gr LINUX_TEMPLATE_NAME=$MACLAB_LINUX_X64_TEMPLATE_NAME
  typeset -gr LINUX_TEMPLATE_STAGING_NAME=$MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME
  typeset -gra LINUX_RUNTIME_ARGS=(--rosetta=maclab-rosetta)
else
  typeset -gr LINUX_TEMPLATE_KIND=linux LINUX_TEMPLATE_FLAG=''
  typeset -gr LINUX_TEMPLATE_NAME=$MACLAB_LINUX_TEMPLATE_NAME
  typeset -gr LINUX_TEMPLATE_STAGING_NAME=$MACLAB_LINUX_TEMPLATE_STAGING_NAME
  typeset -gra LINUX_RUNTIME_ARGS=()
fi
typeset -gr LINUX_TEMPLATE_MANIFEST="${MACLAB_STATE_DIR:A}/template-manifest-$LINUX_TEMPLATE_KIND.json"

linux_env_prefix() {
  local uid=$1
  printf '%s\n' /usr/bin/env DISPLAY=:0 XAUTHORITY=/home/admin/.Xauthority \
    XDG_SESSION_TYPE=x11 XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
}

linux_tart_inventory() {
  local binary=$1 output
  output=$("$binary" list --source local --quiet 2>/dev/null) || return 2
  print -r -- "$output"
}

platform_has_vm() {
  local name=$1 binary inventory candidate
  binary=$(tart_bin) || return 2
  inventory=$(linux_tart_inventory "$binary") || return 2
  while IFS= read -r candidate; do
    [[ "$candidate" == "$name" ]] && return 0
  done <<< "$inventory"
  return 1
}

linux_vm_is_running() {
  local name=$1 binary inventory
  binary=$(tart_bin) || return 2
  inventory=$("$binary" list --source local --format json 2>/dev/null) || return 2
  print -r -- "$inventory" | "$MACLAB_JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 || return 2
  if print -r -- "$inventory" | "$MACLAB_JQ_BIN" -e --arg name "$name" \
    'any(.[]; .Name == $name and .Running == true)' >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

linux_verified_manifest() {
  local manifest=$1 template=$2 kind=$3
  "$MACLAB_JQ_BIN" -e \
    --arg template "$template" \
    --arg source "$MACLAB_UBUNTU_SOURCE" \
    --arg tart "$MACLAB_TART_VERSION" \
    --arg display "$MACLAB_LINUX_DISPLAY" \
    --arg profile "$kind" \
    '.template == $template and .source == $source and .tart_version == $tart
     and .display == $display and .architecture == "aarch64"
     and (if $profile == "linux-x64" then
            .translation == "rosetta" and .x64_proof == "passed" and
            (.fixture_sha256 | test("^[a-f0-9]{64}$"))
          else .translation == null end)
     and .session_type == "x11" and .ui_proof == "passed"' \
    "$manifest" >/dev/null
}

platform_doctor() {
  local run_id=${1:-} host_only=${2:-false}
  [[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "BLOCKED: Linux Exuvia requires Apple Silicon macOS" 2
  need_command "$MACLAB_JQ_BIN"
  need_command "$MACLAB_SSH_BIN"
  need_command "$MACLAB_SCP_BIN"
  need_command "$MACLAB_SECURITY_BIN"
  need_command /usr/bin/perl
  need_command codex
  [[ "$MACLAB_UBUNTU_SOURCE" =~ '^ghcr\.io/.+@sha256:[0-9a-f]{64}$' ]] \
    || fail "BLOCKED: MACLAB_UBUNTU_SOURCE must be an immutable OCI digest" 2
  local binary tart_version
  local codex_version
  codex_version=$(codex --version | /usr/bin/awk '{print $NF}')
  version_ge "$codex_version" "$MACLAB_MIN_CODEX_VERSION" \
    || fail "BLOCKED: Codex $MACLAB_MIN_CODEX_VERSION or newer is required" 2
  binary=$(tart_bin) || return $?
  tart_version=$("$binary" --version) || fail "BLOCKED: could not determine Tart version" 2
  [[ "$tart_version" == "$MACLAB_TART_VERSION" ]] \
    || fail "BLOCKED: Tart $MACLAB_TART_VERSION is pinned; found $tart_version" 2
  [[ -f "$MACLAB_SSH_KEY" && -f "$MACLAB_SSH_KEY.pub" ]] \
    || fail "BLOCKED: dedicated SSH key is missing; run bin/bootstrap-host" 2

  if [[ "$host_only" != true ]]; then
    if [[ -n "$run_id" ]]; then
      "$MACLAB_JQ_BIN" -e --arg template "$LINUX_TEMPLATE_NAME" --arg manifest "$LINUX_TEMPLATE_MANIFEST" '
        .template_name == $template and .template_manifest == $manifest and
        (.execution_host // "local") == "local" and (.expected_architecture // "aarch64") == "aarch64"
      ' "$(require_state "$run_id")" >/dev/null || fail "BLOCKED: recorded Linux template does not match the run mode" 2
    fi
    platform_has_vm "$LINUX_TEMPLATE_NAME"
    case $? in
      0) ;;
      1) fail "BLOCKED: Linux template $LINUX_TEMPLATE_NAME is missing; run bin/exuvia template prepare --platform linux$LINUX_TEMPLATE_FLAG" 2 ;;
      *) fail "BLOCKED: Tart inventory could not be read" 2 ;;
    esac
    local manifest="$LINUX_TEMPLATE_MANIFEST"
    [[ -f "$manifest" ]] || fail "BLOCKED: Linux template has not passed verification" 2
    linux_verified_manifest "$manifest" "$LINUX_TEMPLATE_NAME" "$LINUX_TEMPLATE_KIND" || fail "BLOCKED: Linux template verification manifest is stale or invalid" 2
  fi
  print -r -- "PASS: Linux host prerequisites"
  print -r -- "CODEX_VERSION=$codex_version"
  print -r -- "TART_VERSION=$tart_version"
  [[ "$host_only" == true ]] || print -r -- "TEMPLATE=$LINUX_TEMPLATE_NAME"
}

# Leave room for one more probe near each deadline, without extending it.
linux_readiness_pause() {
  local remaining=$(( $1 - SECONDS ))
  (( remaining > 0 )) || return 1
  /bin/sleep $(( remaining > 2 ? 2 : 1 ))
}

linux_readiness() {
  local run_id=$1 result uid sessions session properties health capture_stats resolution color_count variance
  local gdm_state session_deadline session_ready probe probe_status
  local -a required observed
  required=(Name=admin Seat=seat0 Active=yes Remote=no State=active Type=x11)
  result=$(state_get "$run_id" result_dir)
  uid=$(remote_exec "$run_id" /usr/bin/id -u admin 2>/dev/null) || return 10
  [[ "$uid" == <1-999999> ]] || return 10

  # SSH answers well before GDM has finished autologin — sshd is up within a second
  # or two of boot, while the admin seat0 session needs longer to exist and longer
  # still to reach Active=yes. Probing once therefore fails every time rather than
  # occasionally, so this waits the same way the SSH gate above it does. The last
  # observed loginctl output is persisted on timeout: without it a genuinely broken
  # autologin and a merely slow one produce identical evidence.
  session_deadline=$(( SECONDS + MACLAB_SESSION_TIMEOUT_SECONDS ))
  session_ready=false
  while (( SECONDS < session_deadline )); do
    # One connection per probe, including the KVM tunnel. The first line is
    # systemctl's state. Only list sessions once GDM is active.
    probe=$(remote_exec "$run_id" /bin/sh -c \
      '/usr/bin/systemctl is-active gdm3 && /usr/bin/loginctl list-sessions --no-legend --no-pager' 2>/dev/null)
    probe_status=$?
    gdm_state=${probe%%$'\n'*}
    sessions=${probe#"$gdm_state"}
    sessions=${sessions#$'\n'}
    session=""
    properties=""
    if (( probe_status == 0 )) && [[ "$gdm_state" == active ]]; then
      session=$(print -r -- "$sessions" | /usr/bin/awk '$3 == "admin" && $4 == "seat0" {print $1}')
      if [[ -n "$session" && "$session" != *$'\n'* ]] \
        && properties=$(remote_exec "$run_id" /usr/bin/loginctl show-session "$session" \
          --property=Name --property=Seat --property=Active --property=Remote --property=State --property=Type 2>/dev/null); then
        observed=("${(@f)properties}")
        # Subtract exact lines in any order. All required properties must match.
        if [[ -z "${(@)required:|observed}" ]]; then
          session_ready=true
          break
        fi
      fi
    fi
    linux_readiness_pause "$session_deadline" || break
  done

  if [[ "$session_ready" != true ]]; then
    {
      print -r -- "waited ${MACLAB_SESSION_TIMEOUT_SECONDS}s for the admin seat0 X11 session"
      print -r -- "systemctl is-active gdm3: ${gdm_state:-<no answer>}"
      print -r -- "loginctl list-sessions:"
      print -r -- "${sessions:-<no answer>}"
      print -r -- "loginctl show-session ${session:-<none matched admin/seat0>}:"
      print -r -- "${properties:-<not queried>}"
    } > "$result/linux-session-blocked.txt" 2>/dev/null
    [[ "$gdm_state" == active ]] || return 11
    return 12
  fi

  "$MACLAB_JQ_BIN" -n --arg session "$session" --argjson uid "$uid" \
    '{session_id:$session,user:"admin",uid:$uid,seat:"seat0",active:true,remote:false,state:"active",type:"x11"}' \
    > "$result/linux-session-ready.json" || return 12
  state_set "$run_id" '.desktop_uid = $uid' --argjson uid "$uid"
  local -a env_prefix
  env_prefix=("${(@f)$(linux_env_prefix "$uid")}")

  # The session bus, the X display and the accessibility stack all come up on their
  # own schedule after the session activates — a rebuilt image reordered them enough
  # to fail AT-SPI health that had passed on the previous one. None of these is a
  # moment to sample, so they are waited on together and the last failure decides
  # the exit code, keeping 13/14/15 meaning what they meant.
  local stack_deadline last_code
  stack_deadline=$(( SECONDS + MACLAB_SESSION_TIMEOUT_SECONDS ))
  last_code=13
  while (( SECONDS < stack_deadline )); do
    # Forward the UI command as argv, never as part of the shell script.
    probe=$(remote_exec "$run_id" "${env_prefix[@]}" /bin/sh -c \
      '/usr/bin/test -S "$XDG_RUNTIME_DIR/bus" || exit 13; /usr/bin/xdpyinfo >/dev/null || exit 14; "$@" || exit 15' \
      sh "$MACLAB_LINUX_UI" health --json 2>/dev/null)
    last_code=$?
    case "$last_code" in
      0)
        health=$probe
        "$MACLAB_JQ_BIN" -e --arg display "$MACLAB_LINUX_DISPLAY" '
          .success == true and .data.session_type == "x11" and .data.display == ":0"
          and .data.atspi == true and .data.capture == true and .data.input == true
          and .data.resolution == $display' <<< "$health" >/dev/null && break
        last_code=15 ;;
      13|14) ;;
      15) health=$probe ;;
      *) last_code=13 ;; # Transport failure. Even the bus is unproved.
    esac
    linux_readiness_pause "$stack_deadline" || break
  done

  if (( last_code != 0 )); then
    {
      print -r -- "waited ${MACLAB_SESSION_TIMEOUT_SECONDS}s for the session bus, X display and AT-SPI stack"
      print -r -- "last failing stage: $last_code (13=D-Bus, 14=X11, 15=AT-SPI UI health)"
      print -r -- "last UI health answer:"
      print -r -- "${health:-<no answer>}"
    } > "$result/linux-stack-blocked.txt" 2>/dev/null
    [[ -n "$health" ]] && print -r -- "$health" > "$result/linux-ui-ready.json"
    return $last_code
  fi
  print -r -- "$health" > "$result/linux-ui-ready.json"

  # An active session is not yet a painted one. GNOME reaches Active=yes with the
  # desktop still a single flat colour, which is indistinguishable from a broken
  # capture by these measures — so this waits for the frame to acquire content the
  # same way the session gate waits for the session, rather than judging the first
  # one it manages to grab.
  local capture_deadline capture_ready
  capture_deadline=$(( SECONDS + MACLAB_SESSION_TIMEOUT_SECONDS ))
  capture_ready=false
  while (( SECONDS < capture_deadline )); do
    resolution="" color_count="" variance=""
    if capture_stats=$(remote_exec "$run_id" "${env_prefix[@]}" /bin/sh -c \
        '/usr/bin/scrot --overwrite "$1" >/dev/null && /usr/bin/identify -format "$2" "$1"' \
        sh /tmp/maclab-readiness.png '%wx%h %k %[fx:standard_deviation]' 2>/dev/null) \
      && [[ -n "$capture_stats" && "$capture_stats" != *$'\n'* ]] \
      && read -r resolution color_count variance <<< "$capture_stats" \
      && [[ "$resolution" == "$MACLAB_LINUX_DISPLAY" && "$color_count" == <2-> ]] \
      && "$MACLAB_JQ_BIN" -en --arg variance "$variance" \
        '($variance | tonumber) > 0.000001' >/dev/null 2>&1; then
      capture_ready=true
      break
    fi
    linux_readiness_pause "$capture_deadline" || break
  done

  if [[ "$capture_ready" != true ]]; then
    {
      print -r -- "waited ${MACLAB_SESSION_TIMEOUT_SECONDS}s for a nonblank ${MACLAB_LINUX_DISPLAY} capture"
      print -r -- "last identify output: ${capture_stats:-<no answer>}"
      print -r -- "resolution=${resolution:-<none>} colors=${color_count:-<none>} standard_deviation=${variance:-<none>}"
    } > "$result/linux-capture-blocked.txt" 2>/dev/null
    return 16
  fi

  "$MACLAB_JQ_BIN" -n --arg resolution "$resolution" --argjson colors "$color_count" \
    --argjson standard_deviation "$variance" \
    '{resolution:$resolution,colors:$colors,standard_deviation:$standard_deviation,nonblank:true}' \
    > "$result/linux-capture-ready.json" || return 16
  remote_exec "$run_id" "${env_prefix[@]}" /bin/sh -c \
    '/usr/bin/xdotool mousemove_relative --sync 0 0 >/dev/null 2>&1 || exit 17; /usr/bin/cat /etc/os-release || exit 18' \
    > "$result/guest-os-release.txt" 2>&1 || { [[ $? == 18 ]] && return 18; return 17; }
  return 0
}

linux_guest_version() {
  # Read the evidence as data on both Tart and KVM. No extra guest shell.
  /usr/bin/awk '/^PRETTY_NAME=/ {sub(/^PRETTY_NAME=/, ""); gsub(/^"|"$/, ""); print; exit}' "$1/guest-os-release.txt"
}

platform_up() {
  local run_id=$1 vm label result binary ip readiness_status destination_status
  local -a reply
  recorded_tart_identity "$run_id" linux start || return 2
  platform_doctor "$run_id" false >/dev/null
  acquire_lock "$run_id" linux
  # A second controller may have finished the same run during doctor.
  recorded_tart_identity "$run_id" linux start || { release_lock "$run_id" linux; return 2; }
  vm=$reply[1] label=$reply[2] result=$reply[3]
  binary=$(tart_bin)

  platform_has_vm "$vm"
  destination_status=$?
  case "$destination_status" in
    0)
      release_lock "$run_id"
      fail "BLOCKED: Linux destination VM $vm already exists" 2
      ;;
    1) ;;
    *)
      release_lock "$run_id"
      fail "BLOCKED: Tart inventory could not prove Linux destination VM $vm absent" 2
      ;;
  esac

  "$binary" clone "$LINUX_TEMPLATE_NAME" "$vm" >> "$result/tart.clone.log" 2>&1 \
    || rollback_up "$run_id" "Tart could not clone $LINUX_TEMPLATE_NAME"
  "$binary" set "$vm" --random-mac >> "$result/tart.clone.log" 2>&1 \
    || rollback_up "$run_id" "failed to randomize Linux VM MAC address"
  state_set "$run_id" '.status = "starting" | .vm_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  if ! "$MACLAB_LAUNCHCTL_BIN" submit -l "$label" -o "$result/tart.stdout.log" -e "$result/tart.stderr.log" -- \
    "$binary" run --no-graphics --no-audio --no-clipboard "${LINUX_RUNTIME_ARGS[@]}" "$vm"; then
    rollback_up "$run_id" "launchctl could not start the Linux Tart VM"
  fi
  "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$label" >/dev/null 2>&1 || true
  ip=$("$binary" ip "$vm" --wait "$MACLAB_VM_TIMEOUT_SECONDS" 2>> "$result/tart.stderr.log" || true)
  [[ -n "$ip" ]] || rollback_up "$run_id" "Linux VM did not receive an IP within ${MACLAB_VM_TIMEOUT_SECONDS} seconds"
  state_set "$run_id" '.ip = $ip' --arg ip "$ip"

  wait_for_guest_ssh "$run_id" "$result" \
    || rollback_up "$run_id" "SSH did not become ready within ${MACLAB_SSH_TIMEOUT_SECONDS} seconds (see ssh-last-error.txt)"

  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    remote_exec "$run_id" /usr/local/libexec/maclab/check-linux-x64 \
      > "$result/linux-x64-ready.txt" 2> "$result/linux-x64.stderr.log" \
      && [[ "$(<"$result/linux-x64-ready.txt")" == maclab-rosetta-x86_64 ]] \
      || rollback_up "$run_id" "Linux x64 runtime did not execute the translated loader"
  fi

  linux_readiness "$run_id"
  readiness_status=$?
  case "$readiness_status" in
    0) ;;
    11) rollback_up "$run_id" "GDM did not become active" ;;
    12) rollback_up "$run_id" "the local admin X11 session was not active on seat0" ;;
    13) rollback_up "$run_id" "the admin D-Bus session bus was unavailable" ;;
    14) rollback_up "$run_id" "the X11 display could not be queried" ;;
    15) rollback_up "$run_id" "AT-SPI UI health did not pass" ;;
    16) rollback_up "$run_id" "the nonblank fixed-resolution X11 capture gate did not pass" ;;
    17) rollback_up "$run_id" "the X11 input gate did not pass" ;;
    *) rollback_up "$run_id" "Linux guest readiness could not be established" ;;
  esac

  local guest_version
  guest_version=$(linux_guest_version "$result")
  state_set "$run_id" '.status = "running" | .ready_at = $ready | .architecture = "aarch64" | .guest_session = "x11" | .guest_version = $guest_version' \
    --arg ready "$(date -u +%FT%TZ)" --arg guest_version "$guest_version"
  add_timeline_entry "$run_id" "Ubuntu VM ready" "The fresh Linux clone passed SSH, GDM, local X11, D-Bus, AT-SPI, capture, and input checks." PASS
  print -r -- "RUN_ID=$run_id"
  print -r -- "VM_NAME=$vm"
  print -r -- "IP=$ip"
  print -r -- "RESULT_DIR=$result"
}

platform_ui() {
  local run_id=$1 timeout=$2 uid
  shift 2
  (( $# > 0 )) || fail "Linux UI command is required" 64
  # Readiness already proved the active session belongs to this user.
  uid=$(state_get "$run_id" desktop_uid) || uid=$(remote_exec "$run_id" /usr/bin/id -u admin 2>/dev/null)
  [[ "$uid" == <1-999999> ]] || fail "BLOCKED: could not resolve Linux desktop user" 2
  local -a env_prefix
  env_prefix=("${(@f)$(linux_env_prefix "$uid")}")
  remote_exec_timed "$run_id" "$timeout" "${env_prefix[@]}" "MACLAB_RUN_ID=$run_id" \
    "$MACLAB_LINUX_UI" "$@"
}

platform_capture_blocked_evidence() {
  local run_id=$1 evidence_index=$2 uid result guest_png screenshot_relative windows_relative
  local screenshot_ok=false windows_ok=false
  result=$(state_get "$run_id" result_dir)
  uid=$(remote_exec "$run_id" /usr/bin/id -u admin 2>/dev/null) || return 1
  local -a env_prefix
  env_prefix=("${(@f)$(linux_env_prefix "$uid")}")
  guest_png="/tmp/maclab-post-launch-blocked-$evidence_index.png"
  screenshot_relative="evidence/post-launch-blocked-$evidence_index.png"
  windows_relative="evidence/post-launch-blocked-$evidence_index-windows.json"

  if remote_exec "$run_id" "${env_prefix[@]}" /usr/bin/scrot --overwrite "$guest_png" >/dev/null 2>&1 \
    && cmd_pull --run-id "$run_id" "$guest_png" "$screenshot_relative" >/dev/null 2>&1 \
    && [[ -s "$result/$screenshot_relative" ]]; then
    screenshot_ok=true
  fi
  if remote_exec "$run_id" "${env_prefix[@]}" "$MACLAB_LINUX_UI" windows --json \
      > "$result/$windows_relative" 2>/dev/null \
    && "$MACLAB_JQ_BIN" -e '.success == true and (.data.applications | type == "array")' \
      "$result/$windows_relative" >/dev/null 2>&1; then
    windows_ok=true
  else
    /bin/rm -f "$result/$windows_relative"
  fi

  if [[ "$screenshot_ok" == true && "$windows_ok" == true ]]; then
    add_timeline_entry "$run_id" "Post-launch UI blocked" \
      "The UI command failed after launch; the harness retained a best-effort desktop screenshot and fresh AT-SPI/X11 window inventory." \
      BLOCKED "$screenshot_relative" "$windows_relative"
    return 0
  fi
  if [[ "$screenshot_ok" == true ]]; then
    add_timeline_entry "$run_id" "Post-launch UI blocked" \
      "The UI command failed after launch; the harness retained a best-effort desktop screenshot, but window inventory failed." \
      BLOCKED "$screenshot_relative"
    return 0
  fi
  if [[ "$windows_ok" == true ]]; then
    add_timeline_entry "$run_id" "Post-launch UI blocked" \
      "The UI command failed after launch; the harness retained a fresh AT-SPI/X11 window inventory, but screenshot capture failed." \
      BLOCKED "" "$windows_relative"
    return 0
  fi
  add_timeline_entry "$run_id" "Post-launch UI blocked" \
    "The UI command failed after launch, and both best-effort screenshot and window-inventory capture also failed." BLOCKED
  return 1
}

platform_install() {
  local run_id=$1 artifact=$2 app_name=${3:-} result remote_name remote_path output exit_code architecture
  local -a installer_args=()
  artifact=${artifact:A}
  [[ -f "$artifact" && ! -L "$artifact" ]] \
    || fail "BLOCKED: Linux artifacts must be regular non-symlink files" 2
  case "$artifact" in
    *.deb|*.AppImage|*.appimage) ;;
    *.tar.gz|*.tgz) fail "BLOCKED: .tar.gz artifacts have no deterministic Linux installation contract" 2 ;;
    *.flatpak|*.flatpakref) fail "BLOCKED: Flatpak is not supported by the Linux template" 2 ;;
    *.snap) fail "BLOCKED: Snap is not supported by the Linux template" 2 ;;
    *) fail "BLOCKED: unsupported Linux artifact type: ${artifact:t}" 2 ;;
  esac
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    check_start_artifact "$run_id" linux "$artifact" "$app_name" || return 2
    installer_args+=(--linux-x64)
  fi
  result=$(state_get "$run_id" result_dir)
  state_set "$run_id" '.install_start_at = $started' --arg started "$(date -u +%FT%TZ)"
  /usr/bin/shasum -a 256 "$artifact" > "$result/install/artifact.sha256" || fail "BLOCKED: could not hash the Linux artifact" 2
  case "$artifact" in
    *.deb) remote_name=artifact.deb ;;
    *) remote_name=artifact.AppImage ;;
  esac
  remote_path="/tmp/maclab-artifacts/$remote_name"
  remote_exec "$run_id" /bin/mkdir -p /tmp/maclab-artifacts \
    || fail "BLOCKED: could not prepare the Linux artifact staging directory" 2
  cmd_push --run-id "$run_id" "$artifact" "$remote_path" \
    || fail "BLOCKED: could not transfer the Linux artifact" 2
  runner_verify_artifact "$run_id" "$result" "$remote_path" || return 2
  output=$(remote_exec "$run_id" "$MACLAB_LINUX_INSTALLER" "$remote_path" "$app_name" "${installer_args[@]}" 2>&1)
  exit_code=$?
  print -r -- "$output" | /usr/bin/tee "$result/install/install.txt"
  (( exit_code == 0 )) || fail "$output" "$exit_code"
  print -r -- "$output" | /usr/bin/grep -Eq '^INSTALLED_APP=(desktop:|exec:/opt/maclab/apps/)' \
    || fail "BLOCKED: Linux installer did not return a deterministic launch token" 2
  architecture=$(/usr/bin/sed -n 's/^ARCHITECTURE=//p' <<< "$output")
  case "$MACLAB_SELECTED_BACKEND:$LINUX_TEMPLATE_KIND:$remote_name:$architecture" in
    tart:linux-x64:artifact.deb:amd64|tart:linux-x64:artifact.AppImage:x86_64) ;;
    tart:linux:artifact.deb:(arm64|all)|tart:linux:artifact.AppImage:(arm64|aarch64)) ;;
    kvm:linux:artifact.deb:(amd64|all)|kvm:linux:artifact.AppImage:(amd64|x86_64)) ;;
    *) fail "BLOCKED: Linux installer returned an incompatible artifact architecture" 2 ;;
  esac
  state_set "$run_id" '
    .artifact = $artifact | .artifact_architecture = $architecture | .installed_at = $installed
    | if .linux_x64 then .x64_emulated_smoke = true else . end' \
    --arg artifact "$artifact" --arg architecture "$architecture" --arg installed "$(date -u +%FT%TZ)"
  add_timeline_entry "$run_id" "Artifact installed" "Transferred and installed the supplied Linux application artifact in the guest." PASS
}

# The helper drives the same AT-SPI/X11 stack every other guest UI call does, so
# it needs the same session environment. Without it `maclab-linux-ui` cannot reach
# the accessibility bus and `xdotool` cannot reach the display: focus fails, the
# matching clear fails identically, and the harness deletes the guest because it
# cannot prove an empty field. That is a bare-SSH environment problem, not a
# credential or application one, and it made Linux sign-in fail for every app.
linux_secret_env_prefix() {
  local run_id=$1 uid
  # `</dev/null` because the credential is on this function's stdin when it is
  # called from the type path, and ssh would otherwise swallow it.
  uid=$(remote_exec "$run_id" /usr/bin/id -u admin 2>/dev/null </dev/null) || return 1
  linux_env_prefix "$uid"
}

platform_secret_type() {
  local run_id=$1 app=$2 element_id=$3 x y result transport_status
  local -a env_prefix
  x=${SECRET_COORDS%%,*}
  y=${SECRET_COORDS#*,}
  env_prefix=("${(@f)$(linux_secret_env_prefix "$run_id")}") || return 10
  remote_exec "$run_id" "${env_prefix[@]}" "$MACLAB_LINUX_SECRET_HELPER" type "$app" "$SECRET_WINDOW_TITLE" "$element_id" "$x" "$y"
  transport_status=$?
  # Entry may have reached the field even when SSH later reports failure. Purge
  # every Linux evidence class that could have captured it before returning to
  # the shared clear/marking logic.
  result=$(state_get "$run_id" result_dir)
  /bin/rm -f "$result/logs/system-journal.txt" "$result/logs/user-journal.txt" \
    "$result/logs/coredumps.txt" "$result/logs/xsession-errors.txt" "$result/logs/app-unit.log"
  /bin/rm -rf "$result/crashes"
  return $transport_status
}

platform_secret_clear() {
  local run_id=$1 app=$2 element_id=$3 x y
  local -a env_prefix
  x=${SECRET_COORDS%%,*}
  y=${SECRET_COORDS#*,}
  env_prefix=("${(@f)$(linux_secret_env_prefix "$run_id")}") || return 11
  remote_exec "$run_id" "${env_prefix[@]}" "$MACLAB_LINUX_SECRET_HELPER" clear "$app" "$SECRET_WINDOW_TITLE" "$element_id" "$x" "$y"
}

platform_collect() {
  local run_id=$1 result=$2 secret_bearing=$3 uid session started
  started=$(state_get "$run_id" started_at)
  mkdir -p "$result/logs"
  collect_log "$run_id" "$result/logs/os-release.txt" /usr/bin/cat /etc/os-release
  collect_log "$run_id" "$result/logs/uname.txt" /usr/bin/uname -a
  collect_log "$run_id" "$result/logs/dpkg-architecture.txt" /usr/bin/dpkg --print-architecture
  collect_log "$run_id" "$result/logs/processes.txt" /usr/bin/ps auxww
  collect_log "$run_id" "$result/logs/listening-ports.txt" /usr/bin/ss -lntp
  wait
  uid=$(remote_exec "$run_id" /usr/bin/id -u admin 2>/dev/null || true)
  session=$(remote_exec "$run_id" /usr/bin/loginctl list-sessions --no-legend --no-pager 2>/dev/null | /usr/bin/awk '$3 == "admin" && $4 == "seat0" {print $1; exit}')
  [[ -z "$session" ]] || collect_log "$run_id" "$result/logs/login-session.txt" /usr/bin/loginctl show-session "$session" --all
  if [[ -n "$uid" ]]; then
    local -a env_prefix
    env_prefix=("${(@f)$(linux_env_prefix "$uid")}")
    collect_log "$run_id" "$result/logs/linux-ui-health.json" "${env_prefix[@]}" "$MACLAB_LINUX_UI" health --json
  fi
  [[ ! -f "$result/install/install.txt" ]] || /bin/cp "$result/install/install.txt" "$result/logs/installed-package.txt"
  wait

  if [[ "$secret_bearing" == true ]]; then
    /bin/rm -f "$result/logs/system-journal.txt" "$result/logs/user-journal.txt" \
      "$result/logs/coredumps.txt" "$result/logs/xsession-errors.txt" "$result/logs/app-unit.log"
    /bin/rm -rf "$result/crashes"
    print -r -- "System and user journals, coredump listings and payloads, .xsession-errors, and application-unit logs were omitted because this run entered a Keychain credential." \
      > "$result/logs/sensitive-evidence-skipped.txt"
  else
    mkdir -p "$result/crashes"
    collect_log "$run_id" "$result/logs/system-journal.txt" /usr/bin/journalctl --since "$started" --no-pager
    collect_log "$run_id" "$result/logs/user-journal.txt" /usr/bin/journalctl --user --since "$started" --no-pager
    collect_log "$run_id" "$result/logs/coredumps.txt" /usr/bin/coredumpctl list --since "$started" --no-pager
    remote_exec "$run_id" /usr/bin/test -f /home/admin/.xsession-errors \
      && collect_log "$run_id" "$result/logs/xsession-errors.txt" /usr/bin/cat /home/admin/.xsession-errors || true
    collect_log "$run_id" "$result/logs/app-unit.log" /usr/bin/journalctl --user-unit "maclab-app-$run_id" --since "$started" --no-pager
    wait
  fi
  state_set "$run_id" '.collected_at = $collected' --arg collected "$(date -u +%FT%TZ)"
  if [[ "$secret_bearing" == true ]]; then
    add_timeline_entry "$run_id" "Safe diagnostics collected" "Collected Linux process, network, version, session, and UI health evidence; sensitive logs and cores were omitted." PASS
  else
    add_timeline_entry "$run_id" "Diagnostics collected" "Collected Linux version, process, network, session, journal, UI health, and coredump evidence." PASS
  fi
  print -r -- "$result"
}

linux_template_paths() {
  typeset -g LINUX_TEMPLATE_DIR="$MACLAB_STATE_DIR/template-$LINUX_TEMPLATE_KIND"
  typeset -g LINUX_TEMPLATE_KNOWN_HOSTS="$LINUX_TEMPLATE_DIR/known_hosts"
  typeset -g LINUX_TEMPLATE_LABEL="com.maclab.template.$LINUX_TEMPLATE_KIND.staging"
  mkdir -p "$LINUX_TEMPLATE_DIR" "$MACLAB_STATE_DIR/template-linux" "$MACLAB_STATE_DIR/active"
  touch "$LINUX_TEMPLATE_KNOWN_HOSTS"
  chmod 600 "$LINUX_TEMPLATE_KNOWN_HOSTS"
}

linux_template_claim_lock() {
  linux_template_paths
  typeset -g LINUX_TEMPLATE_LOCK_OWNER='template:linux'
  typeset -g LINUX_TEMPLATE_RESUMING=false
  typeset -g LINUX_TEMPLATE_COMMAND_OWNER="template-linux-command-$$"
  typeset -g LINUX_TEMPLATE_COMMAND_LOCK="$MACLAB_STATE_DIR/template-linux/command-lock"
  if ! /bin/mkdir "$LINUX_TEMPLATE_COMMAND_LOCK" 2>/dev/null; then
    local command_owner=unknown
    [[ -f "$LINUX_TEMPLATE_COMMAND_LOCK/owner" ]] && command_owner=$(<"$LINUX_TEMPLATE_COMMAND_LOCK/owner")
    fail "BLOCKED: Linux template command $command_owner is already running" 2
  fi
  print -r -- "$LINUX_TEMPLATE_COMMAND_OWNER" > "$LINUX_TEMPLATE_COMMAND_LOCK/owner"
  # In zsh an EXIT trap installed here fires when this helper returns. Keep
  # the command lock through provisioning or verification in the caller.
  trap 'linux_template_release_command' EXIT
  local lock="$MACLAB_STATE_DIR/active/linux" owner=unknown profile=linux
  if ! /bin/mkdir "$lock" 2>/dev/null; then
    [[ -f "$lock/owner" ]] && owner=$(<"$lock/owner")
    [[ "$owner" == "$LINUX_TEMPLATE_LOCK_OWNER" ]] || fail "BLOCKED: Linux run $owner owns the platform lock" 2
    # A reservation made before profiles existed belongs to native Linux.
    [[ ! -f "$lock/profile" ]] || profile=$(<"$lock/profile")
    [[ "$profile" == "$LINUX_TEMPLATE_KIND" ]] || fail "BLOCKED: finish the pending $profile template first" 2
    typeset -g LINUX_TEMPLATE_RESUMING=true
  else
    print -r -- "$LINUX_TEMPLATE_KIND" > "$lock/profile" || fail "BLOCKED: cannot pin Linux template profile" 2
    print -r -- "$LINUX_TEMPLATE_LOCK_OWNER" > "$lock/owner" || fail "BLOCKED: cannot record Linux template owner" 2
  fi
  trap - EXIT
}

linux_template_command_cleanup() {
  [[ -z ${LINUX_TEMPLATE_SAMPLE_TMP:-} ]] || /bin/rm -f "$LINUX_TEMPLATE_SAMPLE_TMP"
  [[ -z ${LINUX_TEMPLATE_ASKPASS:-} ]] || /bin/rm -f "$LINUX_TEMPLATE_ASKPASS"
  local binary
  binary=$(tart_bin 2>/dev/null || true)
  if [[ -n "$binary" ]]; then
    # Isolate return/break from the EXIT trap so it always releases the lock.
    (linux_template_stop "$binary") \
      || print -u2 -r -- "WARNING: Linux staging VM cleanup could not prove the guest stopped"
  fi
  linux_template_release_command
}

linux_template_release_command() {
  local owner=""
  [[ -n ${LINUX_TEMPLATE_COMMAND_LOCK:-} && -f "$LINUX_TEMPLATE_COMMAND_LOCK/owner" ]] \
    && owner=$(<"$LINUX_TEMPLATE_COMMAND_LOCK/owner")
  if [[ -n ${LINUX_TEMPLATE_COMMAND_OWNER:-} && "$owner" == "$LINUX_TEMPLATE_COMMAND_OWNER" ]]; then
    /bin/rm -f "$LINUX_TEMPLATE_COMMAND_LOCK/owner"
    /bin/rmdir "$LINUX_TEMPLATE_COMMAND_LOCK" 2>/dev/null || true
  fi
}

linux_template_write_initial_askpass() {
  local destination=$1
  print '#!/bin/sh\nprintf "%s\\n" admin\n' > "$destination"
  chmod 700 "$destination"
}

linux_template_public_key_basename() {
  print -r -- "${MACLAB_SSH_KEY:t}.pub"
}

linux_template_release_reservation() {
  local lock="$MACLAB_STATE_DIR/active/linux" owner=""
  [[ -f "$lock/owner" ]] && owner=$(<"$lock/owner")
  if [[ -n ${LINUX_TEMPLATE_LOCK_OWNER:-} && "$owner" == "$LINUX_TEMPLATE_LOCK_OWNER" ]]; then
    /bin/rm -f "$lock/profile" "$lock/owner"
    /bin/rmdir "$lock" 2>/dev/null || true
  fi
}

linux_template_reject() {
  # Keep a pinned prepare-to-verify handoff on a mistyped retry. A legacy
  # unprofiled reservation still follows its original preflight cleanup rule.
  if [[ "$LINUX_TEMPLATE_RESUMING" != true || ! -f "$MACLAB_STATE_DIR/active/linux/profile" ]]; then
    linux_template_release_reservation
  fi
  fail "BLOCKED: $1" 2
}

linux_template_ssh_args() {
  printf '%s\n' -i "$MACLAB_SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$LINUX_TEMPLATE_KNOWN_HOSTS"
}

linux_template_ssh() {
  local ip=$1
  shift
  local -a options
  local quoted="" arg
  options=("${(@f)$(linux_template_ssh_args)}")
  for arg in "$@"; do quoted+="${(q)arg} "; done
  "$MACLAB_SSH_BIN" "${options[@]}" "admin@$ip" "$quoted"
}

linux_template_start() {
  local binary=$1 graphics=${2:-false}
  "$MACLAB_LAUNCHCTL_BIN" remove "$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || true
  local -a args
  args=(run --no-audio --no-clipboard)
  [[ "$graphics" == true ]] || args+=(--no-graphics)
  args+=("${LINUX_RUNTIME_ARGS[@]}" "$LINUX_TEMPLATE_STAGING_NAME")
  "$MACLAB_LAUNCHCTL_BIN" enable "gui/$(id -u)/$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || return 1
  "$MACLAB_LAUNCHCTL_BIN" submit -l "$LINUX_TEMPLATE_LABEL" \
    -o "$LINUX_TEMPLATE_DIR/tart.stdout.log" -e "$LINUX_TEMPLATE_DIR/tart.stderr.log" -- "$binary" "${args[@]}" \
    || return 1
  typeset -g LINUX_TEMPLATE_VM_STARTED=true
  "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || true
  return 0
}

linux_template_stop() {
  local binary=$1
  "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || true
  # Let Ubuntu flush pending writes before unloading the process running Tart.
  "$binary" stop "$LINUX_TEMPLATE_STAGING_NAME" --timeout 120 >/dev/null 2>&1 || true
  "$MACLAB_LAUNCHCTL_BIN" remove "$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || true
  local running_state deadline=$(( SECONDS + 5 ))
  while true; do
    running_state=$(set +e; linux_vm_is_running "$LINUX_TEMPLATE_STAGING_NAME"; print -r -- $?)
    (( running_state == 1 )) && break
    (( running_state == 0 && SECONDS < deadline )) || return 1
    /bin/sleep 0.25
  done
  typeset -g LINUX_TEMPLATE_VM_STARTED=false
  return 0
}

# A broken staging guest can be unbootable after the controller is interrupted.
# Keep the entire asset, guarded by both the profile reservation and command
# lock. The final template and any earlier backups are never touched here.
linux_template_preserve_staging() {
  local binary=$1 staging=$LINUX_TEMPLATE_STAGING_NAME backup
  [[ "$LINUX_TEMPLATE_RESUMING" == true ]] || return 2
  backup="$staging-interrupted-$(date -u +%Y%m%dT%H%M%SZ)"
  "$binary" list --source local --format json | "$MACLAB_JQ_BIN" -e \
    --arg staging "$staging" --arg backup "$backup" '
      type == "array" and all(.[]; .Name != $backup) and
      ([.[] | select(.Name == $staging)] | length == 1 and .[0].Running == false)
    ' >/dev/null || return 2
  "$binary" rename "$staging" "$backup" || return 2
  "$binary" list --source local --format json | "$MACLAB_JQ_BIN" -e \
    --arg staging "$staging" --arg backup "$backup" '
      type == "array" and all(.[]; .Name != $staging) and
      ([.[] | select(.Name == $backup)] | length == 1 and .[0].Running == false)
    ' >/dev/null || return 2
  print -r -- "RETAINED_STAGING=$backup"
}

platform_template_prepare() {
  local replace=${1:-false} fresh_staging=${2:-false}
  "$MACLAB_HOME/bin/bootstrap-host" --platform linux || fail "BLOCKED: Linux host bootstrap failed" 2
  linux_template_claim_lock
  trap 'linux_template_release_command' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  local binary ip deadline askpass provisioning_uses_key=false
  binary=$(tart_bin)
  platform_has_vm "$LINUX_TEMPLATE_NAME"
  local final_status=$?
  (( final_status != 2 )) || linux_template_reject "Tart inventory could not be read"
  if [[ "$replace" == true ]]; then
    (( final_status == 0 )) \
      || linux_template_reject "--replace requires an existing final Linux template"
    [[ -f "$LINUX_TEMPLATE_MANIFEST" ]] \
      || linux_template_reject "--replace requires the existing Linux template manifest"
  else
    (( final_status == 1 )) \
      || linux_template_reject "final Linux template already exists; use --replace to rebuild it recoverably"
  fi
  platform_has_vm "$LINUX_TEMPLATE_STAGING_NAME"
  local staging_status=$?
  (( staging_status != 2 )) || linux_template_reject "Tart inventory could not be read"
  if [[ "$fresh_staging" == true ]]; then
    if [[ "$LINUX_TEMPLATE_RESUMING" != true ]]; then
      linux_template_release_reservation
      fail "BLOCKED: --fresh-staging requires an interrupted Linux template reservation" 2
    fi
    linux_template_preserve_staging "$binary" \
      || fail "BLOCKED: could not prove and retain the stopped Linux staging guest" 2
    staging_status=1
  fi
  if (( staging_status == 1 )); then
    # A verified local desktop avoids another full Ubuntu GNOME download.
    # The clone gets a new MAC and still goes through provisioning and proof.
    local source_image=$MACLAB_UBUNTU_SOURCE
    if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 && -f "$MACLAB_STATE_DIR/template-manifest-linux.json" ]]; then
      if platform_has_vm "$MACLAB_LINUX_TEMPLATE_NAME" &&
        linux_verified_manifest "$MACLAB_STATE_DIR/template-manifest-linux.json" "$MACLAB_LINUX_TEMPLATE_NAME" linux; then
        source_image=$MACLAB_LINUX_TEMPLATE_NAME
      fi
    fi
    "$binary" clone "$source_image" "$LINUX_TEMPLATE_STAGING_NAME" \
      || fail "BLOCKED: could not clone the pinned Ubuntu image" 2
    # This is a new machine. Prior SSH keys on a recycled IP belong to the
    # earlier staging generation, never to the fresh clone.
    : > "$LINUX_TEMPLATE_KNOWN_HOSTS" || fail "BLOCKED: cannot initialize Linux staging host keys" 2
    "$binary" set "$LINUX_TEMPLATE_STAGING_NAME" --cpu 4 --memory 8192 \
      --display "$MACLAB_LINUX_DISPLAY" --no-display-refit --random-mac \
      || fail "BLOCKED: could not configure the Linux staging VM" 2
  fi
  trap 'linux_template_command_cleanup' EXIT
  linux_template_start "$binary" false || fail "BLOCKED: could not start the Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$MACLAB_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: Linux staging VM did not receive an IP" 2

  askpass=$(mktemp /tmp/maclab-linux-askpass.XXXXXX)
  typeset -g LINUX_TEMPLATE_ASKPASS=$askpass
  linux_template_write_initial_askpass "$askpass"
  local -a password_args key_args
  password_args=(-o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
    -o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$LINUX_TEMPLATE_KNOWN_HOSTS")
  deadline=$(( SECONDS + MACLAB_SSH_TIMEOUT_SECONDS ))
  while true; do
    if linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; then
      provisioning_uses_key=true
      key_args=("${(@f)$(linux_template_ssh_args)}")
      break
    fi
    if DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
      "$MACLAB_SSH_BIN" "${password_args[@]}" "admin@$ip" /usr/bin/true </dev/null >/dev/null 2>&1; then
      break
    fi
    (( SECONDS < deadline )) || fail "BLOCKED: initial Linux SSH did not become ready" 2
    /bin/sleep 2
  done
  local item
  local -a provision_files=() provision_args
  provision_args=(/bin/bash /tmp/provision-template.sh "/tmp/$(linux_template_public_key_basename)"
    /tmp/maclab-linux-ui.py /tmp/install-artifact.sh /tmp/type-secret.sh)
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    provision_files+=("$MACLAB_HOME/libexec/template/linux/provision-x64.sh")
    provision_args+=(/tmp/provision-x64.sh)
  fi
  for item in "$MACLAB_SSH_KEY.pub" \
    "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
    "$MACLAB_HOME/libexec/guest/linux/maclab-linux-ui.py" \
    "$MACLAB_HOME/libexec/guest/linux/install-artifact.sh" \
    "$MACLAB_HOME/libexec/guest/linux/type-secret.sh" "${provision_files[@]}"; do
    if [[ "$provisioning_uses_key" == true ]]; then
      "$MACLAB_SCP_BIN" "${key_args[@]}" -- "$item" "admin@$ip:/tmp/${item:t}" \
        || fail "BLOCKED: could not transfer Linux provisioning input ${item:t}" 2
    else
      DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
        "$MACLAB_SCP_BIN" "${password_args[@]}" -- "$item" "admin@$ip:/tmp/${item:t}" </dev/null \
        || fail "BLOCKED: could not transfer Linux provisioning input ${item:t}" 2
    fi
  done
  if [[ "$provisioning_uses_key" == true ]]; then
    linux_template_ssh "$ip" "${provision_args[@]}" \
      || fail "BLOCKED: Linux guest provisioning failed" 2
  else
    local remote_command="${(j: :)${(q)provision_args[@]}}"
    DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
      "$MACLAB_SSH_BIN" "${password_args[@]}" "admin@$ip" "$remote_command" </dev/null \
      || fail "BLOCKED: Linux guest provisioning failed" 2
  fi

  linux_template_stop "$binary" || fail "BLOCKED: could not stop the provisioned Linux staging VM" 2
  linux_template_start "$binary" false || fail "BLOCKED: could not restart the provisioned Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$MACLAB_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: provisioned Linux staging VM did not receive an IP" 2
  deadline=$(( SECONDS + MACLAB_SSH_TIMEOUT_SECONDS ))
  until linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || fail "BLOCKED: key-only Linux SSH did not become ready" 2
    /bin/sleep 2
  done
  if DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
    "$MACLAB_SSH_BIN" "${password_args[@]}" "admin@$ip" /usr/bin/true </dev/null >/dev/null 2>&1; then
    fail "BLOCKED: Linux template still accepts password SSH" 2
  fi
  /bin/rm -f "$askpass"
  typeset -g LINUX_TEMPLATE_ASKPASS=""
  linux_template_stop "$binary" || fail "BLOCKED: could not stop the Linux staging VM" 2
  linux_template_release_command
  trap - EXIT INT TERM
  print -r -- "PASS: Linux staging template provisioned"
  if [[ "$replace" == true ]]; then
    print -r -- "NEXT=$MACLAB_HOME/bin/exuvia template verify --platform linux$LINUX_TEMPLATE_FLAG --replace"
  else
    print -r -- "NEXT=$MACLAB_HOME/bin/exuvia template verify --platform linux$LINUX_TEMPLATE_FLAG"
  fi
}

platform_template_verify() {
  local replace=${1:-false}
  linux_template_claim_lock
  trap 'linux_template_release_command' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  local binary ip uid health see_json os_release kernel architecture packages session_type resolution
  local fixture=/usr/bin/gnome-text-editor app=gnome-text-editor fixture_sha="" proof
  local manifest="$LINUX_TEMPLATE_MANIFEST"
  binary=$(tart_bin)
  platform_has_vm "$LINUX_TEMPLATE_STAGING_NAME"
  local staging_status=$?
  (( staging_status != 2 )) || linux_template_reject "Tart inventory could not be read"
  (( staging_status == 0 )) || linux_template_reject "Linux staging template is missing"
  if [[ "$replace" == true ]]; then
    [[ -f "$manifest" ]] \
      || linux_template_reject "--replace requires the existing Linux template manifest"
  else
    [[ ! -f "$manifest" ]] \
      || linux_template_reject "Linux template manifest already exists; use --replace to rebuild it recoverably"
  fi
  /bin/rm -f "$LINUX_TEMPLATE_DIR/fixture-launch.json" "$LINUX_TEMPLATE_DIR/fixture-type.json" \
    "$LINUX_TEMPLATE_DIR/fixture-see.json" "$LINUX_TEMPLATE_DIR/fixture.png" \
    "$LINUX_TEMPLATE_DIR/linux-ui-health.json"
  trap 'linux_template_command_cleanup' EXIT
  linux_template_start "$binary" false || fail "BLOCKED: could not start the Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$MACLAB_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: Linux staging VM did not receive an IP" 2
  local deadline=$(( SECONDS + MACLAB_SSH_TIMEOUT_SECONDS ))
  until linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || fail "BLOCKED: Linux staging SSH did not become ready" 2
    /bin/sleep 2
  done
  uid=$(linux_template_ssh "$ip" /usr/bin/id -u admin)
  local -a env_prefix
  env_prefix=("${(@f)$(linux_env_prefix "$uid")}")
  deadline=$(( SECONDS + MACLAB_SSH_TIMEOUT_SECONDS ))
  while true; do
    if health=$(linux_template_ssh "$ip" "${env_prefix[@]}" "$MACLAB_LINUX_UI" health --json \
      2> "$LINUX_TEMPLATE_DIR/linux-ui-health.stderr"); then
      break
    fi
    (( SECONDS < deadline )) || fail "BLOCKED: Linux UI health command did not become ready" 2
    /bin/sleep 2
  done
  print -r -- "$health" > "$LINUX_TEMPLATE_DIR/linux-ui-health.json"
  print -r -- "$health" | "$MACLAB_JQ_BIN" -e --arg display "$MACLAB_LINUX_DISPLAY" \
    '.success == true and .data.atspi and .data.capture and .data.input and .data.session_type == "x11" and .data.resolution == $display' >/dev/null \
    || fail "BLOCKED: Linux UI health verification failed" 2
  local -a options
  options=("${(@f)$(linux_template_ssh_args)}")
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    local lib=/usr/local/libexec/maclab sample="$LINUX_TEMPLATE_DIR/fixture-amd64.deb"
    proof=$(linux_template_ssh "$ip" "$lib/check-linux-x64") \
      && [[ "$proof" == maclab-rosetta-x86_64 ]] || fail "BLOCKED: Linux translation failed after reboot" 2
    fixture="$lib/l3afpad"
    env_prefix+=(MACLAB_RUN_ID=template-x64-proof)
    fixture_sha=$(linux_template_ssh "$ip" /usr/bin/sha256sum "$lib/fixture-amd64.deb" | /usr/bin/awk '{ print $1 }') \
      || fail "BLOCKED: could not read the x64 fixture checksum" 2
    typeset -g LINUX_TEMPLATE_SAMPLE_TMP
    LINUX_TEMPLATE_SAMPLE_TMP=$(mktemp "$sample.XXXXXX") || fail "BLOCKED: cannot stage x64 fixture" 2
    "$MACLAB_SCP_BIN" "${options[@]}" -- "admin@$ip:$lib/fixture-amd64.deb" "$LINUX_TEMPLATE_SAMPLE_TMP" \
      && [[ "$fixture_sha" =~ '^[0-9a-f]{64}$' && "$fixture_sha" == "$(/usr/bin/shasum -a 256 "$LINUX_TEMPLATE_SAMPLE_TMP" | /usr/bin/awk '{ print $1 }')" ]] \
      || fail "BLOCKED: failed to verify the x64 fixture transfer" 2
  fi
  linux_template_ssh "$ip" "${env_prefix[@]}" "$MACLAB_LINUX_UI" app launch "exec:$fixture" --wait-until-ready --json \
    > "$LINUX_TEMPLATE_DIR/fixture-launch.json" || fail "BLOCKED: Linux UI fixture did not launch" 2
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    app=$("$MACLAB_JQ_BIN" -er 'select(.success == true) | .data.app | select(ascii_downcase == "l3afpad")' \
      "$LINUX_TEMPLATE_DIR/fixture-launch.json") || fail "BLOCKED: unexpected x64 fixture application" 2
  fi
  /bin/sleep 2
  linux_template_ssh "$ip" "${env_prefix[@]}" "$MACLAB_LINUX_UI" type 'maclab linux ui proof' --app "$app" --json \
    > "$LINUX_TEMPLATE_DIR/fixture-type.json" || fail "BLOCKED: Linux UI fixture input failed" 2
  see_json=$(linux_template_ssh "$ip" "${env_prefix[@]}" "$MACLAB_LINUX_UI" see --app "$app" --json --path /tmp/maclab-linux-proof.png) \
    || fail "BLOCKED: Linux UI fixture capture failed" 2
  print -r -- "$see_json" > "$LINUX_TEMPLATE_DIR/fixture-see.json"
  "$MACLAB_JQ_BIN" -es 'length == 3 and all(.[]; .success == true)' \
    "$LINUX_TEMPLATE_DIR"/fixture-{launch,type,see}.json >/dev/null \
    || fail "BLOCKED: invalid Linux GUI proof" 2
  "$MACLAB_SCP_BIN" "${options[@]}" -- "admin@$ip:/tmp/maclab-linux-proof.png" "$LINUX_TEMPLATE_DIR/fixture.png" \
    || fail "BLOCKED: Linux UI proof could not be pulled" 2
  [[ -s "$LINUX_TEMPLATE_DIR/fixture.png" ]] || fail "BLOCKED: Linux fixture capture is empty" 2
  resolution=$(/usr/bin/sips -g pixelWidth -g pixelHeight "$LINUX_TEMPLATE_DIR/fixture.png" 2>/dev/null | \
    /usr/bin/awk '/pixelWidth/{w=$2}/pixelHeight/{h=$2}END{print w "x" h}')
  [[ "$resolution" == <1->x<1-> ]] || fail "BLOCKED: Linux fixture capture dimensions are unreadable" 2
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    local window
    window=$("$MACLAB_JQ_BIN" -er --arg app "$app" '
      .data | select(.app == $app and .image_path == "/tmp/maclab-linux-proof.png") |
      .window_id | select(test("^atspi:0(/[0-9]+)+$"))' "$LINUX_TEMPLATE_DIR/fixture-see.json") \
      || fail "BLOCKED: Linux x64 fixture window could not be identified" 2
    proof=$(linux_template_ssh "$ip" "${env_prefix[@]}" /usr/bin/python3 - "$app" "$window" \
      < "$MACLAB_HOME/libexec/template/linux/verify-x64.py") \
      && [[ "$resolution" == "$proof" && "$resolution" == <2->x<2-> ]] \
      || fail "BLOCKED: Linux x64 editor text or painted window could not be verified" 2
    # Do not let an unsaved proof document hold up guest shutdown.
    linux_template_ssh "$ip" "${env_prefix[@]}" /usr/bin/systemctl --user stop maclab-app-template-x64-proof.service \
      || fail "BLOCKED: Linux x64 fixture did not stop" 2
  fi

  os_release=$(linux_template_ssh "$ip" /usr/bin/cat /etc/os-release | /usr/bin/tr '\n' ';') \
    || fail "BLOCKED: Linux OS identity could not be collected" 2
  kernel=$(linux_template_ssh "$ip" /usr/bin/uname -r) \
    || fail "BLOCKED: Linux kernel identity could not be collected" 2
  architecture=$(linux_template_ssh "$ip" /usr/bin/uname -m) \
    || fail "BLOCKED: Linux architecture could not be collected" 2
  [[ "$architecture" == aarch64 || "$architecture" == arm64 ]] || fail "BLOCKED: Linux template architecture is $architecture" 2
  packages=$(linux_template_ssh "$ip" /usr/bin/dpkg-query -W -f='${Package}=${Version}\n' \
    gdm3 at-spi2-core python3-gi dbus-x11 scrot imagemagick xdotool x11-utils | /usr/bin/tr '\n' ';') \
    || fail "BLOCKED: Linux automation package versions could not be collected" 2
  session_type=x11
  linux_template_stop "$binary" || fail "BLOCKED: could not stop the verified Linux staging VM" 2

  local manifest_partial="$manifest.partial.$$"
  /bin/rm -f "$manifest_partial"
  "$MACLAB_JQ_BIN" -n \
    --arg template "$LINUX_TEMPLATE_NAME" --arg source "$MACLAB_UBUNTU_SOURCE" \
    --arg tart_version "$MACLAB_TART_VERSION" --arg os_release "$os_release" --arg kernel "$kernel" \
    --arg architecture aarch64 --arg session_type "$session_type" --arg display "$MACLAB_LINUX_DISPLAY" \
    --arg packages "$packages" --arg verified_at "$(date -u +%FT%TZ)" --arg fixture "$fixture_sha" \
    '{template:$template,source:$source,tart_version:$tart_version,os_release:$os_release,kernel:$kernel,
      architecture:$architecture,session_type:$session_type,display:$display,packages:$packages,
      verified_at:$verified_at,ui_proof:"passed"}
      | if $fixture != "" then . + {translation:"rosetta",x64_proof:"passed",fixture_sha256:$fixture} else . end' > "$manifest_partial" \
    || fail "BLOCKED: replacement Linux template manifest could not be staged" 2
  [[ -s "$manifest_partial" ]] || fail "BLOCKED: replacement Linux template manifest is empty" 2

  platform_has_vm "$LINUX_TEMPLATE_NAME"
  local final_status=$?
  (( final_status != 2 )) || linux_template_reject "Tart inventory could not be read"
  local backup_name="" backup_manifest="" backup_stamp="" backup_dir=""
  if [[ "$replace" == true ]]; then
    (( final_status == 0 )) \
      || linux_template_reject "existing final Linux template disappeared during replacement"
    backup_stamp=$(date -u +%Y%m%dT%H%M%SZ)
    backup_name="$LINUX_TEMPLATE_NAME-backup-$backup_stamp"
    backup_dir="$MACLAB_STATE_DIR/template-backups/$LINUX_TEMPLATE_KIND/$backup_stamp"
    backup_manifest="$backup_dir/${manifest:t}"
    platform_has_vm "$backup_name"
    local backup_status=$?
    (( backup_status != 2 )) || linux_template_reject "Tart inventory could not be read"
    (( backup_status == 1 )) || linux_template_reject "Linux replacement backup already exists: $backup_name"
    /bin/mkdir -p "${backup_dir:h}"
    /bin/mkdir "$backup_dir" \
      || linux_template_reject "Linux replacement backup directory already exists"
    /bin/cp "$manifest" "$backup_manifest" \
      || fail "BLOCKED: existing Linux template manifest could not be backed up" 2
    if [[ -n "$fixture_sha" && -f "$sample" ]]; then
      /bin/cp "$sample" "$backup_dir/fixture-amd64.deb" || fail "BLOCKED: cannot back up the x64 fixture" 2
    fi
    "$binary" clone "$LINUX_TEMPLATE_NAME" "$backup_name" \
      || fail "BLOCKED: existing Linux template could not be cloned to a recoverable backup" 2
    "$binary" delete "$LINUX_TEMPLATE_NAME" \
      || fail "BLOCKED: existing Linux template could not be retired after backup" 2
  else
    (( final_status == 1 )) || linux_template_reject "final Linux template already exists"
  fi
  "$binary" clone "$LINUX_TEMPLATE_STAGING_NAME" "$LINUX_TEMPLATE_NAME" \
    || {
      if [[ -n "$backup_name" ]]; then
        "$binary" clone "$backup_name" "$LINUX_TEMPLATE_NAME" >/dev/null 2>&1 || true
      fi
      fail "BLOCKED: could not finalize the Linux template clone; the prior template backup was retained" 2
    }
  if [[ -n "$fixture_sha" ]]; then
    /bin/mv "$LINUX_TEMPLATE_SAMPLE_TMP" "$sample" || fail "BLOCKED: cannot publish the verified x64 fixture" 2
    typeset -g LINUX_TEMPLATE_SAMPLE_TMP=""
  fi
  /bin/mv "$manifest_partial" "$manifest" \
    || fail "BLOCKED: verified Linux template manifest could not be activated" 2
  "$binary" delete "$LINUX_TEMPLATE_STAGING_NAME" \
    || fail "BLOCKED: could not delete the Linux staging template" 2
  linux_template_release_reservation
  linux_template_release_command
  trap - EXIT INT TERM
  print -r -- "PASS: Linux template finalized"
  print -r -- "UI_PROOF=$LINUX_TEMPLATE_DIR/fixture.png"
  if [[ -n "$backup_name" ]]; then
    print -r -- "BACKUP_TEMPLATE=$backup_name"
    print -r -- "BACKUP_MANIFEST=$backup_manifest"
  fi
}

platform_stop_and_delete() {
  local run_id=$1 keep=${2:-false} vm label result binary exists_status running_status
  local -a reply
  recorded_tart_identity "$run_id" linux cleanup || return 2
  vm=$reply[1] label=$reply[2] result=$reply[3]
  binary=$(tart_bin) || return 1

  platform_has_vm "$vm"
  exists_status=$?
  (( exists_status != 2 )) || { print -u2 "Tart inventory could not be read before Linux teardown"; return 1; }
  if (( exists_status == 0 )); then
    "$MACLAB_LAUNCHCTL_BIN" disable "gui/$(id -u)/$label" >> "$result/cleanup.log" 2>&1 || true
    local grace=5
    [[ "$keep" != true ]] || grace=30
    "$binary" stop "$vm" --timeout "$grace" >> "$result/cleanup.log" 2>&1 || true
  fi
  "$MACLAB_LAUNCHCTL_BIN" remove "$label" >> "$result/cleanup.log" 2>&1 || true

  linux_vm_is_running "$vm"
  running_status=$?
  (( running_status != 2 )) || { print -u2 "Tart running state could not be verified"; return 1; }
  (( running_status != 0 )) || { print -u2 "Linux VM is still running after stop"; return 1; }
  [[ "$keep" == true ]] && return 0
  if (( exists_status == 0 )); then
    "$binary" delete "$vm" >> "$result/cleanup.log" 2>&1 || return 1
  fi
  platform_has_vm "$vm"
  exists_status=$?
  (( exists_status != 2 )) || { print -u2 "Tart inventory could not be read after Linux deletion"; return 1; }
  (( exists_status == 1 )) || { print -u2 "Linux VM still exists after deletion"; return 1; }
  return 0
}
