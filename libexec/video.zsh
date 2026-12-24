#!/bin/zsh
# This module is loaded only for an explicitly recorded run. Use the same
# key-only guest transport and interactive desktop as the UI adapter.
video_preflight() {
  local encoder=${MACLAB_FFMPEG_BIN:-ffmpeg} encoders
  need_command python3
  need_command "$encoder"
  need_command "${MACLAB_FFPROBE_BIN:-ffprobe}"
  encoders=$("$encoder" -hide_banner -encoders 2>/dev/null) && [[ "$encoders" == *' libx264 '* ]] \
    || fail "BLOCKED: video recording requires ffmpeg with libx264" 2
}

video_start() {
  local run_id=$1 file bridge helpers metadata
  local -a capture
  file=$(require_state "$run_id") || return 2
  guest_ssh_args "$run_id" || return 2
  capture=("$MACLAB_SSH_BIN" -T "${GUEST_SSH_OPTIONS[@]}" "$GUEST_SSH_DEST")
  case "$MACLAB_SELECTED_PLATFORM:$MACLAB_SELECTED_BACKEND" in
    linux:tart) ;;
    macos:tart) capture+=("$MACLAB_REMOTE_PEEKABOO" "$MACLAB_REMOTE_BRIDGE") ;;
    windows:fusion)
      _windows_recorded_vmx "$run_id" >/dev/null || return 2
      helpers=$(_windows_run_helper_dir "$run_id") || return 2
      bridge=$(_windows_guest_helper_path "$run_id" bridge-client.ps1 "") || return 2
      # Use only the exact, hash-verified, run-scoped helper. No shell
      # wrapper may reinterpret the binary stdout from the console task.
      [[ "$bridge" == "$helpers"'\bridge-client.ps1' ]] || return 2
      capture+=("powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $bridge -Command maclab-video") ;;
    *) return 2 ;;
  esac
  metadata=$(python3 "$MACLAB_HOME/libexec/video.py" start "$file" "${capture[@]}") || return 2
  state_set "$run_id" '.video = $video' --argjson video "$metadata"
}

video_stop() {
  local run_id=$1 action=${2:-stop} metadata file
  file=$(require_state "$run_id") || return 2
  if ! metadata=$(python3 "$MACLAB_HOME/libexec/video.py" "$action" "$file"); then
    state_set "$run_id" '.video = {status:"failed"}'
    return 2
  fi
  state_set "$run_id" '.video = $video | if $video.status == "omitted" then .secret_bearing = true else . end' \
    --argjson video "$metadata"
}
