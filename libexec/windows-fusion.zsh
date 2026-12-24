#!/bin/zsh

: ${MACLAB_VMWARE_NAT_LEASES:=/var/db/vmware/vmnet-dhcpd-vmnet8.leases}
: ${MACLAB_VMWARE_NAT_DHCP_CONFIG:=/Library/Preferences/VMware Fusion/vmnet8/dhcpd.conf}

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
  print -r -- "$output" | "$MACLAB_JQ_BIN" -er --arg snapshot "$snapshot" '
    [.snapshots[]? | select((.name // .displayName // "") == $snapshot)] as $matches
    | if ($matches | length) == 1
      then ($matches[0].uid // $matches[0].snapshotUID // empty)
      else empty
      end
  ' 2>/dev/null
}

windows_fusion_power_state() {
  local vmx=$1 output state count
  output=$(windows_fusion_vmcli "$vmx" Power query) || return 2
  count=$(print -r -- "$output" | /usr/bin/grep -Ec '^PowerState: (on|off)$' || true)
  [[ "$count" == 1 ]] || return 2
  state=$(print -r -- "$output" | /usr/bin/sed -nE 's/^PowerState: (on|off)$/\1/p')
  [[ "$state" == on || "$state" == off ]] || return 2
  print -r -- "$state"
}

# Call only for a stopped, harness-created VM. Closing its console is optional
# and must never hold up VM deletion or quit the Fusion inventory service.
windows_fusion_close_window() {
  /usr/bin/perl -e 'alarm 3; exec @ARGV or exit 127' "${MACLAB_OSASCRIPT_BIN:-/usr/bin/osascript}" \
    -l JavaScript "$MACLAB_HOME/libexec/close-fusion-window.js" "${1:A}" </dev/null
}

windows_fusion_vmx_processes() {
  local vmx=$1 vmware_vmx='/Applications/VMware Fusion.app/Contents/Library/vmware-vmx'
  /bin/ps -axo pid=,command= | /usr/bin/perl -e '
    my ($binary, $vmx) = @ARGV;
    while (<STDIN>) {
      next unless /^\s*(\d+)\s+(.+)$/;
      my ($pid, $command) = ($1, $2);
      next unless $command =~ /^\Q$binary\E(?:\s.+)?\s\Q$vmx\E$/;
      print "$pid\n";
    }
  ' "$vmware_vmx" "$vmx"
}

windows_fusion_clear_stopped_process() {
  local vmx=$1 timeout=${2:-10} state pid deadline pid_output
  local -a pids
  [[ "$timeout" == <1-> ]] || return 2
  state=$(windows_fusion_power_state "$vmx") || return 2
  [[ "$state" == off ]] || return 2
  pid_output=$(windows_fusion_vmx_processes "$vmx") || return 2
  pids=()
  [[ -z "$pid_output" ]] || pids=("${(@f)pid_output}")
  (( ${#pids} > 0 )) || return 0
  for pid in "${pids[@]}"; do
    [[ "$pid" == <1-> ]] || return 2
    /bin/kill -TERM "$pid" 2>/dev/null || true
  done
  deadline=$(( SECONDS + timeout ))
  while (( SECONDS < deadline )); do
    pid_output=$(windows_fusion_vmx_processes "$vmx") || return 2
    pids=()
    [[ -z "$pid_output" ]] || pids=("${(@f)pid_output}")
    (( ${#pids} == 0 )) && return 0
    /bin/sleep 1
  done
  for pid in "${pids[@]}"; do
    [[ "$pid" == <1-> ]] || return 2
    /bin/kill -KILL "$pid" 2>/dev/null || true
  done
  /bin/sleep 1
  pid_output=$(windows_fusion_vmx_processes "$vmx") || return 2
  pids=()
  [[ -z "$pid_output" ]] || pids=("${(@f)pid_output}")
  (( ${#pids} == 0 ))
}

windows_fusion_vmx_identity() {
  local vmx=$1
  [[ -f "$vmx" && ! -L "$vmx" ]] || return 1
  /usr/bin/perl -e '
    my ($file) = @ARGV;
    open my $fh, "<", $file or exit 1;
    my %wanted = map { $_ => 1 } qw(
      ethernet0.present ethernet0.connectionType ethernet0.addressType
      ethernet0.generatedAddress ethernet0.address uuid.bios
    );
    my %values;
    while (<$fh>) {
      next unless /^\s*([A-Za-z0-9.]+)\s*=\s*"([^"\r\n]*)"\s*$/;
      next unless $wanted{$1};
      exists $values{$1} and exit 1;
      $values{$1} = $2;
    }
    lc($values{"ethernet0.present"} // "") eq "true" or exit 1;
    lc($values{"ethernet0.connectionType"} // "") eq "nat" or exit 1;
    my $kind = lc($values{"ethernet0.addressType"} // "");
    my $mac = $kind eq "generated" ? $values{"ethernet0.generatedAddress"}
      : ($kind eq "static" || $kind eq "manual") ? $values{"ethernet0.address"} : undef;
    defined $mac or exit 1;
    $mac = lc $mac;
    $mac =~ /\A[0-9a-f]{2}(?::[0-9a-f]{2}){5}\z/ or exit 1;
    my $uuid = lc($values{"uuid.bios"} // "");
    $uuid =~ s/[ -]//g;
    $uuid =~ /\A[0-9a-f]{32}\z/ or exit 1;
    print "$mac\t$uuid\n";
  ' "$vmx"
}

windows_fusion_vmx_configuration_sha256() {
  local vmx=$1
  [[ -f "$vmx" && ! -L "$vmx" ]] || return 1
  /usr/bin/perl -e '
    my ($file) = @ARGV;
    my @keys = qw(
      config.version virtualHW.version displayName firmware guestOS tools.syncTime
      numvcpus memsize nvme0:0.fileName nvme0:0.present
      ethernet0.connectionType ethernet0.addressType ethernet0.virtualDev ethernet0.present
    );
    my %wanted = map { $_ => 1 } @keys;
    my %values;
    open my $fh, "<", $file or exit 1;
    while (<$fh>) {
      next unless /^\s*([^\s=]+)\s*=\s*"([^"\r\n]*)"\s*$/;
      next unless $wanted{$1};
      exists $values{$1} and exit 1;
      $values{$1} = $2;
    }
    for my $key (@keys) { exists $values{$key} or exit 1 }
    for my $key (sort @keys) {
      print "$key=$values{$key}\n";
    }
  ' "$vmx" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}

windows_fusion_dhcp_ip() {
  local vmx=$1 template_vmx=$2 started_at=$3 clone_identity template_identity mac clone_uuid template_mac template_uuid
  clone_identity=$(windows_fusion_vmx_identity "$vmx") || return 1
  template_identity=$(windows_fusion_vmx_identity "$template_vmx") || return 1
  IFS=$'\t' read -r mac clone_uuid <<< "$clone_identity"
  IFS=$'\t' read -r template_mac template_uuid <<< "$template_identity"
  [[ "$mac" != "$template_mac" && "$clone_uuid" != "$template_uuid" ]] || return 1
  windows_fusion_lease_ip "$mac" "$started_at"
}

# The lease lookup on its own, without the clone-versus-template distinctness
# check that guards a functional run. The template build needs this for its own
# MAC: a lease is the one milestone the host can observe without the guest's
# cooperation, and it cannot appear until VMware Tools supplies the vmxnet3
# driver, so it proves the build got past its first stage.
windows_fusion_lease_ip() {
  local mac=$1 started_at=$2
  local leases=$MACLAB_VMWARE_NAT_LEASES dhcp_config=$MACLAB_VMWARE_NAT_DHCP_CONFIG
  [[ "$started_at" == <1-> ]] || return 1
  # windows_fusion_vmx_identity is what parses and validates the MAC; this only
  # refuses an empty one so a caller cannot search the leases for nothing.
  [[ -n "$mac" ]] || return 1
  [[ -f "$leases" && ! -L "$leases" && -f "$dhcp_config" && ! -L "$dhcp_config" ]] || return 1
  /usr/bin/perl -MTime::Local=timegm -0777 -e '
    my ($mac, $started_at, $lease_file, $config_file) = @ARGV;
    open my $cfh, "<", $config_file or exit 1;
    local $/; my $config = <$cfh>;
    $config =~ /\brange\s+(\d{1,3}(?:\.\d{1,3}){3})\s+(\d{1,3}(?:\.\d{1,3}){3})\s*;/ or exit 1;
    my ($range_start, $range_end) = ($1, $2);
    my $ipnum = sub {
      my @octets = split /\./, $_[0];
      return undef unless @octets == 4 && !grep { $_ > 255 } @octets;
      return (($octets[0] * 256 + $octets[1]) * 256 + $octets[2]) * 256 + $octets[3];
    };
    my ($minimum, $maximum) = ($ipnum->($range_start), $ipnum->($range_end));
    defined $minimum && defined $maximum && $minimum <= $maximum or exit 1;
    open my $fh, "<", $lease_file or exit 1;
    my $data = <$fh>;
    my %last_by_ip;
    while ($data =~ /lease\s+(\d{1,3}(?:\.\d{1,3}){3})\s*\{(.*?)\}/sg) {
      $last_by_ip{$1} = $2;
    }
    my @matches;
    for my $ip (keys %last_by_ip) {
      my $body = $last_by_ip{$ip};
      next unless $body =~ /hardware\s+ethernet\s+\Q$mac\E\s*;/i;
      my @binding_states = $body =~ /(?:\A|[;\r\n])\s*binding\s+state\s+([a-z][a-z-]*)\s*;/ig;
      next if @binding_states > 1;
      next if @binding_states == 1 && lc($binding_states[0]) ne "active";
      my $number = $ipnum->($ip);
      next unless defined $number && $number >= $minimum && $number <= $maximum;
      next unless $body =~ /starts\s+\d\s+(\d{4})\/(\d{2})\/(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\s*;/;
      my $starts = eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
      next unless defined $starts && $starts >= ($started_at - 5);
      my $active = 0;
      if ($body =~ /ends\s+never\s*;/i) {
        $active = 1;
      } elsif ($body =~ /ends\s+\d\s+(\d{4})\/(\d{2})\/(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\s*;/) {
        my $ends = eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
        $active = defined $ends && $ends > time;
      }
      next unless $active;
      push @matches, $ip;
    }
    @matches == 1 or exit 1;
    print "$matches[0]\n";
  ' "$mac" "$started_at" "$leases" "$dhcp_config"
}
