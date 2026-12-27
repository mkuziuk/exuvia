#!/bin/zsh
# Private template entry point. The Rust controller passes the selected
# profile, validated action, replacement flag and staging flag. This file may
# also be sourced to test the template reservation and recovery functions.
if [[ $ZSH_EVAL_CONTEXT == toplevel ]]; then
  set -uo pipefail
  source "$EXUVIA_HOME/config/pins.zsh"
  : ${EXUVIA_JQ_BIN:=/usr/bin/jq}
fi

source "$EXUVIA_HOME/libexec/template/tart.zsh"

fail() {
  print -u2 -r -- "$1"
  exit ${2:-1}
}

tart_bin() {
  if [[ -n ${EXUVIA_TART_BIN:-} && -x ${EXUVIA_TART_BIN} ]]; then
    print -r -- "$EXUVIA_TART_BIN"
    return
  fi
  local bundled="$EXUVIA_HOME/.tools/tart-$EXUVIA_TART_VERSION/tart.app/Contents/MacOS/tart"
  if [[ -x "$bundled" ]]; then
    print -r -- "$bundled"
    return
  fi
  local discovered
  discovered=$(command -v tart 2>/dev/null || true)
  [[ -n "$discovered" ]] || fail "BLOCKED: Tart is not installed; run $EXUVIA_HOME/bin/bootstrap-host" 2
  print -r -- "$discovered"
}

typeset -gr EXUVIA_LINUX_UI=${EXUVIA_LINUX_UI:-/usr/local/bin/exuvia-linux-ui}

# Pick one immutable profile from new-run's recorded choice or an explicit
# template command. Both profiles share the Linux VM slot.
if [[ ${EXUVIA_SELECTED_LINUX_X64:-false} == true ]]; then
  typeset -gr LINUX_TEMPLATE_KIND=linux-x64 LINUX_TEMPLATE_FLAG=' --linux-x64'
  typeset -gr LINUX_TEMPLATE_NAME=$EXUVIA_LINUX_X64_TEMPLATE_NAME
  typeset -gr LINUX_TEMPLATE_STAGING_NAME=$EXUVIA_LINUX_X64_TEMPLATE_STAGING_NAME
  typeset -gra LINUX_RUNTIME_ARGS=(--rosetta=exuvia-rosetta)
else
  typeset -gr LINUX_TEMPLATE_KIND=linux LINUX_TEMPLATE_FLAG=''
  typeset -gr LINUX_TEMPLATE_NAME=$EXUVIA_LINUX_TEMPLATE_NAME
  typeset -gr LINUX_TEMPLATE_STAGING_NAME=$EXUVIA_LINUX_TEMPLATE_STAGING_NAME
  typeset -gra LINUX_RUNTIME_ARGS=()
fi
typeset -gr LINUX_TEMPLATE_MANIFEST="${EXUVIA_STATE_DIR:A}/template-manifest-$LINUX_TEMPLATE_KIND.json"

linux_env_prefix() {
  local uid=$1
  printf '%s\n' /usr/bin/env DISPLAY=:0 XAUTHORITY=/home/admin/.Xauthority \
    XDG_SESSION_TYPE=x11 XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
}

platform_has_vm() {
  local binary power
  binary=$(tart_bin) || return 2
  power=$(tart_template_power "$binary" "$1") || return 2
  [[ "$power" != absent ]]
}

linux_verified_manifest() {
  local manifest=$1 template=$2 kind=$3
  "$EXUVIA_JQ_BIN" -e \
    --arg template "$template" \
    --arg source "$EXUVIA_UBUNTU_SOURCE" \
    --arg tart "$EXUVIA_TART_VERSION" \
    --arg display "$EXUVIA_LINUX_DISPLAY" \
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
  typeset -g LINUX_TEMPLATE_DIR="$EXUVIA_STATE_DIR/template-$LINUX_TEMPLATE_KIND"
  typeset -g LINUX_TEMPLATE_KNOWN_HOSTS="$LINUX_TEMPLATE_DIR/known_hosts"
  typeset -g LINUX_TEMPLATE_LABEL="com.exuvia.template.$LINUX_TEMPLATE_KIND.staging"
  mkdir -p "$LINUX_TEMPLATE_DIR" "$EXUVIA_STATE_DIR/template-linux" "$EXUVIA_STATE_DIR/active"
  touch "$LINUX_TEMPLATE_KNOWN_HOSTS"
  chmod 600 "$LINUX_TEMPLATE_KNOWN_HOSTS"
}

linux_template_claim_lock() {
  [[ ! -L "$EXUVIA_STATE_DIR/active" && ! -L "$EXUVIA_STATE_DIR/active/linux" &&
     ! -L "$EXUVIA_STATE_DIR/template-linux" && ! -L "$EXUVIA_STATE_DIR/template-$LINUX_TEMPLATE_KIND" &&
     ! -L "$EXUVIA_STATE_DIR/template-linux/command-lock" && ! -L "$EXUVIA_STATE_DIR/template-linux/command-lock/owner" &&
     ! -L "$EXUVIA_STATE_DIR/template-$LINUX_TEMPLATE_KIND/known_hosts" ]] \
    || fail "BLOCKED: unsafe Linux template state directory" 2
  linux_template_paths
  typeset -g LINUX_TEMPLATE_LOCK_OWNER='template:linux'
  typeset -g LINUX_TEMPLATE_RESUMING=false
  typeset -g LINUX_TEMPLATE_COMMAND_OWNER="template-linux-command-$$"
  typeset -g LINUX_TEMPLATE_COMMAND_LOCK="$EXUVIA_STATE_DIR/template-linux/command-lock"
  if ! /bin/mkdir "$LINUX_TEMPLATE_COMMAND_LOCK" 2>/dev/null; then
    local command_owner=unknown
    [[ -f "$LINUX_TEMPLATE_COMMAND_LOCK/owner" ]] && command_owner=$(<"$LINUX_TEMPLATE_COMMAND_LOCK/owner")
    fail "BLOCKED: Linux template command $command_owner is already running" 2
  fi
  print -r -- "$LINUX_TEMPLATE_COMMAND_OWNER" > "$LINUX_TEMPLATE_COMMAND_LOCK/owner"
  # In zsh an EXIT trap installed here fires when this helper returns. Keep
  # the command lock through provisioning or verification in the caller.
  trap 'linux_template_release_command' EXIT
  local lock="$EXUVIA_STATE_DIR/active/linux" owner=unknown profile
  if ! /bin/mkdir "$lock" 2>/dev/null; then
    [[ -f "$lock/owner" && ! -L "$lock/owner" ]] && owner=$(<"$lock/owner")
    [[ "$owner" == "$LINUX_TEMPLATE_LOCK_OWNER" ]] || fail "BLOCKED: Linux run $owner owns the platform lock" 2
    [[ -f "$lock/profile" && ! -L "$lock/profile" ]] || fail "BLOCKED: missing or unsafe Linux template profile" 2
    profile=$(<"$lock/profile")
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
    (linux_template_stop "$binary" allow-absent) \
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
  print -r -- "${EXUVIA_SSH_KEY:t}.pub"
}

linux_template_release_reservation() {
  local lock="$EXUVIA_STATE_DIR/active/linux" owner=""
  [[ ! -L "$EXUVIA_STATE_DIR/active" && ! -L "$lock" && ! -L "$lock/owner" && -f "$lock/owner" ]] && owner=$(<"$lock/owner")
  if [[ -n ${LINUX_TEMPLATE_LOCK_OWNER:-} && "$owner" == "$LINUX_TEMPLATE_LOCK_OWNER" ]]; then
    /bin/rm -f "$lock/profile" "$lock/owner"
    /bin/rmdir "$lock" 2>/dev/null || true
  fi
}

linux_template_reject() {
  # Keep a pinned prepare-to-verify handoff on a mistyped retry.
  if [[ "$LINUX_TEMPLATE_RESUMING" != true ]]; then
    linux_template_release_reservation
  fi
  fail "BLOCKED: $1" 2
}

linux_template_ssh_args() {
  printf '%s\n' -i "$EXUVIA_SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 \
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
  "$EXUVIA_SSH_BIN" "${options[@]}" "admin@$ip" "$quoted"
}

linux_template_start() {
  local binary=$1 graphics=${2:-false}
  local -a args
  args=(run --no-audio --no-clipboard)
  [[ "$graphics" == true ]] || args+=(--no-graphics)
  args+=("${LINUX_RUNTIME_ARGS[@]}" "$LINUX_TEMPLATE_STAGING_NAME")
  tart_template_launch "$EXUVIA_LAUNCHCTL_BIN" "$LINUX_TEMPLATE_LABEL" "$LINUX_TEMPLATE_DIR" "$binary" "${args[@]}" || return 1
  typeset -g LINUX_TEMPLATE_VM_STARTED=true
  return 0
}

linux_template_stop() {
  local binary=$1
  # Let Ubuntu flush pending writes before unloading the process running Tart.
  "$binary" stop "$LINUX_TEMPLATE_STAGING_NAME" --timeout 120 >/dev/null 2>&1 || true
  "$EXUVIA_LAUNCHCTL_BIN" remove "$LINUX_TEMPLATE_LABEL" >/dev/null 2>&1 || true
  tart_template_wait_stopped "$binary" "$LINUX_TEMPLATE_STAGING_NAME" "${2:-}" || return 1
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
  "$binary" list --source local --format json | "$EXUVIA_JQ_BIN" -e \
    --arg staging "$staging" --arg backup "$backup" '
      type == "array" and all(.[]; .Name != $backup) and
      ([.[] | select(.Name == $staging)] | length == 1 and .[0].Running == false)
    ' >/dev/null || return 2
  "$binary" rename "$staging" "$backup" || return 2
  "$binary" list --source local --format json | "$EXUVIA_JQ_BIN" -e \
    --arg staging "$staging" --arg backup "$backup" '
      type == "array" and all(.[]; .Name != $staging) and
      ([.[] | select(.Name == $backup)] | length == 1 and .[0].Running == false)
    ' >/dev/null || return 2
  print -r -- "RETAINED_STAGING=$backup"
}

platform_template_prepare() {
  local replace=${1:-false} fresh_staging=${2:-false}
  "$EXUVIA_HOME/bin/bootstrap-host" --platform linux || fail "BLOCKED: Linux host bootstrap failed" 2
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
    local source_image=$EXUVIA_UBUNTU_SOURCE
    if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 && -f "$EXUVIA_STATE_DIR/template-manifest-linux.json" ]]; then
      if platform_has_vm "$EXUVIA_LINUX_TEMPLATE_NAME" &&
        linux_verified_manifest "$EXUVIA_STATE_DIR/template-manifest-linux.json" "$EXUVIA_LINUX_TEMPLATE_NAME" linux; then
        source_image=$EXUVIA_LINUX_TEMPLATE_NAME
      fi
    fi
    "$binary" clone "$source_image" "$LINUX_TEMPLATE_STAGING_NAME" \
      || fail "BLOCKED: could not clone the pinned Ubuntu image" 2
    # This is a new machine. Prior SSH keys on a recycled IP belong to the
    # earlier staging generation, never to the fresh clone.
    : > "$LINUX_TEMPLATE_KNOWN_HOSTS" || fail "BLOCKED: cannot initialize Linux staging host keys" 2
    "$binary" set "$LINUX_TEMPLATE_STAGING_NAME" --cpu 4 --memory 8192 \
      --display "$EXUVIA_LINUX_DISPLAY" --no-display-refit --random-mac \
      || fail "BLOCKED: could not configure the Linux staging VM" 2
  fi
  trap 'linux_template_command_cleanup' EXIT
  linux_template_start "$binary" false || fail "BLOCKED: could not start the Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$EXUVIA_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: Linux staging VM did not receive an IP" 2

  askpass=$(mktemp /tmp/exuvia-linux-askpass.XXXXXX)
  typeset -g LINUX_TEMPLATE_ASKPASS=$askpass
  linux_template_write_initial_askpass "$askpass"
  local -a password_args key_args
  password_args=(-o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
    -o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$LINUX_TEMPLATE_KNOWN_HOSTS")
  deadline=$(( SECONDS + EXUVIA_SSH_TIMEOUT_SECONDS ))
  while true; do
    if linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; then
      provisioning_uses_key=true
      key_args=("${(@f)$(linux_template_ssh_args)}")
      break
    fi
    if DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
      "$EXUVIA_SSH_BIN" "${password_args[@]}" "admin@$ip" /usr/bin/true </dev/null >/dev/null 2>&1; then
      break
    fi
    (( SECONDS < deadline )) || fail "BLOCKED: initial Linux SSH did not become ready" 2
    /bin/sleep 2
  done
  local item
  local -a provision_files=() provision_args
  provision_args=(/bin/bash /tmp/provision-template.sh "/tmp/$(linux_template_public_key_basename)"
    /tmp/exuvia-linux-ui.py /tmp/install-artifact.sh /tmp/type-secret.sh)
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    provision_files+=("$EXUVIA_HOME/libexec/template/linux/provision-x64.sh")
    provision_args+=(/tmp/provision-x64.sh)
  fi
  for item in "$EXUVIA_SSH_KEY.pub" \
    "$EXUVIA_HOME/libexec/guest/linux/provision-template.sh" \
    "$EXUVIA_HOME/libexec/guest/linux/exuvia-linux-ui.py" \
    "$EXUVIA_HOME/libexec/guest/linux/install-artifact.sh" \
    "$EXUVIA_HOME/libexec/guest/linux/type-secret.sh" "${provision_files[@]}"; do
    if [[ "$provisioning_uses_key" == true ]]; then
      "$EXUVIA_SCP_BIN" "${key_args[@]}" -- "$item" "admin@$ip:/tmp/${item:t}" \
        || fail "BLOCKED: could not transfer Linux provisioning input ${item:t}" 2
    else
      DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
        "$EXUVIA_SCP_BIN" "${password_args[@]}" -- "$item" "admin@$ip:/tmp/${item:t}" </dev/null \
        || fail "BLOCKED: could not transfer Linux provisioning input ${item:t}" 2
    fi
  done
  if [[ "$provisioning_uses_key" == true ]]; then
    linux_template_ssh "$ip" "${provision_args[@]}" \
      || fail "BLOCKED: Linux guest provisioning failed" 2
  else
    local remote_command="${(j: :)${(q)provision_args[@]}}"
    DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
      "$EXUVIA_SSH_BIN" "${password_args[@]}" "admin@$ip" "$remote_command" </dev/null \
      || fail "BLOCKED: Linux guest provisioning failed" 2
  fi

  linux_template_stop "$binary" || fail "BLOCKED: could not stop the provisioned Linux staging VM" 2
  linux_template_start "$binary" false || fail "BLOCKED: could not restart the provisioned Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$EXUVIA_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: provisioned Linux staging VM did not receive an IP" 2
  deadline=$(( SECONDS + EXUVIA_SSH_TIMEOUT_SECONDS ))
  until linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || fail "BLOCKED: key-only Linux SSH did not become ready" 2
    /bin/sleep 2
  done
  if DISPLAY=dummy SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$askpass" \
    "$EXUVIA_SSH_BIN" "${password_args[@]}" "admin@$ip" /usr/bin/true </dev/null >/dev/null 2>&1; then
    fail "BLOCKED: Linux template still accepts password SSH" 2
  fi
  /bin/rm -f "$askpass"
  typeset -g LINUX_TEMPLATE_ASKPASS=""
  linux_template_stop "$binary" || fail "BLOCKED: could not stop the Linux staging VM" 2
  linux_template_release_command
  trap - EXIT INT TERM
  print -r -- "PASS: Linux staging template provisioned"
  if [[ "$replace" == true ]]; then
    print -r -- "NEXT=$EXUVIA_HOME/bin/exuvia template verify --platform linux$LINUX_TEMPLATE_FLAG --replace"
  else
    print -r -- "NEXT=$EXUVIA_HOME/bin/exuvia template verify --platform linux$LINUX_TEMPLATE_FLAG"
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
  /bin/rm -f "$LINUX_TEMPLATE_DIR"/fixture-{launch,search,click,type,see}.json "$LINUX_TEMPLATE_DIR/fixture.png" \
    "$LINUX_TEMPLATE_DIR/linux-ui-health.json"
  trap 'linux_template_command_cleanup' EXIT
  linux_template_start "$binary" false || fail "BLOCKED: could not start the Linux staging VM" 2
  ip=$("$binary" ip "$LINUX_TEMPLATE_STAGING_NAME" --wait "$EXUVIA_VM_TIMEOUT_SECONDS") \
    || fail "BLOCKED: Linux staging VM did not receive an IP" 2
  local deadline=$(( SECONDS + EXUVIA_SSH_TIMEOUT_SECONDS ))
  until linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; do
    (( SECONDS < deadline )) || fail "BLOCKED: Linux staging SSH did not become ready" 2
    /bin/sleep 2
  done
  # A partially upgraded staging guest must never replace a usable image.
  updated_at=$(linux_template_ssh "$ip" /bin/bash -s -- /usr/local/libexec/exuvia/updated-at <<'UPDATES'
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
  deadline=$(( SECONDS + EXUVIA_SSH_TIMEOUT_SECONDS ))
  while true; do
    if health=$(linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" health --json \
      2> "$LINUX_TEMPLATE_DIR/linux-ui-health.stderr"); then
      break
    fi
    (( SECONDS < deadline )) || fail "BLOCKED: Linux UI health command did not become ready" 2
    /bin/sleep 2
  done
  print -r -- "$health" > "$LINUX_TEMPLATE_DIR/linux-ui-health.json"
  print -r -- "$health" | "$EXUVIA_JQ_BIN" -e '.data.profile_writable == true' >/dev/null \
    || fail "BLOCKED: Linux staging could not prove a writable /home/admin/.config as admin" 2
  print -r -- "$health" | "$EXUVIA_JQ_BIN" -e --arg display "$EXUVIA_LINUX_DISPLAY" \
    '.success == true and .data.atspi and .data.capture and .data.input and .data.session_type == "x11" and .data.resolution == $display' >/dev/null \
    || fail "BLOCKED: Linux UI health verification failed" 2
  local -a options
  options=("${(@f)$(linux_template_ssh_args)}")
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    local lib=/usr/local/libexec/exuvia sample="$LINUX_TEMPLATE_DIR/fixture-amd64.deb"
    proof=$(linux_template_ssh "$ip" "$lib/check-linux-x64") \
      && [[ "$proof" == exuvia-rosetta-x86_64 ]] || fail "BLOCKED: Linux translation failed after reboot" 2
    fixture="$lib/l3afpad"
    env_prefix+=(EXUVIA_RUN_ID=template-x64-proof)
    fixture_sha=$(linux_template_ssh "$ip" /usr/bin/sha256sum "$lib/fixture-amd64.deb" | /usr/bin/awk '{ print $1 }') \
      || fail "BLOCKED: could not read the x64 fixture checksum" 2
    typeset -g LINUX_TEMPLATE_SAMPLE_TMP
    LINUX_TEMPLATE_SAMPLE_TMP=$(mktemp "$sample.XXXXXX") || fail "BLOCKED: cannot stage x64 fixture" 2
    "$EXUVIA_SCP_BIN" "${options[@]}" -- "admin@$ip:$lib/fixture-amd64.deb" "$LINUX_TEMPLATE_SAMPLE_TMP" \
      && [[ "$fixture_sha" =~ '^[0-9a-f]{64}$' && "$fixture_sha" == "$(/usr/bin/shasum -a 256 "$LINUX_TEMPLATE_SAMPLE_TMP" | /usr/bin/awk '{ print $1 }')" ]] \
      || fail "BLOCKED: failed to verify the x64 fixture transfer" 2
  fi
  linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" app launch "exec:$fixture" --wait-until-ready --json \
    > "$LINUX_TEMPLATE_DIR/fixture-launch.json" || fail "BLOCKED: Linux UI fixture did not launch" 2
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    app=$("$EXUVIA_JQ_BIN" -er 'select(.success == true) | .data.app | select(ascii_downcase == "l3afpad")' \
      "$LINUX_TEMPLATE_DIR/fixture-launch.json") || fail "BLOCKED: unexpected x64 fixture application" 2
  fi
  local field window
  linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" search --role text --app "$app" --json \
    > "$LINUX_TEMPLATE_DIR/fixture-search.json" \
    && field=$("$EXUVIA_JQ_BIN" -er 'select(.success == true) | .data.element |
      select(.role == "text" and .is_actionable == true) | .id | select(test("^atspi:0(/[0-9]+)+$"))' \
      "$LINUX_TEMPLATE_DIR/fixture-search.json") \
    || fail "BLOCKED: Linux editor has no unique editable control" 2
  linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" click --element-id "$field" --app "$app" --json \
    > "$LINUX_TEMPLATE_DIR/fixture-click.json" \
    && "$EXUVIA_JQ_BIN" -e --arg field "$field" '.success == true and .data.action == "click" and .data.element_id == $field' \
      "$LINUX_TEMPLATE_DIR/fixture-click.json" >/dev/null \
    || fail "BLOCKED: Linux editor field did not receive focus" 2
  linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" type 'exuvia linux ui proof' --app "$app" --json \
    > "$LINUX_TEMPLATE_DIR/fixture-type.json" || fail "BLOCKED: Linux UI fixture input failed" 2
  see_json=$(linux_template_ssh "$ip" "${env_prefix[@]}" "$EXUVIA_LINUX_UI" see --app "$app" --json --path /tmp/exuvia-linux-proof.png) \
    || fail "BLOCKED: Linux UI fixture capture failed" 2
  print -r -- "$see_json" > "$LINUX_TEMPLATE_DIR/fixture-see.json"
  "$EXUVIA_JQ_BIN" -es 'length == 3 and all(.[]; .success == true)' \
    "$LINUX_TEMPLATE_DIR"/fixture-{launch,type,see}.json >/dev/null \
    || fail "BLOCKED: invalid Linux GUI proof" 2
  "$EXUVIA_SCP_BIN" "${options[@]}" -- "admin@$ip:/tmp/exuvia-linux-proof.png" "$LINUX_TEMPLATE_DIR/fixture.png" \
    || fail "BLOCKED: Linux UI proof could not be pulled" 2
  [[ -s "$LINUX_TEMPLATE_DIR/fixture.png" ]] || fail "BLOCKED: Linux fixture capture is empty" 2
  resolution=$(/usr/bin/sips -g pixelWidth -g pixelHeight "$LINUX_TEMPLATE_DIR/fixture.png" 2>/dev/null | \
    /usr/bin/awk '/pixelWidth/{w=$2}/pixelHeight/{h=$2}END{print w "x" h}')
  [[ "$resolution" == <1->x<1-> ]] || fail "BLOCKED: Linux fixture capture dimensions are unreadable" 2
  window=$("$EXUVIA_JQ_BIN" -er --arg app "$app" '
    .data | select(.app == $app and .image_path == "/tmp/exuvia-linux-proof.png") |
    .window_id | select(test("^atspi:0(/[0-9]+)+$"))' "$LINUX_TEMPLATE_DIR/fixture-see.json") \
    || fail "BLOCKED: Linux fixture window could not be identified" 2
  proof=$(linux_template_ssh "$ip" "${env_prefix[@]}" /usr/bin/python3 - "$app" "$window" \
    < "$EXUVIA_HOME/libexec/template/linux/verify-editor.py") \
    && [[ "$resolution" == "$proof" && "$resolution" == <2->x<2-> ]] \
    || fail "BLOCKED: Linux editor text or painted window could not be verified" 2
  if [[ "$LINUX_TEMPLATE_KIND" == linux-x64 ]]; then
    # Do not let an unsaved proof document hold up guest shutdown.
    linux_template_ssh "$ip" "${env_prefix[@]}" /usr/bin/systemctl --user stop exuvia-app-template-x64-proof.service \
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
    gdm3 at-spi2-core python3-gi libglib2.0-bin dbus-x11 scrot imagemagick xdotool x11-utils | /usr/bin/tr '\n' ';') \
    || fail "BLOCKED: Linux automation package versions could not be collected" 2
  session_type=x11
  linux_template_stop "$binary" || fail "BLOCKED: could not stop the verified Linux staging VM" 2

  local manifest_partial="$manifest.partial.$$"
  /bin/rm -f "$manifest_partial"
  "$EXUVIA_JQ_BIN" -n \
    --arg template "$LINUX_TEMPLATE_NAME" --arg source "$EXUVIA_UBUNTU_SOURCE" \
    --arg tart_version "$EXUVIA_TART_VERSION" --arg os_release "$os_release" --arg kernel "$kernel" \
    --arg architecture aarch64 --arg session_type "$session_type" --arg display "$EXUVIA_LINUX_DISPLAY" \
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
    backup_dir="$EXUVIA_STATE_DIR/template-backups/$LINUX_TEMPLATE_KIND/$backup_stamp"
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
