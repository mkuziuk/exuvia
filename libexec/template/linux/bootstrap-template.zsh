#!/bin/zsh
# Private template entry point. The Rust controller passes the selected
# profile, validated action, replacement flag and staging flag. This file may
# also be sourced to test the template reservation and recovery functions.
if [[ $ZSH_EVAL_CONTEXT == toplevel ]]; then
  set -uo pipefail
  source "$MACLAB_HOME/config/pins.zsh"
  : ${MACLAB_JQ_BIN:=/usr/bin/jq}
fi

fail() {
  print -u2 -r -- "$1"
  exit ${2:-1}
}

tart_bin() {
  if [[ -n ${MACLAB_TART_BIN:-} && -x ${MACLAB_TART_BIN} ]]; then
    print -r -- "$MACLAB_TART_BIN"
    return
  fi
  local bundled="$MACLAB_HOME/.tools/tart-$MACLAB_TART_VERSION/tart.app/Contents/MacOS/tart"
  if [[ -x "$bundled" ]]; then
    print -r -- "$bundled"
    return
  fi
  local discovered
  discovered=$(command -v tart 2>/dev/null || true)
  [[ -n "$discovered" ]] || fail "BLOCKED: Tart is not installed; run $MACLAB_HOME/bin/bootstrap-host" 2
  print -r -- "$discovered"
}

typeset -gr MACLAB_LINUX_UI=${MACLAB_LINUX_UI:-/usr/local/bin/maclab-linux-ui}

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
  local binary ip uid health see_json os_release kernel architecture packages session_type resolution updated_at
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
  # A partially upgraded staging guest must never replace a usable image.
  updated_at=$(linux_template_ssh "$ip" /bin/bash -s -- /usr/local/libexec/maclab/updated-at <<'UPDATES'
set -euo pipefail
audit=$(/usr/bin/dpkg --audit)
[[ -z $audit ]] || { echo 'Unconfigured packages remain' >&2; exit 1; }
[[ ! -e /run/reboot-required ]] || { echo 'The guest still requires a reboot' >&2; exit 1; }
newest=$(printf '%s\n' /boot/vmlinuz-* | /usr/bin/sort -V | /usr/bin/tail -1)
[[ "$newest" == "/boot/vmlinuz-$(/usr/bin/uname -r)" ]] || { echo 'The latest installed kernel is not running' >&2; exit 1; }
/usr/bin/cat "$1"
UPDATES
  ) && [[ $updated_at =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' ]] \
    || fail "BLOCKED: Linux package update or booted kernel could not be verified" 2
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
    --arg packages "$packages" --arg updated_at "$updated_at" --arg verified_at "$(date -u +%FT%TZ)" --arg fixture "$fixture_sha" \
    '{template:$template,source:$source,tart_version:$tart_version,os_release:$os_release,kernel:$kernel,
      architecture:$architecture,session_type:$session_type,display:$display,packages:$packages,
      updated_at:$updated_at,verified_at:$verified_at,ui_proof:"passed"}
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

if [[ $ZSH_EVAL_CONTEXT == toplevel ]]; then
  [[ $# == 3 && $2 == (true|false) && $3 == (true|false) ]] || exit 64
  case "$1" in
    prepare) platform_template_prepare "$2" "$3" ;;
    verify) platform_template_verify "$2" ;;
    *) exit 64 ;;
  esac
fi
