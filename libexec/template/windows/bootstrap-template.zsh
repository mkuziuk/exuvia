#!/bin/zsh
set -euo pipefail

typeset -gr MACLAB_HOME=${MACLAB_HOME:-${0:A:h:h:h:h}}
source "$MACLAB_HOME/config/pins.zsh"
: ${MACLAB_JQ_BIN:=/usr/bin/jq}
source "$MACLAB_HOME/libexec/windows-fusion.zsh"

action=${1:-}
(( $# > 0 )) && shift
platform=windows
replace=false
refresh=false
while (( $# )); do
  case "$1" in
    --platform)
      (( $# >= 2 )) || { print -u2 "--platform requires a value"; exit 64; }
      platform=$2
      shift 2
      ;;
    --replace)
      replace=true
      shift
      ;;
    --refresh)
      refresh=true
      shift
      ;;
    *) print -u2 -r -- "unknown argument: $1"; exit 64 ;;
  esac
done
[[ "$action" == prepare || "$action" == verify ]] || {
  print -u2 "usage: bootstrap-template.zsh prepare|verify [--platform windows] [--replace|--refresh]"
  exit 64
}
[[ "$platform" == windows ]] || { print -u2 "this template implementation supports Windows only"; exit 64; }
[[ "$replace" != true || "$refresh" != true ]] || {
  print -u2 "BLOCKED: --replace and --refresh are mutually exclusive"
  exit 64
}
[[ "$refresh" != true || "$action" == verify ]] || {
  print -u2 "BLOCKED: --refresh applies only to template verify"
  exit 64
}

source "$MACLAB_HOME/libexec/state-dir.zsh"
state_dir=$MACLAB_STATE_DIR
config_dir=${MACLAB_CONFIG_DIR:-$HOME/.config/maclab}
key=${MACLAB_SSH_KEY:-$config_dir/id_ed25519}
downloads_dir="$MACLAB_HOME/.tools/downloads"
template_state_dir="$state_dir/template-windows"
logs_dir="$template_state_dir/logs"
known_hosts=${MACLAB_TEMPLATE_KNOWN_HOSTS:-$template_state_dir/known_hosts}
active_parent="$state_dir/active"
active_dir="$active_parent/windows"
command_lock="$template_state_dir/command-lock"
command_owner="$action:$$"
command_claimed=false
template_lock_owner='template:windows'
reservation_claimed=false
reservation_must_persist=false
manifest="$state_dir/template-manifest-windows.json"
template_vmx="$state_dir/$MACLAB_WINDOWS_TEMPLATE_RELATIVE_VMX"
template_root="${template_vmx:h}"
vmrun=""
vmcli_bin=""
bootstrap_host=${MACLAB_BOOTSTRAP_HOST_BIN:-$MACLAB_HOME/bin/bootstrap-host}
windows_iso="$downloads_dir/$MACLAB_WINDOWS_ISO_FILENAME"
winapp_archive="$downloads_dir/$MACLAB_WINAPP_ARM64_FILENAME"
probe_root=""
probe_vmx=""
staging_parent=""
final_root=""
final_vmx=""

mkdir -p "$template_state_dir" "$logs_dir" "$active_parent"
[[ ! -L "$template_state_dir" && ! -L "$logs_dir" && ! -L "$active_parent" ]] || {
  print -u2 "BLOCKED: Windows template state paths must not be symlinks"
  exit 2
}
touch "$known_hosts"
chmod 600 "$known_hosts"

need() {
  [[ -x "$1" ]] || { print -u2 -r -- "BLOCKED: required host command is missing: $1"; exit 2; }
}
need /usr/bin/jq
need /usr/bin/shasum
need /usr/bin/stat
need /usr/bin/ssh
if [[ "$action" == prepare ]]; then
  need /usr/bin/hdiutil
  need /usr/bin/uuidgen
  need /usr/bin/perl
else
  need /usr/bin/scp
fi

release_command_lock() {
  local owner=""
  [[ "$command_claimed" == true ]] || return 0
  [[ -f "$command_lock/owner" ]] && owner=$(<"$command_lock/owner")
  if [[ -z "$owner" || "$owner" == "$command_owner" ]]; then
    /bin/rm -f "$command_lock/owner"
    /bin/rmdir "$command_lock" 2>/dev/null || true
  fi
  command_claimed=false
}

cleanup_probe() {
  [[ -n "$probe_root" ]] || return 0
  local expected="$template_state_dir/probes/probe-$$" process_output
  [[ "${probe_root:A}" == "${expected:A}" ]] || return 1
  if [[ -n "$probe_vmx" ]]; then
    if [[ -e "$probe_vmx" ]]; then
      if ! probe_confirmed_stopped; then
        windows_fusion_vmcli "$probe_vmx" Power Stop --opType requireSoft >/dev/null 2>&1 || true
        if ! probe_confirmed_stopped; then
          windows_fusion_vmcli "$probe_vmx" Power Stop --opType hard >/dev/null 2>&1 || return 1
        fi
      fi
      probe_confirmed_stopped || return 1
      windows_fusion_clear_stopped_process "$probe_vmx" 10 >/dev/null 2>&1 || return 1
      windows_fusion_close_window "$probe_vmx" >> "$logs_dir/probe-lifecycle.log" 2>&1 ||
        print -u2 'Warning: could not verify the stopped Fusion probe window closed.'
    fi
    process_output=$(windows_fusion_vmx_processes "$probe_vmx") || return 1
    [[ -z "$process_output" ]] || return 1
  fi
  if [[ -e "$probe_root" || -L "$probe_root" ]]; then
    [[ -d "$probe_root" && ! -L "$probe_root" ]] || return 1
    /bin/rm -rf -- "$probe_root" || return 1
  fi
  [[ -z "$probe_vmx" || ( ! -e "$probe_vmx" && ! -L "$probe_vmx" ) ]] || return 1
  [[ ! -e "$probe_root" && ! -L "$probe_root" ]] || return 1
  if [[ -n "$probe_vmx" ]]; then
    process_output=$(windows_fusion_vmx_processes "$probe_vmx") || return 1
    [[ -z "$process_output" ]] || return 1
    probe_absent_from_running_inventory || return 1
  fi
  probe_root=""
  probe_vmx=""
}

probe_absent_from_running_inventory() {
  local line listing
  [[ -n "$probe_vmx" && -n "$vmrun" && -x "$vmrun" ]] || return 1
  listing=$("$vmrun" -T fusion list 2>/dev/null) || return 1
  while IFS= read -r line; do
    [[ "$line" == /* ]] || continue
    [[ "$line" != "$probe_vmx" && "${line:A}" != "${probe_vmx:A}" ]] || return 1
  done <<< "$listing"
  return 0
}

probe_confirmed_stopped() {
  local state
  [[ -n "$probe_vmx" ]] || return 1
  state=$(windows_fusion_power_state "$probe_vmx" 2>/dev/null) || return 1
  [[ "$state" == off ]]
}

# A failed build stays in place. Never release its platform reservation while
# the exact staging VM is still running, or if liveness cannot be proved.
staging_confirmed_stopped() {
  local stage=$1 vmx="$1/$MACLAB_WINDOWS_TEMPLATE_NAME.vmwarevm/$MACLAB_WINDOWS_TEMPLATE_NAME.vmx"
  local processes power
  [[ ! -L "$state_dir/templates" && ! -L "$state_dir/templates/windows" &&
     ! -L "$stage" && ! -L "${vmx:h}" && ! -L "$vmx" ]] || return 1
  processes=$(windows_fusion_vmx_processes "$vmx") || return 1
  [[ -z "$processes" ]] || return 1
  [[ -e "$vmx" ]] || return 0 # failure before VM creation
  windows_fusion_app_running || return 1
  power=$(windows_fusion_power_state "$vmx") || return 1
  [[ "$power" == off ]]
}

cleanup_process() {
  local cleanup_ok=true
  cleanup_probe || {
    cleanup_ok=false
    print -u2 "BLOCKED: Windows full-clone probe cleanup was not proven; reservation retained"
  }
  if [[ "$reservation_claimed" == true && -n "$staging_parent" ]] &&
      ! staging_confirmed_stopped "$staging_parent"; then
    reservation_must_persist=true
    print -u2 "BLOCKED: Windows staging shutdown was not proven; reservation retained"
  fi
  if [[ "$reservation_claimed" == true && "$reservation_must_persist" != true && "$cleanup_ok" == true ]]; then
    release_template_reservation
  fi
  release_command_lock
}
trap cleanup_process EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

claim_template_lock() {
  local owner="" stage
  # A fresh stage uses this same state root. Prove ps can represent the
  # configured paths before starting a VM whose exit we could not verify.
  windows_fusion_vmx_processes "$template_vmx" >/dev/null || exit 2
  if ! /bin/mkdir "$command_lock" 2>/dev/null; then
    [[ -f "$command_lock/owner" ]] && owner=$(<"$command_lock/owner") || owner=unknown
    print -u2 -r -- "BLOCKED: Windows template maintenance is already owned by $owner"
    exit 2
  fi
  command_claimed=true
  print -r -- "$command_owner" > "$command_lock/owner"

  if /bin/mkdir "$active_dir" 2>/dev/null; then
    print -r -- "$template_lock_owner" > "$active_dir/owner"
    reservation_claimed=true
  else
    [[ -f "$active_dir/owner" ]] && owner=$(<"$active_dir/owner")
    [[ "$owner" == "$template_lock_owner" ]] || {
      print -u2 -r -- "BLOCKED: Exuvia run ${owner:-unknown} owns the Windows VM lock"
      exit 2
    }
    reservation_claimed=true
  fi
  for stage in "$state_dir/templates/windows"/.staging-*(N); do
    staging_confirmed_stopped "$stage" || {
      reservation_must_persist=true
      print -u2 -r -- "BLOCKED: cannot prove the previous Windows stage is off at $stage; reservation retained"
      exit 2
    }
  done
}

release_template_reservation() {
  local owner=""
  [[ -f "$active_dir/owner" ]] && owner=$(<"$active_dir/owner")
  if [[ "$owner" == "$template_lock_owner" ]]; then
    /bin/rm -f "$active_dir/owner"
    /bin/rmdir "$active_dir" 2>/dev/null || true
  fi
  reservation_claimed=false
}

release_template_lock() {
  release_template_reservation
  release_command_lock
}

sha256() {
  /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

verify_input() {
  local path=$1 expected_hash=$2 expected_size=$3 actual_size
  [[ -f "$path" && ! -L "$path" ]] || { print -u2 -r -- "BLOCKED: pinned input is missing: $path"; exit 2; }
  actual_size=$(/usr/bin/stat -f %z "$path")
  [[ "$actual_size" == "$expected_size" ]] || { print -u2 -r -- "BLOCKED: pinned input size mismatch: $path"; exit 2; }
  [[ "$(sha256 "$path")" == "$expected_hash" ]] || { print -u2 -r -- "BLOCKED: pinned input checksum mismatch: $path"; exit 2; }
}

validate_template_vmx() {
  local expected="$state_dir/templates/windows/$MACLAB_WINDOWS_TEMPLATE_NAME.vmwarevm/$MACLAB_WINDOWS_TEMPLATE_NAME.vmx"
  [[ "$template_vmx" == "$expected" ]] || { print -u2 "BLOCKED: Windows template VMX path drifted"; exit 2; }
  [[ ! -L "$state_dir/templates" && ! -L "$state_dir/templates/windows" && \
     ! -L "$template_root" && ! -L "$template_vmx" ]] || {
    print -u2 "BLOCKED: Windows template path must not contain symlinks"
    exit 2
  }
  [[ -f "$template_vmx" ]] || { print -u2 -r -- "BLOCKED: Windows template VMX is missing: $template_vmx"; exit 2; }
}

template_is_running() {
  local line listing
  listing=$("$vmrun" -T fusion list 2>/dev/null) || return 2
  while IFS= read -r line; do
    [[ "$line" == /* ]] || continue
    [[ "${line:A}" == "${template_vmx:A}" ]] && return 0
  done <<< "$listing"
  return 1
}

# The pinned media stops at "Press any key to boot from CD or DVD". Nothing can
# answer it: vmcli's MKS sendKeySequence/sendKeyEvent parse and exit 0 but never
# reach a guest started headlessly, and when the prompt times out EFI falls
# through to the boot manager and no install happens. Microsoft ships
# efisys_noprompt.bin on the media for exactly this, so the question is removed
# rather than answered. The payload is otherwise byte-identical to the pinned
# ISO, and the rebuild is cached because it costs ~5GB and a minute.
build_windows_boot_iso() {
  local output="$template_state_dir/windows-noprompt.iso"
  local partial="$output.partial.$$"
  local mount="$template_state_dir/iso-mount.$$"
  local tree="$template_state_dir/iso-tree.$$"
  local mkisofs='/Applications/VMware Fusion.app/Contents/Library/mkisofs'
  if [[ -f "$output" ]]; then
    print -r -- "$output"
    return 0
  fi
  [[ -x "$mkisofs" ]] || { print -u2 "BLOCKED: Fusion's mkisofs is unavailable"; exit 2; }
  /bin/mkdir -p "$mount"
  /usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$windows_iso" \
    > "$logs_dir/boot-iso.log" 2>&1 \
    || { print -u2 "BLOCKED: the pinned Windows ISO could not be mounted"; exit 2; }
  /bin/rm -rf "$tree"
  /usr/bin/ditto "$mount" "$tree" >> "$logs_dir/boot-iso.log" 2>&1 || {
    /usr/bin/hdiutil detach "$mount" >/dev/null 2>&1 || true
    print -u2 "BLOCKED: the pinned Windows media could not be copied"
    exit 2
  }
  /usr/bin/hdiutil detach "$mount" >> "$logs_dir/boot-iso.log" 2>&1 || true
  /bin/rmdir "$mount" 2>/dev/null || true
  /bin/chmod -R u+w "$tree"
  [[ -f "$tree/efi/microsoft/boot/efisys_noprompt.bin" ]] || {
    /bin/rm -rf "$tree"
    print -u2 "BLOCKED: the pinned Windows media has no no-prompt EFI boot image"
    exit 2
  }
  # -UDF, not -udf: this is cdrtools, and install.wim is over 4GB so ISO9660
  # alone cannot carry it.
  "$mkisofs" -UDF -iso-level 4 -J -joliet-long -relaxed-filenames \
    -V CCCOMA_A64FRE_EN-US_DV6 \
    -eltorito-platform efi -no-emul-boot \
    -eltorito-boot efi/microsoft/boot/efisys_noprompt.bin \
    -o "$partial" "$tree" >> "$logs_dir/boot-iso.log" 2>&1 || {
      /bin/rm -rf "$tree" "$partial"
      print -u2 "BLOCKED: the no-prompt Windows boot ISO could not be built"
      exit 2
    }
  /bin/rm -rf "$tree"
  [[ -s "$partial" ]] || { print -u2 "BLOCKED: the no-prompt Windows boot ISO is empty"; exit 2; }
  /bin/mv "$partial" "$output"
  print -r -- "$output"
}

vmware_tools_iso() {
  local iso='/Applications/VMware Fusion.app/Contents/Library/isoimages/arm64/windows.iso'
  [[ -f "$iso" ]] || { print -u2 "BLOCKED: Fusion's ARM64 VMware Tools ISO is missing"; exit 2; }
  print -r -- "$iso"
}

build_tools_iso() {
  local staging="$template_state_dir/tools-staging.$$"
  local output="$template_state_dir/windows-template-tools.iso"
  local partial="$template_state_dir/windows-template-tools.partial.$$.iso"
  [[ "$staging" == "$template_state_dir/"* ]] || exit 2
  mkdir -p "$staging"
  /bin/cp "$key.pub" "$staging/id_ed25519.pub"
  # Windows Setup scans every attached volume's root for autounattend.xml, so
  # the answer file rides the same ISO as the payload it invokes.
  /bin/cp "$MACLAB_HOME/libexec/template/windows/autounattend.xml" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/template/windows/autounattend-provision.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/template/windows/service-windows.ps1" "$staging/"
  /bin/cp "$winapp_archive" "$staging/$MACLAB_WINAPP_ARM64_FILENAME"
  /bin/cp "$MACLAB_HOME/libexec/template/windows/prepare-guest.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/template/windows/verify-template.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/guest/windows/bridge-client.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/guest/windows/interactive-runner.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/guest/windows/install-artifact.ps1" "$staging/"
  /bin/cp "$MACLAB_HOME/libexec/guest/windows/provision-template.ps1" "$staging/guest-provision-template.ps1"
  /usr/bin/jq -n \
    --arg schema "$MACLAB_WINDOWS_PROVISION_SCHEMA" \
    --arg build_id "$build_id" --arg iso_build "$MACLAB_WINDOWS_ISO_BUILD" \
    --arg winapp_version "$MACLAB_WINAPP_VERSION" \
    --arg winapp_sha256 "$MACLAB_WINAPP_ARM64_SHA256" \
    --arg public_key_sha256 "$(sha256 "$key.pub")" \
    --arg provision_sha256 "$(windows_provision_payload_sha256)" \
    '{schema:$schema,build_id:$build_id,iso_build:$iso_build,winapp_version:$winapp_version,winapp_sha256:$winapp_sha256,public_key_sha256:$public_key_sha256,provision_sha256:$provision_sha256}' \
    > "$staging/bundle-manifest.json"
  /bin/rm -f "$partial"
  /usr/bin/hdiutil makehybrid -quiet -iso -joliet -default-volume-name MACLAB_WIN_TOOLS \
    -o "$partial" "$staging"
  [[ -s "$partial" ]] || { print -u2 "BLOCKED: Windows tools ISO was not created"; exit 2; }
  /bin/mv "$partial" "$output"
  /bin/rm -rf -- "$staging"
  print -r -- "$output"
}

# Builds beside the live template instead of on top of it.
#
# The replacement flow used to make a full clone of the current template first,
# so there was something to restore to. That cost 14-27GB per attempt, retained
# forever, to insure against a build that overwrote the only good image. Building
# somewhere else removes the exposure rather than insuring it: until the swap at
# the end, the live template is not touched at all, and a build that fails at any
# point leaves it exactly as it was.
#
# The staging VM's files carry the template's real names inside a staging
# directory, so activation is one directory rename and every internal reference —
# the nvram, the disk, the snapshot — stays correct without rewriting anything.
prepare_staging() {
  local parent="$state_dir/templates/windows"
  local -a existing
  mkdir -p "$parent"
  chmod 700 "$state_dir/templates" "$parent"
  [[ ! -L "$state_dir/templates" && ! -L "$parent" ]] || {
    print -u2 "BLOCKED: Windows template path must not contain symlinks"
    exit 2
  }
  # A leftover staging directory is a previous build that did not finish. It is
  # left in place deliberately — it holds that build's disk and VM state — but a
  # new build must not start beside it and guess which is which.
  existing=("$parent"/.staging-*(N))
  (( ${#existing} == 0 )) || {
    print -u2 -r -- "BLOCKED: an unfinished Windows template build is staged at ${existing[1]}; preserve it and the logs for diagnosis"
    exit 2
  }
  staging_parent="$parent/.staging-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  final_root="$template_root"
  final_vmx="$template_vmx"
  /bin/mkdir "$staging_parent" \
    || { print -u2 "BLOCKED: the Windows template staging directory could not be created"; exit 2; }
  chmod 700 "$staging_parent"
  # Build under the template's own names so activation is a rename, not a
  # rewrite: displayName, nvram, and the disk are all recorded relative to here.
  template_root="$staging_parent/${final_root:t}"
  template_vmx="$template_root/${final_vmx:t}"
  /bin/mkdir "$template_root" \
    || { print -u2 "BLOCKED: the Windows template staging VM directory could not be created"; exit 2; }
  chmod 700 "$template_root"
  print -r -- "STAGING=$template_vmx"
}

# Puts the finished build at the pinned path. Two renames, because macOS offers
# no atomic directory exchange from a shell; each is atomic on its own and the
# window between them is a single rename, with no copying at either step.
#
# The outgoing template is renamed aside rather than deleted. It is not a backup
# in the old sense — nothing is cloned and nothing is duplicated — but a rename
# costs nothing and a rebuild that turns out wrong should not be unrecoverable.
# It is reported, never pruned automatically.
activate_staging() {
  local retired=""
  [[ -n "$staging_parent" && -d "$template_root" ]] || {
    print -u2 "BLOCKED: the finished Windows template build is not where activation expects it"
    exit 2
  }
  await_vmx_process_exit \
    || { print -u2 "BLOCKED: the staged Windows template VM process did not exit before activation"; exit 2; }
  # Close the console opened by start_and_prove_running before the staging
  # path disappears. The existing live template can have the same title.
  if [[ $(windows_fusion_power_state "$template_vmx") == off ]]; then
    windows_fusion_close_window "$template_vmx" >> "$logs_dir/build.log" 2>&1 ||
      print -u2 'Warning: could not verify the stopped Fusion staging window closed.'
  fi
  if [[ -e "$final_root" ]]; then
    retired="$state_dir/template-retired/windows/$(date -u +%Y%m%dT%H%M%SZ)-$$"
    /bin/mkdir -p "${retired:h}" \
      || { print -u2 "BLOCKED: the retired Windows template directory could not be created"; exit 2; }
    /bin/mkdir "$retired" \
      || { print -u2 "BLOCKED: the retired Windows template directory already exists"; exit 2; }
    /bin/mv "$final_root" "$retired/${final_root:t}" \
      || { print -u2 "BLOCKED: the previous Windows template could not be moved aside"; exit 2; }
  fi
  if ! /bin/mv "$template_root" "$final_root"; then
    # The live path is empty at this point, so put the previous template back
    # rather than leaving the platform with no template at all.
    if [[ -n "$retired" && -d "$retired/${final_root:t}" ]]; then
      /bin/mv "$retired/${final_root:t}" "$final_root" || true
      /bin/rmdir "$retired" 2>/dev/null || true
    fi
    print -u2 "BLOCKED: the staged Windows template could not be activated"
    exit 2
  fi
  /bin/rmdir "$staging_parent" 2>/dev/null || true
  staging_parent=""
  template_root="$final_root"
  template_vmx="$final_vmx"
  [[ -f "$template_vmx" && ! -L "$template_vmx" ]] || {
    print -u2 "BLOCKED: the activated Windows template VMX is missing from its pinned path"
    exit 2
  }
  [[ -z "$retired" ]] || print -r -- "RETIRED_TEMPLATE=$retired/${final_root:t}"
}

prepare() {
  local build_id previous_ubr=0
  claim_template_lock
  if [[ "$replace" == true ]]; then
    [[ -f "$manifest" ]] || { print -u2 "BLOCKED: --replace requires the existing Windows template manifest"; exit 2; }
    previous_ubr=$(/usr/bin/jq -er --arg build "${MACLAB_WINDOWS_ISO_BUILD%.*}" '
      .guest.windows | select(.currentBuild == $build) | .ubr | select(type == "number" and . >= 0 and . == floor)
    ' "$manifest") || { print -u2 "BLOCKED: cannot establish the previous Windows update level"; exit 2; }
  else
    [[ ! -f "$manifest" ]] || { print -u2 "BLOCKED: finalized Windows template manifest already exists; use --replace to rebuild it"; exit 2; }
  fi
  "$bootstrap_host" --platform windows
  vmcli_bin=$(windows_fusion_vmcli_bin) || exit $?
  vmrun=$(windows_fusion_vmrun_bin) || exit $?
  windows_fusion_app_running || {
    print -u2 "BLOCKED: the VMware Fusion application is not running; vmcli reports a live VM as 'off' and cannot capture its console without it"
    exit 2
  }
  verify_input "$windows_iso" "$MACLAB_WINDOWS_ISO_SHA256" "$MACLAB_WINDOWS_ISO_SIZE"
  verify_input "$winapp_archive" "$MACLAB_WINAPP_ARM64_SHA256" "$MACLAB_WINAPP_ARM64_SIZE"
  [[ -f "$key" && -f "$key.pub" ]] || { print -u2 "BLOCKED: dedicated SSH key pair is missing"; exit 2; }
  if [[ -e "$template_vmx" ]]; then
    [[ "$replace" == true ]] || {
      print -u2 -r -- "BLOCKED: a Windows template VM already exists at $template_vmx; use --replace to rebuild it"
      exit 2
    }
    if template_is_running; then
      print -u2 "BLOCKED: the existing Windows template must be shut down before it is replaced"
      exit 2
    else
      local running_status=$?
      (( running_status == 1 )) || { print -u2 "BLOCKED: Fusion VM inventory could not be read"; exit 2; }
    fi
  fi
  build_id=$(/usr/bin/uuidgen)
  prepare_staging
  tools_iso=$(build_tools_iso)

  boot_iso=$(build_windows_boot_iso)
  tools_vmware_iso=$(vmware_tools_iso)

  write_template_vmx "$boot_iso" "$tools_iso" "$tools_vmware_iso"
  print -r -- "BUILDING=$template_vmx"

  build_start_epoch=$(date +%s)
  start_and_prove_running || exit 2

  # Require both a fresh provisioning and servicing receipt and a clean stop.
  await_guest_shutdown "$build_start_epoch" || {
    print -u2 "BLOCKED: the unattended Windows build did not complete and power itself off"
    exit 2
  }
  print -r -- "PROVISIONED=$template_vmx"

  detach_build_media

  "$vmcli_bin" "$template_vmx" Snapshot Take "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT" \
    >> "$logs_dir/build.log" 2>&1 \
    || { print -u2 "BLOCKED: the clean Windows snapshot could not be created"; exit 2; }
  snapshot_uid=$(windows_fusion_snapshot_uid "$template_vmx" "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT") \
    || { print -u2 "BLOCKED: the new clean Windows snapshot could not be resolved"; exit 2; }

  # Everything above happened beside the live template. Only now, with a guest
  # that provisioned itself, shut itself down, and holds the clean snapshot,
  # does the pinned path change.
  activate_staging

  release_template_lock
  print -r -- "PASS: Windows template built unattended"
  print -r -- "TEMPLATE_VMX=$template_vmx"
  print -r -- "SNAPSHOT=$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT"
  print -r -- "SNAPSHOT_UID=$snapshot_uid"
  print -r -- "Then run: $MACLAB_HOME/bin/exuvia template verify --platform windows"
}

# Starts the template VM through the Fusion application and proves it registered.
#
# `open` hands the bundle to Fusion exactly as double-clicking it would, and
# measured on this host it is the only entry point that reliably puts a VM this
# script just created into Fusion's inventory. `vmcli Power Start --soft` and
# `vmrun -T fusion start` both boot the guest but leave it unregistered, and an
# unregistered VM answers "off" to `Power query` and refuses `MKS
# SetGuestResolution` — which is the only way the pinned display can be set.
#
# Deliberately one attempt, not an escalation ladder. Trying the other entry
# points first means hard-stopping each failed attempt, and hard-stopping a
# running Windows Setup corrupts the install: the next boot re-enters Setup,
# finds the partial install, and stops on "you started an upgrade and booted
# from installation media" — a dialog no unattended build can answer. That is a
# self-inflicted, unrecoverable state, so this starts the way that works and
# fails loudly if it does not.
#
# The cost is one visible Fusion window for the length of the build. Template
# maintenance is a rare, deliberate operation, and the window is also the only
# console view into a guest that has no network yet.
start_and_prove_running() {
  local deadline
  /usr/bin/open "$template_vmx" >> "$logs_dir/build.log" 2>&1 || {
    print -u2 "BLOCKED: the Windows template VM could not be opened in VMware Fusion"
    return 2
  }
  await_vmx_process_started || {
    print -u2 "BLOCKED: no vmware-vmx process appeared for the Windows template VM"
    return 2
  }
  # Registration can lag the process by a few seconds, so poll rather than
  # sampling once.
  deadline=$(( SECONDS + 120 ))
  while (( SECONDS < deadline )); do
    if [[ $(windows_fusion_power_state "$template_vmx") == on ]]; then
      print -r -- "STARTED=running and registered with Fusion"
      return 0
    fi
    /bin/sleep 5
  done
  print -u2 "BLOCKED: the Windows template VM started but Fusion never registered it, so the pinned display cannot be set"
  return 2
}

await_vmx_process_started() {
  local deadline=$(( SECONDS + 120 ))
  while (( SECONDS < deadline )); do
    [[ -z $(windows_fusion_vmx_processes "$template_vmx") ]] || return 0
    /bin/sleep 5
  done
  return 1
}

# Accept exactly one completed servicing pass for this tools ISO. Keep the LTSC
# release, advance beyond the pinned media and never downgrade a replacement.
windows_update_receipt() {
  /usr/bin/jq -ces --arg id "$1" --arg iso "$MACLAB_WINDOWS_ISO_BUILD" --argjson previous "$2" '
    def count: type == "number" and . >= 0 and . == floor;
    select(length == 1) | .[0] |
    select(.stage == "2" and .state == "provisioned" and .build_id == $id and ($id | length > 0)) |
    .servicing |
    select(.source == "Windows Update" and .pending == 0 and .rebootRequired == false
      and .currentBuild == ($iso | split(".")[0])
      and (.ubr | count) and .ubr > ($iso | split(".")[1] | tonumber) and .ubr >= $previous
      and (.edition | type == "string" and length > 0)
      and (.checkedAt | type == "string" and length > 0)
      and (.installed | count) and (.restarts | count and . <= 6)
      and (.scans | count and . > 0 and . <= 16)) |
    {source,edition,currentBuild,ubr,installed,restarts,scans,pending,rebootRequired,checkedAt,build_id:$id}'
}

# Bound each command independently. A guest may restart between lease discovery
# and SSH. Retain the host key under the unique build ID across address changes.
build_ssh() {
  /usr/bin/perl -e 'alarm 15; exec @ARGV or exit 127' /usr/bin/ssh -F /dev/null -n -i "$key" \
    -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -o PreferredAuthentications=publickey \
    -o ConnectTimeout=5 -o HostKeyAlias="maclab-build-$build_id" -o UserKnownHostsFile="$known_hosts" \
    -o StrictHostKeyChecking=accept-new "admin@$1" "$2" 2>> "$logs_dir/build-ssh.log"
}

# Waits for the guest to power itself off. The build reboots at least twice on
# its own, so a transient "off" would be indistinguishable from completion if
# read once — this requires the state to hold across three consecutive reads.
#
# It must also see the guest running first. "Off" is the state of a VM that
# finished and of one that never started, and treating the second as the first
# is not a slow failure but a silent one: the build reports success in about a
# minute and snapshots a blank disk as the golden image. A VM that never reaches
# "on" is a failed build, so the running observation is required, not assumed.
#
# Every poll also captures the console. Nothing on the host can otherwise see
# inside an unattended Windows install: there is no network until VMware Tools
# supplies the driver and no SSH until provisioning installs it, so for most of
# the build a screenshot is the only channel the guest has. When a build stalls,
# these frames are the guest's own account of where it stopped; without them the
# only evidence is a timeout, which says nothing about the cause.
await_guest_shutdown() {
  local started_at=$1
  local deadline=$(( SECONDS + ${MACLAB_WINDOWS_BUILD_TIMEOUT_SECONDS:-9000} ))
  local shots="$logs_dir/build-console"
  local running stable=0 poll=0 observed_lease=false display_pinned=false mac="" identity shot_count=0
  local processes ip progress phase receipt="" candidate
  mkdir -p "$shots"
  while (( SECONDS < deadline )); do
    poll=$(( poll + 1 ))
    processes=$(windows_fusion_vmx_processes "$template_vmx") || return 1
    if [[ -n "$processes" ]]; then
      running=yes
    else
      running=no
    fi
    # Best effort: only possible while Fusion has the VM registered, and the
    # build must not depend on it. When it works these frames are the only view
    # into an unattended install that has no network and no SSH yet.
    if "$vmcli_bin" "$template_vmx" MKS captureScreenshot \
        "$(printf '%s/%04d.png' "$shots" "$poll")" >> "$logs_dir/build.log" 2>&1; then
      shot_count=$(( shot_count + 1 ))
    fi
    # Fusion writes ethernet0.generatedAddress into the VMX as it powers the VM
    # on, so the MAC does not exist yet when this loop starts. Resolve it lazily
    # rather than racing the first write.
    if [[ -z "$mac" ]] && identity=$(windows_fusion_vmx_identity "$template_vmx" 2>/dev/null); then
      IFS=$'\t' read -r mac _ <<< "$identity"
    fi
    if [[ "$running" == yes && -n "$mac" && -z "$receipt" ]] \
      && ip=$(windows_fusion_lease_ip "$mac" "$started_at" 2>/dev/null); then
      if [[ "$observed_lease" != true ]]; then
        observed_lease=true
        print -r -- "BUILD_NETWORK_UP=guest took a DHCP lease; VMware Tools is installed"
      fi
      if progress=$(build_ssh "$ip" "Get-Content -LiteralPath 'C:/ProgramData/maclab/windows-update.json' -Raw -ErrorAction Stop") \
        && phase=$(/usr/bin/jq -er --arg id "$build_id" 'select(.build_id == $id) | .state' <<< "$progress" 2>/dev/null); then
        print -r -- "BUILD_SERVICING=$(/usr/bin/jq -ac '{state,detail}' <<< "$progress")"
        case "$phase" in
          failed) print -u2 "BLOCKED: Windows provisioning or servicing failed in staging"; return 1 ;;
          waiting-for-display) display_pinned=false ;;
          provisioned)
            candidate=$(windows_update_receipt "$build_id" "$previous_ubr" <<< "$progress") || {
              print -u2 "BLOCKED: incomplete Windows Update receipt or Windows version regression"
              return 1
            }
            if [[ "$display_pinned" == true ]] && build_ssh "$ip" \
                "Set-Content -LiteralPath 'C:/Windows/Temp/maclab-serviced-$build_id' -Value 'ok' -ErrorAction Stop"; then
              receipt=$candidate
              print -r -- "BUILD_WINDOWS_UPDATE=$receipt"
            fi
            ;;
        esac
      fi
    fi
    # The pinned display can only be set from the host: the Tools resolution
    # plugin answers `vmcli MKS SetGuestResolution` but ignores the in-guest
    # VMwareResolutionSet, and the SVGA driver overrides the registry mode at
    # boot. A lease means Tools is up, so ask from here — repeatedly, because
    # the plugin is not ready the instant the guest gets an address. Windows
    # persists the mode, so once it takes it is captured by the snapshot.
    if [[ "$observed_lease" == true && "$display_pinned" != true ]]; then
      if "$vmcli_bin" "$template_vmx" MKS SetGuestResolution \
          "${MACLAB_WINDOWS_DISPLAY%x*}" "${MACLAB_WINDOWS_DISPLAY#*x}" >> "$logs_dir/build.log" 2>&1; then
        display_pinned=true
        print -r -- "BUILD_DISPLAY_PINNED=$MACLAB_WINDOWS_DISPLAY"
      fi
    fi
    print -r -- "BUILD_POLL=$poll RUNNING=$running NETWORK_SEEN=$observed_lease FRAMES=$shot_count ELAPSED=${SECONDS}s"
    if [[ "$running" == no ]]; then
      stable=$(( stable + 1 ))
      if (( stable >= 3 )); then
        # A guest that powered off without ever taking a DHCP lease never got
        # VMware Tools installed, so it cannot have run provisioning. Treating
        # that as a finished build is how a blank disk becomes a golden image.
        [[ "$observed_lease" == true ]] || {
          print -u2 "BLOCKED: the Windows template guest powered off without ever obtaining a DHCP lease, so VMware Tools and provisioning did not run"
          print -u2 -r -- "BUILD_CONSOLE_FRAMES=$shots ($shot_count captured)"
          return 1
        }
        # The display is a verification requirement, and this is the last moment
        # it can be set: the mode is only settable while the guest runs, and
        # Windows persists it into the snapshot taken next. Letting an unpinned
        # image through here just moves the failure to `verify`, where it costs
        # another full build to learn the same thing.
        [[ "$display_pinned" == true ]] || {
          print -u2 "BLOCKED: the Windows template guest powered off before its display was pinned to $MACLAB_WINDOWS_DISPLAY"
          print -u2 -r -- "BUILD_CONSOLE_FRAMES=$shots ($shot_count captured)"
          return 1
        }
        [[ -n "$receipt" ]] || {
          print -u2 "BLOCKED: Windows powered off without a verified Windows Update receipt"
          return 1
        }
        windows_fusion_app_running && [[ $(windows_fusion_power_state "$template_vmx") == off ]] || {
          print -u2 "BLOCKED: Fusion could not confirm the serviced Windows VM is powered off"
          return 1
        }
        ( setopt noclobber; print -r -- "$receipt" > "$template_root/windows-update.json" ) || return 1
        print -r -- "BUILD_CONSOLE_FRAMES=$shots ($shot_count captured)"
        return 0
      fi
    else
      stable=0
    fi
    /bin/sleep 20
  done
  print -u2 -r -- "BUILD_CONSOLE_FRAMES=$shots ($shot_count captured)"
  return 1
}

# Fusion rewrites the VMX as the guest powers off, so anything that edits the
# file has to wait for the owning vmware-vmx process to exit or the edit is
# silently clobbered.
await_vmx_process_exit() {
  local deadline=$(( SECONDS + 180 )) processes
  while (( SECONDS < deadline )); do
    processes=$(windows_fusion_vmx_processes "$template_vmx") || return 1
    [[ -n "$processes" ]] || return 0
    /bin/sleep 2
  done
  return 1
}

# The build-time optical devices must not survive into the golden image. Left
# attached, every clone made from it would depend on the 5GB no-prompt installer
# ISO and the tools ISO remaining on disk forever, and a clone that boots with
# Windows installation media attached is one boot-order surprise away from
# re-entering Setup.
detach_build_media() {
  local partial="$template_vmx.partial.$$"
  await_vmx_process_exit \
    || { print -u2 "BLOCKED: the Windows template VM process did not exit before its media was detached"; exit 2; }
  /bin/rm -f "$partial"
  /usr/bin/grep -Ev '^[[:space:]]*sata0:[0-9]+\.' "$template_vmx" > "$partial" \
    || { print -u2 "BLOCKED: the Windows template VMX could not be rewritten without its build media"; exit 2; }
  # The generated MAC and BIOS UUID Fusion wrote during the build are what IP
  # discovery matches a DHCP lease against, so prove they survived the rewrite
  # rather than assuming a line filter preserved them.
  /usr/bin/grep -Eq '^[[:space:]]*nvme0:0\.fileName[[:space:]]*=' "$partial" \
    && /usr/bin/grep -Eq '^[[:space:]]*ethernet0\.generatedAddress[[:space:]]*=' "$partial" \
    && /usr/bin/grep -Eq '^[[:space:]]*uuid\.bios[[:space:]]*=' "$partial" \
    || { print -u2 "BLOCKED: the rewritten Windows template VMX lost its disk or generated network identity"; /bin/rm -f "$partial"; exit 2; }
  ! /usr/bin/grep -Eq '^[[:space:]]*sata0:[0-9]+\.' "$partial" \
    || { print -u2 "BLOCKED: build media remains attached to the Windows template VMX"; /bin/rm -f "$partial"; exit 2; }
  /bin/mv "$partial" "$template_vmx"
  windows_fusion_vmx_identity "$template_vmx" >/dev/null \
    || { print -u2 "BLOCKED: the detached Windows template VMX no longer yields a usable network identity"; exit 2; }
  print -r -- "BUILD_MEDIA_DETACHED=$template_vmx"
}

# No vTPM and no encryption, which is the whole point: Fusion mandates
# encryption for a virtual TPM, and that single requirement is what forced a
# Keychain password into every clone, power and snapshot call. Windows 11
# enforces TPM only during setup, and the answer file bypasses that check.
write_template_vmx() {
  local boot_iso=$1 maclab_iso=$2 vmware_iso=$3
  "$vmcli_bin" Disk Create -f "$template_root/Virtual Disk.vmdk" -a lsilogic \
    -s "${MACLAB_WINDOWS_TEMPLATE_DISK_SIZE:-64GB}" -t 1 >> "$logs_dir/build.log" 2>&1 \
    || { print -u2 "BLOCKED: the Windows template disk could not be created"; exit 2; }
  cat > "$template_vmx" <<VMXEOF
.encoding = "UTF-8"
config.version = "8"
virtualHW.version = "22"
displayName = "$MACLAB_WINDOWS_TEMPLATE_NAME"
guestOS = "arm-windows11-64"
firmware = "efi"
nvram = "$MACLAB_WINDOWS_TEMPLATE_NAME.nvram"
bios.bootOrder = "hdd,cdrom"
bios.hddOrder = "nvme0:0"
numvcpus = "4"
cpuid.coresPerSocket = "1"
memsize = "8192"
mks.enable3d = "FALSE"
svga.graphicsMemoryKB = "8388608"
svga.autodetect = "FALSE"
svga.maxWidth = "1440"
svga.maxHeight = "900"
pciBridge4.present = "TRUE"
pciBridge4.virtualDev = "pcieRootPort"
pciBridge4.functions = "8"
pciBridge5.present = "TRUE"
pciBridge5.virtualDev = "pcieRootPort"
pciBridge5.functions = "8"
pciBridge6.present = "TRUE"
pciBridge6.virtualDev = "pcieRootPort"
pciBridge6.functions = "8"
pciBridge7.present = "TRUE"
pciBridge7.virtualDev = "pcieRootPort"
pciBridge7.functions = "8"
vmci0.present = "TRUE"
hpet0.present = "TRUE"
tools.syncTime = "TRUE"
tools.upgrade.policy = "upgradeAtPowerCycle"
nvme0.present = "TRUE"
nvme0:0.present = "TRUE"
nvme0:0.fileName = "Virtual Disk.vmdk"
sata0.present = "TRUE"
sata0:0.present = "TRUE"
sata0:0.deviceType = "cdrom-image"
sata0:0.fileName = "$boot_iso"
sata0:0.startConnected = "TRUE"
sata0:1.present = "TRUE"
sata0:1.deviceType = "cdrom-image"
sata0:1.fileName = "$maclab_iso"
sata0:1.startConnected = "TRUE"
sata0:2.present = "TRUE"
sata0:2.deviceType = "cdrom-image"
sata0:2.fileName = "$vmware_iso"
sata0:2.startConnected = "TRUE"
ethernet0.present = "TRUE"
ethernet0.connectionType = "nat"
ethernet0.addressType = "generated"
ethernet0.virtualDev = "vmxnet3"
ethernet0.linkStatePropagation.enable = "TRUE"
usb.present = "TRUE"
ehci.present = "TRUE"
usb_xhci.present = "TRUE"
floppy0.present = "FALSE"
sound.present = "FALSE"
VMXEOF
  [[ -f "$template_vmx" ]] || { print -u2 "BLOCKED: the Windows template VMX was not written"; exit 2; }
}

# The elevated local provisioning task checks WUA. An OpenSSH logon can be
# denied access to that COM class. Read both servicing keys on the clone and
# return no receipt if a key cannot be inspected or a restart is pending.
clone_update_check() {
  /usr/bin/tr '\n' ' ' <<'CHECK'
try {
  $ErrorActionPreference = 'Stop';
  $wu = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update';
  $cbs = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing';
  if (($wu.GetSubKeyNames() -contains 'RebootRequired') -or ($cbs.GetSubKeyNames() -contains 'RebootPending')) {
    throw 'Windows servicing still requires a reboot';
  };
  Get-Content -LiteralPath 'C:/ProgramData/maclab/windows-update.json' -Raw;
} catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
CHECK
}

verify() {
  local receipt_file="$template_root/windows-update.json" servicing=null build_id=""
  local -a ssh_options
  claim_template_lock
  if [[ "$replace" == true ]]; then
    [[ -f "$manifest" ]] \
      || { print -u2 "BLOCKED: --replace re-verifies a replaced Windows template; no existing manifest is recorded"; exit 2; }
  elif [[ "$refresh" == true ]]; then
    [[ -f "$manifest" ]] \
      || { print -u2 "BLOCKED: --refresh re-proves an already verified Windows template; none is recorded"; exit 2; }
  else
    [[ ! -f "$manifest" ]] || { print -u2 "BLOCKED: finalized Windows template manifest already exists; use --replace to rebuild it, or --refresh to re-prove it unchanged"; exit 2; }
  fi
  "$bootstrap_host" --platform windows
  vmrun=$(windows_fusion_vmrun_bin) || exit $?
  windows_fusion_vmcli_bin >/dev/null || exit $?
  validate_template_vmx
  verify_input "$windows_iso" "$MACLAB_WINDOWS_ISO_SHA256" "$MACLAB_WINDOWS_ISO_SIZE"
  verify_input "$winapp_archive" "$MACLAB_WINAPP_ARM64_SHA256" "$MACLAB_WINAPP_ARM64_SIZE"
  snapshot_uid=$(windows_fusion_snapshot_uid "$template_vmx" "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT") \
    || { print -u2 "BLOCKED: pinned clean Windows snapshot is missing or inaccessible"; exit 2; }
  if [[ "$refresh" == true ]]; then
    # --refresh re-proves the image already recorded, so the snapshot identity
    # must be the one in the manifest. A changed UID is a different image and
    # belongs in the replacement flow.
    recorded_snapshot_uid=$(/usr/bin/jq -r '.snapshot_uid // ""' "$manifest")
    [[ -n "$recorded_snapshot_uid" && "$snapshot_uid" == "$recorded_snapshot_uid" ]] \
      || { print -u2 "BLOCKED: the Windows snapshot UID no longer matches the recorded manifest; that is a replacement, not a refresh"; exit 2; }
  fi
  # There is deliberately no check that the snapshot UID differs from a previous
  # one. That check existed to prove a reprovisioned VM was not the old image
  # still in place, which was a real risk when replacement rebuilt the template
  # in situ. `prepare` now builds a separate VM and activates it, so a
  # replacement's snapshot belongs to a VM that did not exist before and its UID
  # has nothing meaningful to be compared against.
  if template_is_running; then
    reservation_must_persist=true
    print -u2 "BLOCKED: Windows template must be shut down before verification"
    exit 2
  else
    template_running_status=$?
    (( template_running_status == 1 )) || { print -u2 "BLOCKED: Fusion VM inventory could not be read"; exit 2; }
  fi

  # A full clone retains the staged SSH host key even when DHCP assigns a
  # different address. Only legacy snapshots predate the build alias.
  ssh_options=(-i "$key" -o BatchMode=yes -o ConnectTimeout=8 -o UserKnownHostsFile="$known_hosts")
  if [[ "$refresh" == true && ! -e "$receipt_file" && ! -L "$receipt_file" ]] \
      && /usr/bin/jq -e '.guest.windows.servicing == null' "$manifest" >/dev/null; then
    ssh_options+=(-o StrictHostKeyChecking=accept-new)
  else
    [[ -f "$receipt_file" && ! -L "$receipt_file" ]] || {
      print -u2 "BLOCKED: Windows template servicing receipt is missing or unsafe"
      exit 2
    }
    build_id=$(/usr/bin/jq -ers '
      select(length == 1) | .[0].build_id |
      select(type == "string" and length == 36 and test("^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"))
    ' "$receipt_file") || { print -u2 "BLOCKED: Windows template build identity is invalid"; exit 2; }
    ssh_options+=(-F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=none -o PreferredAuthentications=publickey \
      -o HostKeyAlias="maclab-build-$build_id" -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes)
  fi

  mkdir -p "$template_state_dir/probes"
  [[ ! -L "$template_state_dir/probes" ]] || {
    print -u2 "BLOCKED: Windows template probe directory must not be a symlink"
    exit 2
  }
  existing_probes=("$template_state_dir/probes"/*(N))
  (( ${#existing_probes} == 0 )) || {
    print -u2 "BLOCKED: a prior Windows full-clone probe requires cleanup before verification"
    exit 2
  }
  probe_root="$template_state_dir/probes/probe-$$"
  probe_vmx="$probe_root/maclab-windows-probe-$$.vmx"
  mkdir "$probe_root"
  clone_log="$logs_dir/full-clone-probe.log"
  if ! windows_fusion_vmcli "$template_vmx" Snapshot Clone "$snapshot_uid" "$probe_vmx" \
      "maclab-windows-probe-$$" > "$clone_log" 2>&1; then
    print -u2 "BLOCKED: Fusion could not create the Keychain-authorized full-clone probe"
    exit 2
  fi
  [[ -f "$probe_vmx" ]] || { print -u2 "BLOCKED: Fusion reported clone success without a probe VMX"; exit 2; }

  start_epoch=$(date +%s)
  windows_fusion_vmcli "$probe_vmx" Power Start --soft >> "$logs_dir/probe-lifecycle.log" 2>&1 || {
    print -u2 "BLOCKED: Windows full-clone probe did not start"
    exit 2
  }
  deadline=$(( SECONDS + 300 ))
  ip=""
  until ip=$(windows_fusion_dhcp_ip "$probe_vmx" "$template_vmx" "$start_epoch" 2>> "$logs_dir/probe-lifecycle.log"); do
    (( SECONDS < deadline )) || { print -u2 "BLOCKED: Windows full-clone probe received no guest IP"; exit 2; }
    /bin/sleep 2
  done

  deadline=$(( SECONDS + 300 ))
  until /usr/bin/ssh "${ssh_options[@]}" "admin@$ip" cmd.exe /d /c exit 0 >/dev/null 2>&1; do
    (( SECONDS < deadline )) || { print -u2 "BLOCKED: key-only Windows SSH did not become ready"; exit 2; }
    /bin/sleep 2
  done

  # Template verification deliberately does not stage run-time helpers. It
  # proves the image exactly as built; `up` proves the helpers it ships. Staging
  # them here also could not work: verify-template.ps1 names the baked
  # C:\ProgramData\maclab\bridge-client.ps1, and an OpenSSH session cannot
  # overwrite files the elevated provisioner created there.
  guest_json="$logs_dir/guest-verification.json"
  /usr/bin/scp "${ssh_options[@]}" -- \
    "$MACLAB_HOME/libexec/template/windows/verify-template.ps1" \
    "admin@$ip:/C:/Windows/Temp/maclab-verify-template.ps1" || {
      print -u2 "BLOCKED: current Windows template verifier could not be staged"
      exit 2
    }
  /usr/bin/ssh "${ssh_options[@]}" "admin@$ip" powershell.exe -NoLogo -NoProfile -NonInteractive \
    -ExecutionPolicy Bypass -File C:/Windows/Temp/maclab-verify-template.ps1 \
    > "$guest_json" 2> "$logs_dir/guest-verification.stderr.log" || {
      print -u2 "BLOCKED: Windows interactive template verification failed"
      exit 2
    }
  /usr/bin/jq -e \
    --argjson width "${MACLAB_WINDOWS_DISPLAY%x*}" \
    --argjson height "${MACLAB_WINDOWS_DISPLAY#*x}" \
    --arg version "$MACLAB_WINAPP_VERSION" '
      .success == true
      and .architecture == "ARM64"
      and .winappVersion == $version
      and .session.unlocked == true
      and .session.passwordExpires == false
      and .session.sessionId == .session.activeConsoleSessionId
      and (.session.user | ascii_downcase | endswith("\\admin"))
      and .display.width == $width and .display.height == $height
      and .lightTheme == true
      and .bridge.logonType == "InteractiveToken"
      and .bridge.localOnly == true and .bridge.oneShot == true
      and .bridge.pipeFirstInstance == true
      and .bridge.pipeRejectRemoteClients == true
      and .bridge.pipeInstances == 1
      and .uiProof.listWindows == true and .uiProof.inspect == true
      and .uiProof.click == true and .uiProof.sendKeys == true
      and .uiProof.markerObserved == true
      and .uiProof.nonblank == true
    ' "$guest_json" >/dev/null || { print -u2 "BLOCKED: Windows guest verification JSON is incomplete or drifted"; exit 2; }

  /usr/bin/scp "${ssh_options[@]}" -- \
    "admin@$ip:/C:/Windows/Temp/maclab-template-notepad.png" "$logs_dir/notepad.png" || {
      print -u2 "BLOCKED: Windows WinApp proof screenshot could not be pulled"
      exit 2
    }
  [[ -s "$logs_dir/notepad.png" ]] || { print -u2 "BLOCKED: Windows WinApp proof screenshot is empty"; exit 2; }

  # Older snapshots can still be re-proved without claiming they were serviced.
  # For a new build, compare the pre-snapshot receipt with the exact full clone
  # and its live Windows version before publishing any servicing provenance.
  if [[ -n "$build_id" ]]; then
    servicing=$(/usr/bin/ssh "${ssh_options[@]}" "admin@$ip" "$(clone_update_check)" \
      | windows_update_receipt "$build_id" 0) \
      && /usr/bin/jq -e --argjson proof "$servicing" --slurpfile saved "$receipt_file" '
        $saved == [$proof] and .windows.currentBuild == $proof.currentBuild and .windows.ubr == $proof.ubr
      ' "$guest_json" >/dev/null || {
        print -u2 "BLOCKED: Windows full clone did not confirm the serviced template build"
        exit 2
      }
  fi

  /usr/bin/ssh "${ssh_options[@]}" "admin@$ip" powershell.exe -NoLogo -NoProfile -NonInteractive \
    -Command 'Stop-Computer -Force' >/dev/null 2>&1 || {
      print -u2 "BLOCKED: Windows full-clone probe could not shut down cleanly"
      exit 2
    }
  deadline=$(( SECONDS + 60 ))
  while [[ -n $(windows_fusion_vmx_processes "$probe_vmx") ]]; do
    (( SECONDS < deadline )) || { print -u2 "BLOCKED: Windows full-clone probe did not finish shutdown"; exit 2; }
    /bin/sleep 1
  done

  probe_check="$probe_root"
  cleanup_probe
  [[ ! -e "$probe_check" ]] || { print -u2 "BLOCKED: Windows full-clone probe cleanup was not proven"; exit 2; }

  provision_hash=$(windows_provision_payload_sha256) \
    || { print -u2 "BLOCKED: Windows provisioning payload could not be hashed"; exit 2; }
  template_vmx_hash=$(windows_fusion_vmx_configuration_sha256 "$template_vmx") \
    || { print -u2 "BLOCKED: Windows template VMX configuration could not be fingerprinted"; exit 2; }
  manifest_partial="$manifest.partial.$$"
  /bin/rm -f "$manifest_partial"
  /usr/bin/jq -n \
    --arg template "$MACLAB_WINDOWS_TEMPLATE_NAME" \
    --arg vmx "$template_vmx" \
    --arg vmx_configuration_sha256 "$template_vmx_hash" \
    --arg snapshot "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT" \
    --arg snapshot_uid "$snapshot_uid" \
    --arg fusion_bundle_version "$(windows_fusion_bundle_version)" \
    --arg fusion_build "$(windows_fusion_bundle_build)" \
    --arg fusion_minimum "$MACLAB_FUSION_MIN_BUNDLE_VERSION" \
    --arg iso_release "$MACLAB_WINDOWS_ISO_RELEASE" \
    --arg iso_build "$MACLAB_WINDOWS_ISO_BUILD" \
    --arg iso_sha256 "$MACLAB_WINDOWS_ISO_SHA256" \
    --arg winapp_version "$MACLAB_WINAPP_VERSION" \
    --arg winapp_sha256 "$MACLAB_WINAPP_ARM64_SHA256" \
    --arg provision_schema "$MACLAB_WINDOWS_PROVISION_SCHEMA" \
    --arg provision_sha256 "$provision_hash" \
    --arg verified_at "$(date -u +%FT%TZ)" \
    --argjson servicing "$servicing" --slurpfile guest "$guest_json" '
      {
        platform:"windows", hypervisor:"fusion", template:$template,
        vmx:$vmx, vmx_configuration_sha256:$vmx_configuration_sha256,
        snapshot:$snapshot, snapshot_uid:$snapshot_uid,
        clone_strategy:"full", vmcli_full_clone_probe:"passed",
        fusion_bundle_version:$fusion_bundle_version, fusion_build:$fusion_build,
        fusion_minimum_required:$fusion_minimum,
        vtpm:false, encrypted:false,
        iso:{release:$iso_release,build:$iso_build,sha256:$iso_sha256},
        winapp:{version:$winapp_version,sha256:$winapp_sha256},
        provision:{schema:$provision_schema,sha256:$provision_sha256},
        guest:$guest[0], verified_at:$verified_at, vision_proof:"passed"
      } | if $servicing == null then . else .guest.windows.servicing = $servicing end
  ' > "$manifest_partial"
  [[ -s "$manifest_partial" ]] || { print -u2 "BLOCKED: Windows template manifest was not created"; exit 2; }
  [[ "$refresh" != true ]] || previous_verified_at=$(/usr/bin/jq -r '.verified_at // ""' "$manifest")
  /bin/mv "$manifest_partial" "$manifest"
  release_template_lock
  if [[ "$refresh" == true ]]; then
    print -r -- "PASS: Windows template re-proved unchanged"
    print -r -- "PREVIOUSLY_VERIFIED_AT=$previous_verified_at"
    print -r -- "SNAPSHOT_UID=$snapshot_uid"
  else
    print -r -- "PASS: Windows template finalized"
  fi
  print -r -- "MANIFEST=$manifest"
  print -r -- "VISION_PROOF=$logs_dir/notepad.png"
}

"$action"
