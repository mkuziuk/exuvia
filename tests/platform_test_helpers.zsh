#!/bin/zsh

# Shared setup for the VM-free cross-platform suites. The caller owns $temp and
# installs its own trap so failures leave no repository state behind.

platform_test_setup() {
  export MACLAB_HOME
  source "$MACLAB_HOME/config/pins.zsh"
  typeset -g mock_root="$temp/mock"
  typeset -g state="$temp/state"
  typeset -g results="$temp/results"
  typeset -g config="$temp/config"
  typeset -g repo="$temp/repo"
  mkdir -p "$mock_root" "$state" "$results" "$config" "$repo"
  export MACLAB_WINDOWS_TEMPLATE_VMX="${temp:A}/windows-template/maclab-windows-template.vmx"
  export MACLAB_WINDOWS_FUSION_SNAPSHOT="$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT"
  export MACLAB_WINDOWS_UI='C:\ProgramData\maclab\winapp.exe'
  export MACLAB_WINDOWS_BRIDGE_CLIENT='C:\ProgramData\maclab\bridge-client.ps1'
  export MACLAB_WINDOWS_INSTALLER='C:\ProgramData\maclab\install-artifact.ps1'
  export MACLAB_WINAPP_BIN='C:\ProgramData\maclab\winapp.exe'
  export MOCK_WINDOWS_SNAPSHOT="$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT"
  export MACLAB_VMWARE_NAT_LEASES="$mock_root/vmnet-dhcpd-vmnet8.leases"
  export MACLAB_VMWARE_NAT_DHCP_CONFIG="$mock_root/vmnet8-dhcpd.conf"
  mkdir -p "${MACLAB_WINDOWS_TEMPLATE_VMX:h}"
  print -r -- 'config.version = "8"' > "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'virtualHW.version = "22"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'displayName = "maclab-windows-template"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'firmware = "efi"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'guestOS = "arm-windows11-64"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'tools.syncTime = "TRUE"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'numvcpus = "2"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'memsize = "4096"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'nvme0:0.fileName = "Virtual Disk-000001.vmdk"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'nvme0:0.present = "TRUE"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.present = "TRUE"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.connectionType = "nat"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.addressType = "generated"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.generatedAddress = "00:50:56:aa:bb:01"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'uuid.bios = "11 11 11 11 11 11 11 11-11 11 11 11 11 11 11 11"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  print -r -- 'ethernet0.virtualDev = "vmxnet3"' >> "$MACLAB_WINDOWS_TEMPLATE_VMX"
  # Deliberately no vtpm.present and no encryption.* keys: the golden VM has
  # neither, and the configuration fingerprint no longer covers them.
  print -r -- 'lease 192.0.2.20 { starts 1 2020/01/01 00:00:00; ends 1 2020/01/01 01:00:00; hardware ethernet 00:50:56:aa:bb:cc; binding state active; }' \
    > "$MACLAB_VMWARE_NAT_LEASES"
  print -r -- 'subnet 192.0.2.0 netmask 255.255.255.0 { range 192.0.2.10 192.0.2.254; }' \
    > "$MACLAB_VMWARE_NAT_DHCP_CONFIG"
  print -r -- maclab-tahoe-v1 > "$mock_root/vms"
  print -r -- maclab-ubuntu-24.04-v1 >> "$mock_root/vms"
  print -r -- test-key > "$config/id_ed25519"
  print -r -- test-key-pub > "$config/id_ed25519.pub"
  export MOCK_PEEKABOO_VERSION="$MACLAB_PEEKABOO_VERSION"
  /usr/bin/jq -n --arg name "$MACLAB_TEMPLATE_NAME" --arg tart "$MACLAB_TART_VERSION" \
    --arg source "$MACLAB_TAHOE_SOURCE" --arg version "$MACLAB_PEEKABOO_VERSION" \
    --arg team "$MACLAB_PEEKABOO_TEAM_ID" \
    '{template:$name,source:$source,tart_version:$tart,peekaboo_version:$version,
      peekaboo_team_id:$team,vision_proof:"passed"}' > "$state/template-manifest.json"
  /usr/bin/jq -n \
    --arg template "$MACLAB_LINUX_TEMPLATE_NAME" \
    --arg source "$MACLAB_UBUNTU_SOURCE" \
    --arg tart "$MACLAB_TART_VERSION" \
    --arg display "$MACLAB_LINUX_DISPLAY" '{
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
    --arg template "$MACLAB_WINDOWS_TEMPLATE_NAME" \
    --arg vmx "$MACLAB_WINDOWS_TEMPLATE_VMX" \
    --arg vmx_configuration_sha256 "$(source "$MACLAB_HOME/libexec/windows-fusion.zsh"; windows_fusion_vmx_configuration_sha256 "$MACLAB_WINDOWS_TEMPLATE_VMX")" \
    --arg snapshot "$MACLAB_WINDOWS_TEMPLATE_SNAPSHOT" \
    --arg fusion_bundle_version "26.0.0" \
    --arg fusion_build "25388279" \
    --arg fusion_minimum "$MACLAB_FUSION_MIN_BUNDLE_VERSION" \
    --arg iso_release "$MACLAB_WINDOWS_ISO_RELEASE" \
    --arg iso_build "$MACLAB_WINDOWS_ISO_BUILD" \
    --arg iso_sha256 "$MACLAB_WINDOWS_ISO_SHA256" \
    --arg winapp "$MACLAB_WINAPP_VERSION" \
    --arg winapp_sha256 "$MACLAB_WINAPP_ARM64_SHA256" \
    --arg provision_schema "$MACLAB_WINDOWS_PROVISION_SCHEMA" \
    --arg provision_sha256 "$(
      source "$MACLAB_HOME/libexec/windows-fusion.zsh"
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
  git -C "$repo" config user.email maclab@example.invalid
  git -C "$repo" config user.name maclab
  touch "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm initial

  export MOCK_MACLAB_ROOT="$mock_root"
  export MACLAB_STATE_DIR="$state"
  export MACLAB_RESULTS_DIR="$results"
  export MACLAB_CONFIG_DIR="$config"
  export MACLAB_SSH_KEY="$config/id_ed25519"
  export MACLAB_KNOWN_HOSTS="$config/legacy-known-hosts"
  export MACLAB_TART_BIN="$MACLAB_HOME/tests/mocks/tart-platform"
  export MACLAB_SSH_BIN="$MACLAB_HOME/tests/mocks/ssh-linux"
  export MACLAB_SCP_BIN="$MACLAB_HOME/tests/mocks/scp-recording"
  export MACLAB_LAUNCHCTL_BIN="$MACLAB_HOME/tests/mocks/launchctl"
  export MACLAB_SECURITY_BIN="$MACLAB_HOME/tests/mocks/security"
  export MACLAB_VMRUN_BIN="$MACLAB_HOME/tests/mocks/vmrun"
  export MACLAB_VMCLI_BIN="$MACLAB_HOME/tests/mocks/vmcli"
  export MACLAB_OSASCRIPT_BIN=/usr/bin/true
  export MOCK_WINDOWS_VM_ROOT="${state:A}/vms/windows"
  export MACLAB_VM_TIMEOUT_SECONDS=1
  export MACLAB_SSH_TIMEOUT_SECONDS=1
  # Every readiness loop here runs at least one attempt and the mocks answer on
  # that attempt, so the only thing the production 180s default bought this
  # suite was two three-minute waits on the deliberately failing session gates.
  export MACLAB_SESSION_TIMEOUT_SECONDS=5
  export MACLAB_BRIDGE_TIMEOUT_SECONDS=1
  export MACLAB_UI_TIMEOUT_SECONDS=1
}

exuvia() {
  "$MACLAB_HOME/bin/exuvia" "$@"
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

# Tests that synthesize a running Windows session still need the same
# run-specific helper identities produced by a successful mock upload.
mock_windows_helpers() {
  local file=$(state_path "$1")
  /usr/bin/jq '
    .windows_runtime_helpers = (
      .run_id as $id | ["install-artifact.ps1","bridge-client.ps1","interactive-runner.ps1"]
      | map(. as $file | (. == "interactive-runner.ps1") as $fixed |
        {source:$file, placement:(if $fixed then "fixed" else "run-owned" end),
         guest_path:("C:\\ProgramData\\maclab\\" +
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
