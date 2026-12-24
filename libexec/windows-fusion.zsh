#!/bin/zsh

windows_fusion_vmcli_bin() {
  local bundled='/Applications/VMware Fusion.app/Contents/Library/vmcli' discovered
  if [[ -n ${MACLAB_VMCLI_BIN:-} && -x "$MACLAB_VMCLI_BIN" ]]; then
    print -r -- "$MACLAB_VMCLI_BIN"
    return 0
  fi
  if [[ -x "$bundled" ]]; then
    print -r -- "$bundled"
    return 0
  fi
  discovered=$(command -v vmcli 2>/dev/null || true)
  [[ -n "$discovered" && -x "$discovered" ]] || {
    print -u2 -r -- 'BLOCKED: VMware Fusion vmcli is unavailable'
    return 2
  }
  print -r -- "$discovered"
}

windows_fusion_vmrun_bin() {
  local bundled='/Applications/VMware Fusion.app/Contents/Library/vmrun' discovered
  if [[ -n ${MACLAB_VMRUN_BIN:-} && -x "$MACLAB_VMRUN_BIN" ]]; then
    print -r -- "$MACLAB_VMRUN_BIN"
    return 0
  fi
  if [[ -x "$bundled" ]]; then
    print -r -- "$bundled"
    return 0
  fi
  discovered=$(command -v vmrun 2>/dev/null || true)
  [[ -n "$discovered" && -x "$discovered" ]] || {
    print -u2 -r -- 'BLOCKED: VMware Fusion vmrun inventory is unavailable'
    return 2
  }
  print -r -- "$discovered"
}

# The Windows golden VM has no vTPM and therefore no Fusion encryption, so vmcli
# needs no password on stdin. This used to stream a Keychain value into every
# clone, power, and snapshot call purely because Fusion mandates encryption for a
# virtual TPM; dropping the vTPM dropped the password with it.
windows_fusion_vmcli() {
  local vmx=$1 vmcli
  shift
  vmcli=$(windows_fusion_vmcli_bin) || return $?
  "$vmcli" "$vmx" "$@"
}

# vmcli and vmrun report on VMs the Fusion application has in its inventory, not
# on every vmware-vmx process on the host. With the application not running,
# `vmcli Power Start` still spawns a working guest, but `Power query` answers
# "off" for it, `MKS captureScreenshot` calls it offline, and `vmrun list`
# reports none running — so a live VM is indistinguishable from a stopped one.
# Every power, snapshot, and deletion proof in the harness rests on those two
# tools, so this is a hard prerequisite rather than a convenience.
windows_fusion_app_running() {
  local listing line
  listing=$(/bin/ps -axo command= 2>/dev/null) || return 1
  # Matched line by line rather than through `grep -q`: callers run under
  # `pipefail`, and grep -q exits at the first hit, which leaves ps killed by
  # SIGPIPE and the whole pipeline reporting 141 on success. Matching on the
  # bundle's executable suffix also keeps an application installed outside
  # /Applications valid, while the pattern's end anchor keeps a shell command
  # that merely mentions the path from counting as the application itself.
  while IFS= read -r line; do
    [[ "$line" == *"/VMware Fusion.app/Contents/MacOS/VMware Fusion" ]] && return 0
  done <<< "$listing"
  return 1
}

# Fusion is pinned to a floor, not to an exact build. An exact pin meant every
# Fusion auto-update blocked every Windows run until someone edited the pin,
# which is a standing outage with no security benefit: the harness depends on
# Fusion's capabilities, not on one build's identity. So the floor covers the
# features, and the probe below proves they are actually present.
windows_fusion_bundle_version() {
  local plist="${MACLAB_FUSION_APP:-/Applications/VMware Fusion.app}/Contents/Info.plist"
  [[ -f "$plist" ]] || return 1
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null
}

windows_fusion_bundle_build() {
  local plist="${MACLAB_FUSION_APP:-/Applications/VMware Fusion.app}/Contents/Info.plist"
  [[ -f "$plist" ]] || return 1
  /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null
}

# Dotted-numeric comparison. A version that is not purely dotted numerals is
# rejected rather than guessed at, because an unparseable version silently
# treated as "new enough" is the failure this is meant to prevent.
windows_fusion_version_at_least() {
  local have=$1 want=$2 index
  local -a have_parts want_parts
  # Regex rather than a glob: these run under whatever glob options the caller
  # set, and EXTENDED_GLOB is off in this harness.
  [[ "$have" =~ '^[0-9]+(\.[0-9]+)*$' && "$want" =~ '^[0-9]+(\.[0-9]+)*$' ]] || return 2
  have_parts=(${(s:.:)have})
  want_parts=(${(s:.:)want})
  for (( index = 1; index <= ${#want_parts}; index++ )); do
    local have_field=${have_parts[index]:-0}
    local want_field=${want_parts[index]}
    (( have_field > want_field )) && return 0
    (( have_field < want_field )) && return 1
  done
  return 0
}

# Proves the Fusion capabilities the harness actually uses, rather than trusting
# a version string to imply them. Everything here is something a Windows run
# would otherwise fail on later and less legibly.
windows_fusion_capabilities() {
  local version minimum=${MACLAB_FUSION_MIN_BUNDLE_VERSION:-26.0.0} vmcli vmrun listing module
  vmcli=$(windows_fusion_vmcli_bin) || return $?
  vmrun=$(windows_fusion_vmrun_bin) || return $?
  version=$(windows_fusion_bundle_version) || {
    print -u2 -r -- 'BLOCKED: VMware Fusion bundle metadata is missing'
    return 2
  }
  # Captured rather than read from $? inside an `if !` body, where $? is the
  # status of the negation and the unparseable case could never be reported.
  local compare_status=0
  windows_fusion_version_at_least "$version" "$minimum" || compare_status=$?
  if (( compare_status != 0 )); then
    if (( compare_status == 2 )); then
      print -u2 -r -- "BLOCKED: VMware Fusion reports an unparseable version: ${version:-unknown}"
    else
      print -u2 -r -- "BLOCKED: VMware Fusion $minimum or newer is required; found ${version:-unknown}"
    fi
    return 2
  fi
  # The modules every Windows lifecycle operation goes through. `vmcli <module>
  # --help` exits non-zero when the module is absent, which is what a Fusion
  # release that dropped or renamed one would look like.
  for module in Power Snapshot Disk MKS; do
    "$vmcli" "$module" --help >/dev/null 2>&1 || {
      print -u2 -r -- "BLOCKED: VMware Fusion vmcli does not expose the required $module module"
      return 2
    }
  done
  listing=$("$vmrun" -T fusion list 2>/dev/null) || {
    print -u2 -r -- 'BLOCKED: VMware Fusion vmrun could not read the running-VM inventory'
    return 2
  }
  [[ "$listing" == *'Total running VMs:'* ]] || {
    print -u2 -r -- 'BLOCKED: VMware Fusion vmrun inventory output is not in the expected form'
    return 2
  }
  windows_fusion_app_running || {
    print -u2 -r -- "BLOCKED: the VMware Fusion application is not running; vmcli reports a live VM as 'off' and vmrun lists none, so no power, snapshot, or deletion proof can be trusted"
    return 2
  }
  print -r -- "$version"
}

windows_fusion_snapshot_uid() {
  local vmx=$1 snapshot=$2 output
  output=$(windows_fusion_vmcli "$vmx" Snapshot query --format json) || return 2
  print -r -- "$output" | windows_fusion_probe snapshot-uid "$snapshot"
}

windows_fusion_power_state() {
  local vmx=$1 output line state=""
  output=$(windows_fusion_vmcli "$vmx" Power query) || return 2
  while IFS= read -r line; do
    line=${line%$'\r'}
    [[ "$line" == *PowerState:* ]] || continue
    [[ -z "$state" && ( "$line" == 'PowerState: on' || "$line" == 'PowerState: off' ) ]] || return 2
    state=${line#'PowerState: '}
  done <<< "$output"
  [[ -n "$state" ]] || return 2
  print -r -- "$state"
}

# Call only for a stopped, harness-created VM. Closing its console is optional
# and must never hold up VM deletion or quit the Fusion inventory service.
windows_fusion_close_window() {
  /usr/bin/perl -e 'alarm 3; exec @ARGV or exit 127' "${MACLAB_OSASCRIPT_BIN:-/usr/bin/osascript}" \
    -l JavaScript "$MACLAB_HOME/libexec/close-fusion-window.js" "${1:A}" </dev/null
}

windows_fusion_vmx_processes() {
  # A failed or truncated process listing cannot prove the VM stopped.
  setopt localoptions pipefail
  local vmx=$1 app=${MACLAB_FUSION_APP:-/Applications/VMware Fusion.app}
  /bin/ps -axww -o pid=,command= | /usr/bin/perl -e '
    my ($bundle, $vmx) = @ARGV;
    my $default = "/Applications/VMware Fusion.app";
    while (<STDIN>) {
      next unless /^\s*(\d+)\s+(.+)$/;
      my ($pid, $command) = ($1, $2);
      next unless $command =~ m{^(?:\Q$bundle\E|\Q$default\E)/Contents/Library/vmware-vmx(?:\s.+)?\s\Q$vmx\E$};
      print "$pid\n";
    }
  ' "${app:A}" "$vmx"
}

windows_fusion_clear_stopped_process() {
  local vmx=$1 timeout=${2:-10} state pid deadline pids original signal
  [[ "$timeout" == <1-> ]] || return 2
  for signal in TERM KILL; do
    # Never escalate on the strength of a PID observed before a sleep.
    # A new owner, a resumed guest, or a closed service breaks the proof.
    state=$(windows_fusion_power_state "$vmx") || return 2
    [[ "$state" == off ]] && windows_fusion_app_running || return 2
    pids=$(windows_fusion_vmx_processes "$vmx") || return 2
    [[ -n "$pids" ]] || return 0
    if [[ "$signal" == TERM ]]; then
      original=$pids
    else
      [[ "$pids" == "$original" ]] || return 2
      timeout=1
    fi
    for pid in "${(@f)pids}"; do
      [[ "$pid" == <1-> ]] || return 2
      /bin/kill "-$signal" "$pid" 2>/dev/null || true
    done
    deadline=$(( SECONDS + timeout ))
    while (( SECONDS < deadline )); do
      pids=$(windows_fusion_vmx_processes "$vmx") || return 2
      [[ -n "$pids" ]] || return 0
      [[ "$pids" == "$original" ]] || return 2
      /bin/sleep 1
    done
  done
  pids=$(windows_fusion_vmx_processes "$vmx") || return 2
  [[ -z "$pids" ]] || return 2
}

# Template maintenance uses the same VMX parser, lease policy and immutable
# provisioning digest as the functional controller.
windows_fusion_probe() {
  "$MACLAB_HOME/bin/exuvia" __fusion "$@" || return 1
}

windows_fusion_vmx_identity() { windows_fusion_probe identity "$@"; }
windows_fusion_vmx_configuration_sha256() { windows_fusion_probe vmx-hash "$@"; }
windows_provision_payload_sha256() { windows_fusion_probe provision-hash; }
windows_fusion_dhcp_ip() { windows_fusion_probe address "$@"; }
windows_fusion_lease_ip() { windows_fusion_probe lease "$@"; }
