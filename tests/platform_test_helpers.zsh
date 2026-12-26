#!/bin/zsh

# Shared setup for the VM-free cross-platform suites. The caller owns $temp and
# installs its own trap so failures leave no repository state behind.

platform_test_setup() {
  export EXUVIA_HOME
  source "$EXUVIA_HOME/config/pins.zsh"
  typeset -g mock_root="$temp/mock"
  typeset -g state="$temp/state"
  typeset -g results="$temp/results"
  typeset -g config="$temp/config"
  typeset -g repo="$temp/repo"
  mkdir -p "$mock_root" "$state" "$results" "$config" "$repo"
  export EXUVIA_WINDOWS_TEMPLATE_VMX="${temp:A}/windows-template/exuvia-windows-template.vmx"
  export EXUVIA_WINDOWS_FUSION_SNAPSHOT="$EXUVIA_WINDOWS_TEMPLATE_SNAPSHOT"
  export EXUVIA_WINDOWS_UI='C:\ProgramData\exuvia\winapp.exe'
  export EXUVIA_WINDOWS_BRIDGE_CLIENT='C:\ProgramData\exuvia\bridge-client.ps1'
  export EXUVIA_WINDOWS_INSTALLER='C:\ProgramData\exuvia\install-artifact.ps1'
  export EXUVIA_WINAPP_BIN='C:\ProgramData\exuvia\winapp.exe'
  export MOCK_WINDOWS_SNAPSHOT="$EXUVIA_WINDOWS_TEMPLATE_SNAPSHOT"
  export EXUVIA_VMWARE_NAT_LEASES="$mock_root/vmnet-dhcpd-vmnet8.leases"
  export EXUVIA_VMWARE_NAT_DHCP_CONFIG="$mock_root/vmnet8-dhcpd.conf"
  mkdir -p "${EXUVIA_WINDOWS_TEMPLATE_VMX:h}"
  print -r -- 'config.version = "8"' > "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'virtualHW.version = "22"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'displayName = "exuvia-windows-template"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'firmware = "efi"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'guestOS = "arm-windows11-64"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'tools.syncTime = "TRUE"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'numvcpus = "2"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'memsize = "4096"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'nvme0:0.fileName = "Virtual Disk-000001.vmdk"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'nvme0:0.present = "TRUE"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.present = "TRUE"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.connectionType = "nat"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.addressType = "generated"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.generatedAddress = "00:50:56:aa:bb:01"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'uuid.bios = "11 11 11 11 11 11 11 11-11 11 11 11 11 11 11 11"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.virtualDev = "vmxnet3"' >> "$EXUVIA_WINDOWS_TEMPLATE_VMX"
  # Deliberately no vtpm.present and no encryption.* keys: the golden VM has
  # neither, and the configuration fingerprint no longer covers them.
  print -r -- 'lease 192.0.2.20 { starts 1 2020/01/01 00:00:00; ends 1 2020/01/01 01:00:00; hardware ethernet 00:50:56:aa:bb:cc; binding state active; }' \
    > "$EXUVIA_VMWARE_NAT_LEASES"
  print -r -- 'subnet 192.0.2.0 netmask 255.255.255.0 { range 192.0.2.10 192.0.2.254; }' \
    > "$EXUVIA_VMWARE_NAT_DHCP_CONFIG"
  print -r -- exuvia-tahoe-v1 > "$mock_root/vms"
  print -r -- exuvia-ubuntu-24.04-v1 >> "$mock_root/vms"
  print -r -- test-key > "$config/id_ed25519"
  print -r -- test-key-pub > "$config/id_ed25519.pub"
  export MOCK_PEEKABOO_VERSION="$EXUVIA_PEEKABOO_VERSION"
  /usr/bin/jq -n --arg name "$EXUVIA_TEMPLATE_NAME" --arg tart "$EXUVIA_TART_VERSION" \
    --arg source "$EXUVIA_TAHOE_SOURCE" --arg version "$EXUVIA_PEEKABOO_VERSION" \
    --arg team "$EXUVIA_PEEKABOO_TEAM_ID" \
    '{template:$name,source:$source,tart_version:$tart,peekaboo_version:$version,
      peekaboo_team_id:$team,vision_proof:"passed"}' > "$state/template-manifest.json"
  /usr/bin/jq -n \
    --arg template "$EXUVIA_LINUX_TEMPLATE_NAME" \
    --arg source "$EXUVIA_UBUNTU_SOURCE" \
    --arg tart "$EXUVIA_TART_VERSION" \
    --arg display "$EXUVIA_LINUX_DISPLAY" '{
    template:$template,
    source:$source,
    source_digest:($source | split("@")[-1]),
    tart_version:$tart,
    architecture:"aarch64",
    session_type:"x11",
    display:$display,
    vision_proof:"passed",
    ui_proof:"passed"
  }' > "$state/template-manifest-linux.json"
  /usr/bin/jq -n \
    --arg template "$EXUVIA_WINDOWS_TEMPLATE_NAME" \
    --arg vmx "$EXUVIA_WINDOWS_TEMPLATE_VMX" \
    --arg vmx_configuration_sha256 "$(source "$EXUVIA_HOME/libexec/windows-fusion.zsh"; windows_fusion_vmx_configuration_sha256 "$EXUVIA_WINDOWS_TEMPLATE_VMX")" \
    --arg snapshot "$EXUVIA_WINDOWS_TEMPLATE_SNAPSHOT" \
    --arg fusion_bundle_version "26.0.0" \
    --arg fusion_build "25388279" \
    --arg fusion_minimum "$EXUVIA_FUSION_MIN_BUNDLE_VERSION" \
    --arg iso_release "$EXUVIA_WINDOWS_ISO_RELEASE" \
    --arg iso_build "$EXUVIA_WINDOWS_ISO_BUILD" \
    --arg iso_sha256 "$EXUVIA_WINDOWS_ISO_SHA256" \
    --arg winapp "$EXUVIA_WINAPP_VERSION" \
    --arg winapp_sha256 "$EXUVIA_WINAPP_ARM64_SHA256" \
    --arg provision_schema "$EXUVIA_WINDOWS_PROVISION_SCHEMA" \
    --arg provision_sha256 "$(
      source "$EXUVIA_HOME/libexec/windows-fusion.zsh"
      windows_provision_payload_sha256
    )" '{
      platform:"windows",hypervisor:"fusion",template:$template,
      vmx:$vmx,vmx_configuration_sha256:$vmx_configuration_sha256,
      snapshot:$snapshot,snapshot_uid:"42",clone_strategy:"full",
      vmcli_full_clone_probe:"passed",vision_proof:"passed",
      fusion_bundle_version:$fusion_bundle_version,fusion_build:$fusion_build,
      fusion_minimum_required:$fusion_minimum,vtpm:false,encrypted:false,
      iso:{release:$iso_release,build:$iso_build,sha256:$iso_sha256},
      winapp:{version:$winapp,sha256:$winapp_sha256},
      provision:{schema:$provision_schema,sha256:$provision_sha256},
      guest:{success:true,architecture:"ARM64",vmwareToolsVersion:"13.0.0",
        bridge:{logonType:"InteractiveToken",localOnly:true,oneShot:true},
        uiProof:{listWindows:true,inspect:true,click:true,sendKeys:true,markerObserved:true,nonblank:true}}
    }' > "$state/template-manifest-windows.json"

  git -C "$repo" init -q
  git -C "$repo" config user.email exuvia@example.invalid
  git -C "$repo" config user.name exuvia
  touch "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm initial

  export MOCK_EXUVIA_ROOT="$mock_root"
  export EXUVIA_STATE_DIR="$state"
  export EXUVIA_RESULTS_DIR="$results"
  export EXUVIA_CONFIG_DIR="$config"
  export EXUVIA_SSH_KEY="$config/id_ed25519"
  export EXUVIA_KNOWN_HOSTS="$config/legacy-known-hosts"
  export EXUVIA_TART_BIN="$EXUVIA_HOME/tests/mocks/tart-platform"
  export EXUVIA_SSH_BIN="$EXUVIA_HOME/tests/mocks/ssh-linux"
  export EXUVIA_SCP_BIN="$EXUVIA_HOME/tests/mocks/scp-recording"
  export EXUVIA_LAUNCHCTL_BIN="$EXUVIA_HOME/tests/mocks/launchctl"
  export EXUVIA_SECURITY_BIN="$EXUVIA_HOME/tests/mocks/security"
  export EXUVIA_VMRUN_BIN="$EXUVIA_HOME/tests/mocks/vmrun"
  export EXUVIA_VMCLI_BIN="$EXUVIA_HOME/tests/mocks/vmcli"
  export EXUVIA_OSASCRIPT_BIN=/usr/bin/true
  export MOCK_WINDOWS_VM_ROOT="${state:A}/vms/windows"
  export EXUVIA_VM_TIMEOUT_SECONDS=1
  export EXUVIA_SSH_TIMEOUT_SECONDS=1
  # Every readiness loop here runs at least one attempt and the mocks answer on
  # that attempt, so the only thing the production 180s default bought this
  # suite was two three-minute waits on the deliberately failing session gates.
  export EXUVIA_SESSION_TIMEOUT_SECONDS=5
  export EXUVIA_BRIDGE_TIMEOUT_SECONDS=1
  export EXUVIA_UI_TIMEOUT_SECONDS=1
}

exuvia() {
  "$EXUVIA_HOME/bin/exuvia" "$@"
}

new_run_for() {
  local platform=$1 id=$2
  exuvia new-run --platform "$platform" --repo "$repo" --run-id "$id" \
    | /usr/bin/sed -n 's/^RUN_ID=//p'
}

state_path() {
  print -r -- "$state/runs/$1/state.json"
}

# Used only by fixtures that synthesize the running state without calling up.
mock_platform_owner() {
  mkdir -p "$state/active"
  mkdir "$state/active/$1"
  print -r -- "run:$2" > "$state/active/$1/owner"
}

mock_running_state() {
  local file=$1
  /usr/bin/jq --arg ip "${2:-192.0.2.20}" '
    .status = "running" | .ip = $ip | .start_requested_at = .started_at |
    .session = {vm_start_at:.started_at,
      guest:{ready_at:.started_at, architecture:.expected_architecture, guest_version:"fixture"}} |
    if .hypervisor == "kvm" then .runner_lease_at = 0 else . end
  ' "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
}

# Tests that synthesize a running Windows session still need the same
# run-specific helper identities produced by a successful mock upload.
mock_windows_helpers() {
  local file=$(state_path "$1")
  /usr/bin/jq '
    .windows_runtime_helpers = (
      .run_id as $id | ["install-artifact.ps1","bridge-client.ps1","interactive-runner.ps1"]
      | map(. as $file | (. == "interactive-runner.ps1") as $fixed |
        {source:$file, placement:(if $fixed then "fixed" else "run-owned" end),
         guest_path:("C:\\ProgramData\\exuvia\\" +
            (if $fixed then "" else "runs\\" + $id + "\\helpers\\" end) + $file),
         sha256:("a" * 64)}))' "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
}

# One complete PE32+ section with inert, zero-filled contents. The mock
# installer never executes it. The optional third argument models a DLL.
mock_pe() {
  python3 - "$@" <<'PY'
import struct, sys
from pathlib import Path

image = bytearray(1024)
image[:2] = b"MZ"
struct.pack_into("<I", image, 60, 64)
machine = {"arm64": 0xaa64, "x64": 0x8664}[sys.argv[2]]
flags = 0x2022 if sys.argv[3:] == ["dll"] else 0x0022
struct.pack_into("<4sHHIIIHH", image, 64, b"PE\0\0", machine, 1, 0, 0, 0, 240, flags)
opt = 88
struct.pack_into("<H2xI", image, opt, 0x20b, 512)
struct.pack_into("<IIQII", image, opt + 16, 4096, 4096, 0x140000000, 4096, 512)
struct.pack_into("<H6xH", image, opt + 40, 6, 6)
struct.pack_into("<II4xH", image, opt + 56, 8192, 512, 2)
struct.pack_into("<QQQQ4xI", image, opt + 72, 1 << 20, 4096, 1 << 20, 4096, 16)
struct.pack_into("<8sIIII12xI", image, opt + 240, b".text", 256, 4096, 512, 512, 0x60000020)
Path(sys.argv[1]).write_bytes(image)
PY
}

result_for() {
  /usr/bin/jq -r .result_dir "$(state_path "$1")"
}

expect_exit() {
  local expected=$1
  shift
  set +e
  "$@" >/dev/null 2>&1
  local actual=$?
  set -e
  [[ "$actual" == "$expected" ]] || {
    print -u2 -r -- "expected exit $expected, got $actual: $*"
    exit 1
  }
}

assert_file_contains() {
  local path=$1 expected=$2
  /usr/bin/grep -Fq -- "$expected" "$path" || {
    print -u2 -r -- "expected $path to contain: $expected"
    exit 1
  }
}
