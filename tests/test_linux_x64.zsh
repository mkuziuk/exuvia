#!/bin/zsh
# Local Linux translation and template isolation, entirely behind host mocks.
set -euo pipefail
unset EXUVIA_TARGETS_FILE
typeset -gr EXUVIA_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/exuvia-linux-x64.XXXXXX)
trap '/bin/rm -rf "$temp"' EXIT INT TERM
source "$EXUVIA_HOME/tests/platform_test_helpers.zsh"
platform_test_setup
export EXUVIA_UI_TIMEOUT_SECONDS=5 EXUVIA_SSH_TIMEOUT_SECONDS=5
export EXUVIA_RUNNER_SSH_BIN=/usr/bin/false

# Exercise the guest installer with only its system desktop directory
# relocated. Stubs intercept package queries and every privileged operation.
export MOCK_DEB_ROOT="$temp/guest"
mkdir -p "$MOCK_DEB_ROOT/applications"
touch "$MOCK_DEB_ROOT/artifact.deb"
printf '%s\n' '[Desktop Entry]' 'Name=Fixture' 'Exec=fixture' > "$MOCK_DEB_ROOT/applications/fixture.desktop"
sed "s|/usr/share/applications/|$MOCK_DEB_ROOT/applications/|g" \
  "$EXUVIA_HOME/libexec/guest/linux/install-artifact.sh" > "$MOCK_DEB_ROOT/install.sh"
guest_install() {
  : > "$MOCK_DEB_ROOT/invocations"
  BASH_ENV="$EXUVIA_HOME/tests/mocks/linux-deb-env.bash" bash "$MOCK_DEB_ROOT/install.sh" "$MOCK_DEB_ROOT/artifact.deb" Fixture "$@"
}
for arch in arm64 all; do
  MOCK_DEB_ARCH=$arch guest_install >/dev/null
  [[ $(<"$MOCK_DEB_ROOT/invocations") == "/usr/bin/dpkg --install $MOCK_DEB_ROOT/artifact.deb" ]]
done
export MOCK_DEB_ARCH=amd64
guest_install --linux-x64 >/dev/null
[[ $(<"$MOCK_DEB_ROOT/invocations") == "/usr/bin/dpkg --install $MOCK_DEB_ROOT/artifact.deb" ]]
MOCK_DEB_SOLVABLE=no guest_install --linux-x64 >/dev/null
[[ $(<"$MOCK_DEB_ROOT/invocations") == "/usr/bin/apt-get install --yes --no-install-recommends --no-remove $MOCK_DEB_ROOT/artifact.deb" ]]
MOCK_DEB_SOLVABLE=no MOCK_DEB_SHA=different expect_exit 65 guest_install --linux-x64
[[ ! -s "$MOCK_DEB_ROOT/invocations" ]]
MOCK_DEB_VERSION=2.0 expect_exit 65 guest_install --linux-x64
expect_exit 65 guest_install
[[ ! -s "$MOCK_DEB_ROOT/invocations" ]]
unset MOCK_DEB_ARCH

new_translated() {
  exuvia new-run --platform linux --linux-x64 --repo "$repo" --run-id "$1" >/dev/null
}

for arch in arm64 amd64 all; do
  print -r -- "Architecture: $arch" > "$temp/control"
  /usr/bin/tar -czf "$temp/control.tar.gz" -C "$temp" control
  /usr/bin/tar -cf "$temp/$arch.deb" -C "$temp" control.tar.gz
done
# Header-only test inputs are inspected by file(1), never executed.
python3 - "$temp" <<'PY'
from pathlib import Path
import struct, sys
for arch, machine, magic in [('x64', 62, b'AI\x02'), ('arm64', 183, b'AI\x02'), ('elf', 62, b'')]:
    header = struct.pack('<16sHHIQQQIHHHHHH', b'\x7fELF\x02\x01\x01\x00' + magic,
                         3, machine, 1, 0, 0, 0, 0, 64, 56, 0, 64, 0, 0)
    (Path(sys.argv[1]) / (arch + '.AppImage')).write_bytes(header)
PY

# Test the actual guest's ELF and AppImage checks independently of the
# controller's preflight. sudo is the same logging stub as for the DEBs.
guest_image() {
  : > "$MOCK_DEB_ROOT/invocations"
  BASH_ENV="$EXUVIA_HOME/tests/mocks/linux-deb-env.bash" bash "$MOCK_DEB_ROOT/install.sh" "$temp/$1.AppImage" Fixture "${@:2}"
}
guest_image x64 --linux-x64 > "$temp/translated-image"
assert_file_contains "$temp/translated-image" 'ARCHITECTURE=x86_64'
assert_file_contains "$temp/translated-image" 'INSTALLED_APP=exec:/opt/exuvia/apps/Fixture.AppImage'
assert_file_contains "$MOCK_DEB_ROOT/invocations" "/usr/bin/install -m 0755 $temp/x64.AppImage /opt/exuvia/apps/Fixture.AppImage"
expect_exit 65 guest_image x64
[[ ! -s "$MOCK_DEB_ROOT/invocations" ]]
for rejected in arm64 elf; do
  expect_exit 65 guest_image "$rejected" --linux-x64
  [[ ! -s "$MOCK_DEB_ROOT/invocations" ]]
done
unset MOCK_DEB_ROOT

for platform in macos windows; do
  expect_exit 64 exuvia new-run --platform "$platform" --linux-x64 --repo "$repo" --run-id invalid
  expect_exit 64 exuvia template verify --platform "$platform" --linux-x64
done
print -r -- '{"linux":{"host":"mock.invalid","architecture":"x86_64","hypervisor":"kvm"}}' > "$temp/other.json"
EXUVIA_TARGETS_FILE="$temp/other.json" expect_exit 2 new_translated invalid
[[ ! -e "$(state_path invalid)" ]]
expect_exit 2 exuvia doctor --linux-x64
expect_exit 64 exuvia doctor --linux-x64 --all
expect_exit 64 exuvia template verify --platform linux --fresh-staging
expect_exit 64 exuvia template prepare --platform windows --fresh-staging

# Preserve only a stopped interrupted staging guest under its own reservation.
(
  typeset -g EXUVIA_SELECTED_LINUX_X64=true EXUVIA_JQ_BIN=/usr/bin/jq
  tart_bin() { print -r -- "$EXUVIA_TART_BIN"; }
  source "$EXUVIA_HOME/libexec/template/linux/bootstrap-template.zsh"
  stage=$LINUX_TEMPLATE_STAGING_NAME
  print -r -- "$stage" >> "$mock_root/vms"
  linux_template_claim_lock
  if linux_template_preserve_staging "$EXUVIA_TART_BIN"; then exit 1; fi
  linux_template_release_command
  linux_template_claim_lock
  if MOCK_TART_RUNNING_VM="$stage" linux_template_preserve_staging "$EXUVIA_TART_BIN"; then exit 1; fi
  if MOCK_TART_RENAME_FAIL=1 linux_template_preserve_staging "$EXUVIA_TART_BIN"; then exit 1; fi
  grep -Fxq "$stage" "$mock_root/vms"
  retained=$(linux_template_preserve_staging "$EXUVIA_TART_BIN")
  [[ "$retained" == "RETAINED_STAGING=$stage-interrupted-"* ]]
  grep -Fxq "${retained#*=}" "$mock_root/vms"
  if grep -Fxq "$stage" "$mock_root/vms"; then exit 1; fi
  linux_template_release_command
  linux_template_release_reservation
)

# No translated template can be activated without a real runtime and a
# verified copy of the amd64 proof package. Neither failure may affect ARM.
native="$state/template-manifest-linux.json"
manifest="$state/template-manifest-linux-x64.json"
cp "$native" "$temp/native.json"
print -r -- "$EXUVIA_LINUX_X64_TEMPLATE_STAGING_NAME" >> "$mock_root/vms"
verify=(exuvia template verify --platform linux --linux-x64)
MOCK_LINUX_UPDATED_AT=invalid expect_exit 2 "${verify[@]}"
[[ ! -e "$manifest" ]]
MOCK_LINUX_OLD_PROFILE=1 expect_exit 2 "${verify[@]}"
MOCK_LINUX_FAIL_PROFILE=1 expect_exit 2 "${verify[@]}"
[[ ! -e "$manifest" ]]
MOCK_X64_FAIL_RUNTIME=1 expect_exit 2 "${verify[@]}"
[[ ! -e "$manifest" && -e "$state/active/linux/owner" && ! -d "$state/template-linux/command-lock" ]]
[[ $(<"$state/active/linux/owner") == template:linux && $(<"$state/active/linux/profile") == linux-x64 ]]
expect_exit 2 exuvia template verify --platform linux --replace
[[ $(<"$state/active/linux/profile") == linux-x64 ]]
MOCK_X64_FIXTURE_CONTENT=corrupt expect_exit 2 "${verify[@]}"
[[ ! -e "$manifest" && ! -e "$state/template-linux-x64/fixture-amd64.deb" ]]
expect_exit 2 "${verify[@]}" --replace
[[ $(<"$state/active/linux/profile") == linux-x64 && ! -e "$state/template-linux/command-lock" ]]
print -r -- previous > "$state/template-linux-x64/fixture-amd64.deb"
MOCK_X64_PROOF_APP=unrelated expect_exit 2 "${verify[@]}"
MOCK_X64_WRONG_TEXT=1 expect_exit 2 "${verify[@]}"
[[ ! -e "$manifest" && $(<"$state/template-linux-x64/fixture-amd64.deb") == previous ]]
"${verify[@]}" >/dev/null
[[ ! -e "$state/active/linux" && ! -e "$state/template-linux/command-lock" ]]
cmp "$native" "$temp/native.json"
jq -e --arg name "$EXUVIA_LINUX_X64_TEMPLATE_NAME" '
  .template == $name and .architecture == "aarch64" and .translation == "rosetta" and
  .updated_at == "2026-01-01T00:00:00Z" and
  .x64_proof == "passed" and .ui_proof == "passed" and (.fixture_sha256 | length == 64)' "$manifest" >/dev/null
exuvia doctor --linux-x64 > "$temp/doctor"
assert_file_contains "$temp/doctor" "TEMPLATE=$EXUVIA_LINUX_X64_TEMPLATE_NAME"
assert_file_contains "$mock_root/launchctl-commands" "--rosetta=exuvia-rosetta $EXUVIA_LINUX_X64_TEMPLATE_STAGING_NAME"

new_translated x64-deb
file=$(state_path x64-deb)
jq -e --arg name "$EXUVIA_LINUX_X64_TEMPLATE_NAME" '
  .linux_x64 and .platform == "linux" and .execution_host == "local" and
  .hypervisor == "tart" and .expected_architecture == "aarch64" and .template_name == $name' "$file" >/dev/null
expect_exit 64 exuvia doctor --run-id x64-deb --linux-x64
cp "$manifest" "$temp/valid-manifest"
jq 'del(.x64_proof)' "$temp/valid-manifest" > "$manifest"
expect_exit 2 exuvia up --run-id x64-deb
mv "$temp/valid-manifest" "$manifest"
: > "$mock_root/tart-commands"
for artifact in arm64.deb all.deb arm64.AppImage elf.AppImage; do
  expect_exit 2 exuvia start --run-id x64-deb --artifact "$temp/$artifact"
done
[[ ! -s "$mock_root/tart-commands" ]]
new_run_for linux native >/dev/null
expect_exit 2 exuvia start --run-id native --artifact "$temp/x64.AppImage"
expect_exit 2 exuvia start --run-id native --artifact "$temp/amd64.deb"
export EXUVIA_TARGETS_FILE="$temp/other.json"
exuvia start --run-id x64-deb --artifact "$temp/amd64.deb" >/dev/null
assert_file_contains "$mock_root/tart-commands" "clone $EXUVIA_LINUX_X64_TEMPLATE_NAME exuvia-run-linux-x64-deb"
assert_file_contains "$mock_root/launchctl-commands" "--no-clipboard --rosetta=exuvia-rosetta exuvia-run-linux-x64-deb"
assert_file_contains "$mock_root/ssh-commands" '--linux-x64'
jq -e '.session.guest.architecture == "aarch64" and .application.status == "launched"
  and (.application.installation | .architecture == "amd64" and .x64_emulated)' "$file" >/dev/null
hash=$(/usr/bin/shasum -a 256 "$temp/amd64.deb" | awk '{print $1}')
jq -e --arg hash "$hash" '.application.installation.transferred_sha256 == $hash' "$file" >/dev/null
jq -e --arg hash "$hash" '.verified == "guest-sha256-readback" and .sha256 == $hash' \
  "$(result_for x64-deb)/install/transfer-proof.json" >/dev/null
expect_exit 2 exuvia up --run-id native
[[ $(<"$state/active/linux/owner") == run:x64-deb ]]
exuvia observe --run-id x64-deb --name ready >/dev/null
exuvia finish --run-id x64-deb --status PASS --summary Mock >/dev/null
report="$(result_for x64-deb)/report.md"
assert_file_contains "$report" 'Rosetta on Ubuntu ARM64'
assert_file_contains "$report" 'Artifact architecture: `amd64`'
assert_file_contains "$report" 'x64-emulated smoke: `true`'
jq -e '.outcome == "PASS" and .status == "deleted"' "$file" >/dev/null
exuvia down --run-id native >/dev/null
unset EXUVIA_TARGETS_FILE

new_translated x64-image
exuvia start --run-id x64-image --artifact "$temp/x64.AppImage" >/dev/null
jq -e '.application | .status == "launched" and .launch.token == .installation.token
  and (.installation | .architecture == "x86_64" and .x64_emulated
    and .token == "exec:/opt/exuvia/apps/artifact.AppImage")' "$(state_path x64-image)" >/dev/null
exuvia down --run-id x64-image >/dev/null

new_translated unavailable
: > "$mock_root/ssh-commands"
MOCK_X64_RUNTIME_RESULT=unproved expect_exit 2 exuvia up --run-id unavailable
expect_exit 1 /usr/bin/grep -q 'list-sessions' "$mock_root/ssh-commands"
jq -e '.status == "deleted" and .session.finished_at and .session.guest == null' "$(state_path unavailable)" >/dev/null
[[ ! -e "$state/active/linux" ]]
new_translated invalid-guest
: > "$mock_root/ssh-commands"
exuvia up --run-id invalid-guest >/dev/null
[[ $(/usr/bin/wc -l < "$mock_root/ssh-commands") -le 6 ]]
[[ $(/usr/bin/grep -c check-linux-x64 "$mock_root/ssh-commands") == 1 ]]
: > "$mock_root/ssh-commands"
: > "$mock_root/scp-commands"
MOCK_X64_BAD_TRANSFER=1 expect_exit 2 exuvia install --run-id invalid-guest --artifact "$temp/amd64.deb"
if grep -Fq 'install-artifact.sh' "$mock_root/ssh-commands"; then exit 1; fi
expect_exit 2 exuvia install --run-id invalid-guest --artifact "$temp/all.deb"
MOCK_LINUX_INSTALL_ARCH=arm64 expect_exit 2 exuvia install --run-id invalid-guest --artifact "$temp/amd64.deb"
file=$(state_path invalid-guest)
install_dir="$(result_for invalid-guest)/install"
jq -e '.application | .status == "installing" and .installer_exited
  and .previous == null and .installation == null' "$file" >/dev/null
[[ ! -e "$install_dir/artifact.sha256" && ! -e "$install_dir/transfer-proof.json" ]]

# A failed replacement must not attribute an AppImage's bytes to the last
# successfully installed DEB. Exercise failures before and after readback.
exuvia install --run-id invalid-guest --artifact "$temp/amd64.deb" >/dev/null
# A delayed SCP from an earlier attempt must have no access to the
# pathname that the successful readback and installer share.
remote=$(jq -er .guest_path "$install_dir/transfer-proof.json")
[[ $(grep -Fc -- ":$remote" "$mock_root/scp-commands") == 1 ]]
[[ $(grep -Fc -- "sha256sum $remote" "$mock_root/ssh-commands") == 1 ]]
[[ $(grep -Fc -- "install-artifact.sh $remote " "$mock_root/ssh-commands") == 1 ]]
jq -e --arg hash "$hash" --arg artifact "${temp:A}/amd64.deb" '
  .application.status == "installed" and (.application.installation |
    .artifact == $artifact and .sha256 == $hash and .transferred_sha256 == $hash and
    .architecture == "amd64" and .token == "desktop:com.exuvia.fixture" and .x64_emulated)' "$file" >/dev/null
installed=$(jq -Sc .application.installation "$file")
cp "$install_dir"/{artifact.sha256,transfer-proof.json} "$temp/"
for fault in EXUVIA_SCP_BIN=/usr/bin/false MOCK_X64_BAD_TRANSFER=1 MOCK_LINUX_INSTALL_ARCH=arm64; do
  expect_exit 2 env "$fault" "$EXUVIA_HOME/bin/exuvia" install --run-id invalid-guest --artifact "$temp/x64.AppImage"
  if [[ $fault == MOCK_LINUX_INSTALL_ARCH=* ]]; then
    jq -e --argjson installed "$installed" '.application | .status == "installing" and .installer_exited
      and .previous == $installed and .installation == null' "$file" >/dev/null
  else
    jq -e --argjson installed "$installed" '.application | .status == "installed"
      and .installation == $installed' "$file" >/dev/null
  fi
  cmp "$temp/artifact.sha256" "$install_dir/artifact.sha256"
  cmp "$temp/transfer-proof.json" "$install_dir/transfer-proof.json"
done
exuvia down --run-id invalid-guest >/dev/null
report=$(exuvia report --run-id invalid-guest --status BLOCKED --summary 'Mock replacement failed')
assert_file_contains "$report" 'amd64.deb'
assert_file_contains "$report" "$hash"
expect_exit 1 /usr/bin/grep -Fq "$(/usr/bin/shasum -a 256 "$temp/x64.AppImage" | awk '{print $1}')" "$report"
print -r -- 'PASS: translated Linux templates, profile isolation, x64 package selection, smoke reporting and cleanup'
