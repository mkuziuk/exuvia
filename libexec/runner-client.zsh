#!/bin/zsh
# The controller retains repository identity, Keychain access, and evidence.
# Only VM lifecycle operations go through this versioned remote interface.

runner_target() {
  local platform=$1 file=${MACLAB_TARGETS_FILE:-$MACLAB_HOME/config/targets.json}
  "$MACLAB_JQ_BIN" -cse --arg platform "$platform" '
    select(length == 1) | .[0][$platform] |
    select(.host | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")) |
    select(if .host == "local" then
      (.hypervisor == (if $platform == "windows" then "fusion" else "tart" end)) and
      (.architecture == (if $platform == "linux" then "aarch64" else "arm64" end))
    else .hypervisor == "kvm" and .architecture == "x86_64" and $platform != "macos" end)
  ' "$file" || fail "BLOCKED: missing or invalid $platform execution target in $file" 2
}

runner_fingerprint() {
  python3 "$MACLAB_HOME/libexec/runner/kvm.py" --fingerprint
}

runner_call() {
  local host=$1 request=$2 output code
  [[ "$host" =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' && "$host" != local ]] \
    || fail "BLOCKED: invalid remote runner host" 2
  output=$(print -r -- "$request" | "${MACLAB_RUNNER_SSH_BIN:-/usr/bin/ssh}" \
    -T -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    "$host" 'exec .local/share/maclab/bin/maclab-runner')
  code=$?
  if (( code != 0 )) || ! print -r -- "$output" | "$MACLAB_JQ_BIN" -e \
      '.protocol == 1 and .success == true and (.result | type == "object")' >/dev/null 2>&1; then
    print -u2 -r -- "BLOCKED: runner $host failed: $output"
    return 2
  fi
  print -r -- "$output" | "$MACLAB_JQ_BIN" -c '.result'
}

runner_run_call() {
  local run_id=$1 action=$2 extra=${3:-'{}'} file request host
  file=$(require_state "$run_id")
  host=$(state_get "$run_id" execution_host)
  request=$("$MACLAB_JQ_BIN" -c --arg action "$action" --argjson extra "$extra" \
    '{protocol:1,action:$action,run_id:.run_id,platform:.platform,owner:.runner_owner} + $extra' "$file") || return 2
  local response
  response=$(runner_call "$host" "$request") || return 2
  print -r -- "$response" | "$MACLAB_JQ_BIN" -e --arg run_id "$run_id" \
    --arg owner "$(state_get "$run_id" runner_owner)" --arg platform "$(run_platform "$run_id")" \
    '.run_id == $run_id and .owner == $owner and .platform == $platform' >/dev/null \
    || { print -u2 'BLOCKED: runner response ownership mismatch'; return 2; }
  print -r -- "$response"
}

runner_lease() {
  # guest_ssh_args supplies the lease and IP from its validated KVM record.
  local run_id=$1 last=$2 ip=$3 now response runner_status
  [[ "$last" == <0-> ]] || return 2
  now=$(date +%s)
  (( now - last < 60 && now >= last )) && return 0
  response=$(runner_run_call "$run_id" state) || return 2
  runner_status=$(print -r -- "$response" | "$MACLAB_JQ_BIN" -r '.status')
  [[ "$runner_status" == starting || "$runner_status" == running ]] || {
    print -u2 -r -- "BLOCKED: remote guest has status $runner_status"; return 2;
  }
  print -r -- "$response" | "$MACLAB_JQ_BIN" -e --arg ip "$ip" '.ip == $ip' >/dev/null \
    || { print -u2 'BLOCKED: remote guest IP changed'; return 2; }
  state_set "$run_id" '.runner_lease_at = $now' --argjson now "$now"
}

runner_verify_artifact() {
  local run_id=$1 result=$2 destination=$3 expected actual
  [[ "$MACLAB_SELECTED_BACKEND" == kvm || "$MACLAB_SELECTED_LINUX_X64" == true ]] || return 0
  # Compare against the digest taken before SCP, even if the build replaces
  # the source path during transfer. Do not hash large packages twice.
  read -r expected _ < "$result/install/artifact.sha256" && [[ "$expected" =~ '^[0-9a-f]{64}$' ]] \
    || { print -u2 'BLOCKED: missing artifact checksum'; return 2; }
  if [[ "$MACLAB_SELECTED_PLATFORM" == windows ]]; then
    actual=$(_windows_guest_file_sha256 "$run_id" "$destination") || return 2
  else
    actual=$(remote_exec "$run_id" /usr/bin/sha256sum "$destination") || return 2
    actual=${actual%% *}
  fi
  [[ "$expected" == "$actual" ]] || { print -u2 'BLOCKED: artifact guest SHA-256 differs from the Mac source'; return 2; }
  "$MACLAB_JQ_BIN" -n --arg hash "$actual" --arg path "$destination" \
    '{verified:"guest-sha256-readback",sha256:$hash,guest_path:$path}' > "$result/install/transfer-proof.json" || return 2
  state_set "$run_id" '.artifact_transferred_sha256 = $hash' --arg hash "$actual"
}
