#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
temp=$(mktemp -d /tmp/maclab-linux-unit.XXXXXX)
if [[ ${MACLAB_TEST_KEEP_TEMP:-0} == 1 ]]; then
  print -u2 -r -- "MACLAB_TEST_TEMP=$temp"
else
  trap '/bin/rm -rf "$temp"' EXIT INT TERM
fi
source "$MACLAB_HOME/tests/platform_test_helpers.zsh"
platform_test_setup

# Template verification launches this exact GUI fixture. It must be an
# explicit dependency because provisioning suppresses recommended packages.
assert_file_contains "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
  '    gnome-text-editor \'
assert_file_contains "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
  'as_root /usr/bin/install -d -m 0755 /run/sshd'
assert_file_contains "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
  'as_root /usr/bin/systemctl mask systemd-networkd-wait-online.service'
assert_file_contains "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
  '/etc/systemd/system/display-manager.service'
assert_file_contains "$MACLAB_HOME/libexec/guest/linux/provision-template.sh" \
  'as_root /usr/bin/sync'
assert_file_contains "$MACLAB_HOME/libexec/template/linux/bootstrap-template.zsh" \
  'if linux_template_ssh "$ip" /usr/bin/true >/dev/null 2>&1; then'
assert_file_contains "$MACLAB_HOME/libexec/template/linux/bootstrap-template.zsh" \
  'XDG_SESSION_TYPE=x11 XDG_RUNTIME_DIR="/run/user/$uid"'
assert_file_contains "$MACLAB_HOME/libexec/template/linux/bootstrap-template.zsh" \
  'fixture=/usr/bin/gnome-text-editor app=gnome-text-editor'

# The one-time askpass helper must emit the pinned base-image password as
# data. A doubled format marker previously emitted literal `%s` and made every
# live Linux template preparation wait until SSH timeout.
(
  source "$MACLAB_HOME/libexec/template/linux/bootstrap-template.zsh"
  tart_bin() { print -r -- "$MACLAB_TART_BIN"; }
  typeset -g MACLAB_JQ_BIN=/usr/bin/jq
  askpass_fixture="$temp/initial-askpass"
  linux_template_write_initial_askpass "$askpass_fixture"
  [[ -x "$askpass_fixture" ]]
  [[ "$("$askpass_fixture")" == admin ]]
  [[ "$(linux_template_public_key_basename)" == id_ed25519.pub ]]

  typeset -g LINUX_TEMPLATE_LABEL=com.maclab.template.linux.staging
  typeset -g LINUX_TEMPLATE_DIR="$temp/template-linux-start"
  mkdir -p "$LINUX_TEMPLATE_DIR"
  : > "$mock_root/launchctl-commands"
  linux_template_start /usr/bin/true false
  linux_template_start /usr/bin/true false
  [[ $(/usr/bin/grep -c '^enable gui/.*/com.maclab.template.linux.staging$' \
    "$mock_root/launchctl-commands") == 2 ]]

  # A failed template command must not leave the exact staging VM running.
  : > "$mock_root/tart-commands"
  trace="$temp/linux-template-cleanup.trace"
  : > "$trace"
  export MOCK_MACLAB_TRACE="$trace"
  typeset -g LINUX_TEMPLATE_VM_STARTED=false
  linux_template_command_cleanup
  unset MOCK_MACLAB_TRACE
  assert_file_contains "$mock_root/tart-commands" \
    'stop maclab-ubuntu-24.04-staging-v1 --timeout 120'
  expected_trace="$temp/linux-template-cleanup.expected"
  /usr/bin/printf '%s\n' \
    'launchctl disable gui/'"$(id -u)"'/com.maclab.template.linux.staging' \
    'tart stop maclab-ubuntu-24.04-staging-v1 --timeout 120' \
    'launchctl remove com.maclab.template.linux.staging' \
    'tart list --source local --format json' > "$expected_trace"
  /usr/bin/diff -u "$expected_trace" "$trace"

  # Inventory, not the Tart stop exit code, is authoritative.
  print -r -- "$MACLAB_LINUX_TEMPLATE_STAGING_NAME" >> "$mock_root/vms"
  if MOCK_TART_RUNNING_VM="$MACLAB_LINUX_TEMPLATE_STAGING_NAME" \
    linux_template_stop "$MACLAB_TART_BIN"; then
    print -u2 'linux_template_stop accepted a guest that inventory still reported running'
    exit 1
  fi
  /usr/bin/awk -v target="$MACLAB_LINUX_TEMPLATE_STAGING_NAME" '$0 != target' \
    "$mock_root/vms" > "$mock_root/vms.cleaned"
  /bin/mv "$mock_root/vms.cleaned" "$mock_root/vms"

)

# The migration and benchmark drivers run older controllers with these mocks.
# Their GDM request expects plain text and a separate property lookup.
old_gdm='/usr/bin/systemctl is-active gdm3 && /usr/bin/loginctl list-sessions --no-legend --no-pager'
[[ $("$MACLAB_HOME/tests/mocks/ssh-linux" "$old_gdm") == $'active\n2 1000 admin seat0 tty2' ]]
MOCK_LINUX_FAIL_GDM=1 expect_exit 3 "$MACLAB_HOME/tests/mocks/ssh-linux" "$old_gdm"

# Every readiness dependency has a distinct injected failure. Each failed start
# must delete only its fresh clone and release the Linux platform owner.
typeset -A faults
faults=(
  MOCK_LINUX_FAIL_UID 'could not resolve Linux desktop user'
  MOCK_LINUX_CHANGED_UID 'local admin X11 session'
  MOCK_LINUX_FAIL_GDM GDM
  MOCK_LINUX_FAIL_SESSION 'local admin X11 session'
  MOCK_LINUX_DUPLICATE_SESSION 'local admin X11 session'
  MOCK_LINUX_WRONG_SESSION 'local admin X11 session'
  MOCK_LINUX_FAIL_DBUS D-Bus
  MOCK_LINUX_FAIL_X11 'X11 display'
  MOCK_LINUX_FAIL_ATSPI AT-SPI
  MOCK_LINUX_FAIL_HEALTH_COMMAND AT-SPI
  MOCK_LINUX_FAIL_CAPTURE fixed-resolution
  MOCK_LINUX_FAIL_CAPTURE_BLANK nonblank
  MOCK_LINUX_FAIL_INPUT input
  MOCK_LINUX_FAIL_OS_RELEASE 'Linux guest readiness'
)
# Keep retries and the final diagnostic inside the one-second test budget.
for fault expected in ${(kv)faults}; do
  id="linux-fault-${fault:l}"
  new_run_for linux "$id" >/dev/null
  # A retry cannot switch the admin identity resolved before autologin.
  [[ $fault != MOCK_LINUX_CHANGED_UID ]] || touch "$mock_root/gdm-starting"
  expect_exit 2 env "$fault=1" MACLAB_SESSION_TIMEOUT_SECONDS=1 "$MACLAB_HOME/bin/exuvia" up --run-id "$id"
  file=$(state_path "$id")
  result=$(result_for "$id")
  [[ $(/usr/bin/jq -r .status "$file") == deleted ]]
  [[ $(/usr/bin/jq -r .blocked_reason "$file") == *"$expected"* ]]
  case "$fault" in
    MOCK_LINUX_CHANGED_UID) assert_file_contains "$result/linux-session-blocked.txt" '2 1001 admin seat0 tty2' ;;
    MOCK_LINUX_FAIL_GDM) assert_file_contains "$result/linux-session-blocked.txt" 'gdm3: inactive' ;;
    MOCK_LINUX_FAIL_SESSION) assert_file_contains "$result/linux-session-blocked.txt" 'Type=wayland' ;;
    MOCK_LINUX_WRONG_SESSION)
      assert_file_contains "$result/linux-session-blocked.txt" '2 1000 admin seat0 tty2'
      assert_file_contains "$result/linux-session-blocked.txt" 'loginctl show-session 3:'
      [[ ! -e "$result/linux-session-ready.json" ]] ;;
    MOCK_LINUX_DUPLICATE_SESSION)
      assert_file_contains "$result/linux-session-blocked.txt" '3 1000 admin seat0 tty3'
      assert_file_contains "$result/linux-session-blocked.txt" '<not queried>' ;;
    MOCK_LINUX_FAIL_DBUS) assert_file_contains "$result/linux-stack-blocked.txt" 'last failing stage: 13' ;;
    MOCK_LINUX_FAIL_X11) assert_file_contains "$result/linux-stack-blocked.txt" 'last failing stage: 14' ;;
    MOCK_LINUX_FAIL_ATSPI|MOCK_LINUX_FAIL_HEALTH_COMMAND)
      assert_file_contains "$result/linux-stack-blocked.txt" 'last failing stage: 15'
      assert_file_contains "$result/linux-stack-blocked.txt" "$(<"$result/linux-ui-ready.json")" ;;
    MOCK_LINUX_FAIL_CAPTURE) assert_file_contains "$result/linux-capture-blocked.txt" '<no answer>' ;;
    MOCK_LINUX_FAIL_CAPTURE_BLANK) assert_file_contains "$result/linux-capture-blocked.txt" '1440x900 1 0' ;;
  esac
  expect_exit 1 /usr/bin/grep -Fxq "$(/usr/bin/jq -r .vm_name "$file")" "$mock_root/vms"
  [[ ! -e "$state/active/linux" ]]
done

# A guest reporting a different CPU must fail readiness before app installation.
new_run_for linux wrong-cpu >/dev/null
: > "$mock_root/ssh-commands"
MOCK_LINUX_ARCHITECTURE=x86_64 expect_exit 2 exuvia up --run-id wrong-cpu
jq -e '.status == "deleted" and .ready_at == null and (.blocked_reason | contains("aarch64"))' "$(state_path wrong-cpu)" >/dev/null
expect_exit 1 /usr/bin/grep -Eq 'loginctl|maclab-linux-ui|xdotool' "$mock_root/ssh-commands"
[[ ! -e "$state/active/linux" ]]

# The recorded target must still match when the desktop gates finish.
new_run_for linux cpu-drift >/dev/null
cat > "$temp/changed-target" <<'SH'
#!/bin/zsh
set -eu
if [[ "$*" == *'/etc/os-release'* ]]; then
  record="$MACLAB_STATE_DIR/runs/cpu-drift/state.json"
  jq '.expected_architecture = "x86_64"' "$record" > "$record.tmp"
  mv "$record.tmp" "$record"
fi
exec "$MACLAB_HOME/tests/mocks/ssh-linux" "$@"
SH
chmod +x "$temp/changed-target"
MACLAB_SSH_BIN="$temp/changed-target" expect_exit 2 exuvia up --run-id cpu-drift
jq -e '.status == "deleted" and .ready_at == null and (.blocked_reason | contains("architecture"))' "$(state_path cpu-drift)" >/dev/null
[[ ! -e "$state/active/linux" ]]

# Rollback must preserve the original readiness failure.
reload_id=linux-adapter-reload
new_run_for linux "$reload_id" >/dev/null
set +e
reload_stderr=$(MOCK_LINUX_FAIL_ATSPI=1 MACLAB_SESSION_TIMEOUT_SECONDS=1 \
  "$MACLAB_HOME/bin/exuvia" up --run-id "$reload_id" 2>&1 >/dev/null)
set -e
[[ "$reload_stderr" == *'BLOCKED: AT-SPI UI health did not pass'* ]]
[[ "$reload_stderr" != *'read-only variable'* ]]
[[ "$reload_stderr" != *'adapter could not be loaded'* ]]
[[ $(/usr/bin/jq -r .status "$(state_path "$reload_id")") == deleted ]]
[[ ! -e "$state/active/linux" ]]

# A healthy mocked guest writes the three readiness proofs and holds Linux
# ownership until explicit teardown.
ready_id=linux-ready
new_run_for linux "$ready_id" >/dev/null
: > "$mock_root/ssh-commands"
exuvia up --run-id "$ready_id" >/dev/null
# On the first successful attempt we need only one connection to check SSH
# and four for the readiness gates. Each extra call would reopen a KVM tunnel.
[[ $(/usr/bin/wc -l < "$mock_root/ssh-commands") -le 5 ]]
[[ $(/usr/bin/grep -c '/usr/bin/id -u admin.*systemctl.*list-sessions.*show-session' "$mock_root/ssh-commands") == 1 ]]
ready_result=$(result_for "$ready_id")
[[ $(/usr/bin/jq -r .status "$(state_path "$ready_id")") == running ]]
/usr/bin/jq -e '.session_id == "2" and .uid == 1000 and .type == "x11" and .active == true and .remote == false' \
  "$ready_result/linux-session-ready.json" >/dev/null
/usr/bin/jq -e '.success == true and .data.atspi and .data.capture and .data.input and .data.resolution == "1440x900"' \
  "$ready_result/linux-ui-ready.json" >/dev/null
/usr/bin/jq -e '.resolution == "1440x900" and .colors > 1 and .standard_deviation > 0 and .nonblank == true' \
  "$ready_result/linux-capture-ready.json" >/dev/null
assert_file_contains "$ready_result/guest-os-release.txt" 'ID=ubuntu'
exuvia down --run-id "$ready_id" >/dev/null

# A lost first connection must not be mistaken for an invalid admin UID.
# A slow autologin can then use the rest of the same two-second deadline.
new_run_for linux linux-delayed >/dev/null
: > "$mock_root/ssh-commands"
: > "$mock_root/session-queries"
touch "$mock_root/session-ssh-drop" "$mock_root/gdm-starting"
MACLAB_SESSION_TIMEOUT_SECONDS=2 exuvia up --run-id linux-delayed >/dev/null
[[ $(/usr/bin/grep -c systemctl "$mock_root/ssh-commands") == 3 ]]
[[ $(<"$mock_root/session-queries") == 2 ]]
exuvia down --run-id linux-delayed >/dev/null

# Deliberate template replacement verifies the staging guest before touching the
# final asset, clones the old final and manifest to a recoverable timestamped
# backup, and only then swaps in the verified staging template.
print -r -- "$MACLAB_LINUX_TEMPLATE_STAGING_NAME" >> "$mock_root/vms"
cp "$state/template-manifest-linux.json" "$temp/old-manifest"
cp "$mock_root/vms" "$temp/old-inventory"
MOCK_LINUX_UPDATE_FAILED=1 expect_exit 2 exuvia template verify --platform linux --replace
MOCK_LINUX_FOCUS_FAILED=1 expect_exit 2 exuvia template verify --platform linux --replace
MOCK_LINUX_WRONG_TEXT=1 expect_exit 2 exuvia template verify --platform linux --replace
cmp "$temp/old-manifest" "$state/template-manifest-linux.json"
cmp "$temp/old-inventory" "$mock_root/vms"
replacement_output=$(exuvia template verify --platform linux --replace)
jq -e '.updated_at == "2026-01-01T00:00:00Z" and .kernel == "6.8.0-maclab"' \
  "$state/template-manifest-linux.json" >/dev/null
backup_template=$(print -r -- "$replacement_output" | /usr/bin/sed -n 's/^BACKUP_TEMPLATE=//p')
backup_manifest=$(print -r -- "$replacement_output" | /usr/bin/sed -n 's/^BACKUP_MANIFEST=//p')
[[ "$backup_template" == "$MACLAB_LINUX_TEMPLATE_NAME-backup-"* ]]
[[ "$backup_manifest" == "$state/template-backups/linux/"*'/template-manifest-linux.json' ]]
[[ -f "$backup_manifest" ]]
[[ $(/usr/bin/grep -Fxc "$MACLAB_LINUX_TEMPLATE_NAME" "$mock_root/vms") == 1 ]]
[[ $(/usr/bin/grep -Fxc "$backup_template" "$mock_root/vms") == 1 ]]
expect_exit 1 /usr/bin/grep -Fxq "$MACLAB_LINUX_TEMPLATE_STAGING_NAME" "$mock_root/vms"
[[ ! -e "$state/active/linux" ]]

# Host dispatch supports exactly .deb and AArch64 AppImage, records checksums,
# and never transfers explicitly unsupported formats.
deb="$temp/fixture.deb"
appimage="$temp/Fixture.AppImage"
archive="$temp/fixture.tar.gz"
flatpak="$temp/fixture.flatpak"
snap="$temp/fixture.snap"
symlink="$temp/fixture-link.deb"
artifact_dir="$temp/fixture-directory.deb"
for artifact in "$deb" "$appimage" "$archive" "$flatpak" "$snap"; do
  print -r -- fixture > "$artifact"
done
/bin/ln -s "$deb" "$symlink"
mkdir "$artifact_dir"

install_id=linux-install
new_run_for linux "$install_id" >/dev/null
exuvia up --run-id "$install_id" >/dev/null
deb_output=$(exuvia install --run-id "$install_id" --artifact "$deb" --app-name 'Maclab Fixture')
[[ "$deb_output" == *'INSTALLED_APP=desktop:com.maclab.fixture.desktop'* ]]
[[ -s "$(result_for "$install_id")/install/artifact.sha256" ]]
appimage_output=$(exuvia install --run-id "$install_id" --artifact "$appimage" --app-name 'Maclab Fixture')
[[ "$appimage_output" == *'INSTALLED_APP=exec:/opt/maclab/apps/Maclab-Fixture.AppImage'* ]]

for artifact in "$archive" "$flatpak" "$snap"; do
  : > "$mock_root/scp-commands"
  expect_exit 2 exuvia install --run-id "$install_id" --artifact "$artifact"
  [[ ! -s "$mock_root/scp-commands" ]]
done
expect_exit 2 env MOCK_LINUX_INSTALL_ARCH=x86_64 "$MACLAB_HOME/bin/exuvia" \
  install --run-id "$install_id" --artifact "$deb" --app-name 'Maclab Fixture'
jq -e '.install_pending' "$(state_path "$install_id")" >/dev/null
exuvia install --run-id "$install_id" --artifact "$deb" --app-name 'Maclab Fixture' >/dev/null
jq -e 'has("install_pending") | not' "$(state_path "$install_id")" >/dev/null
: > "$mock_root/scp-commands"
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$symlink" --app-name 'Maclab Fixture'
[[ ! -s "$mock_root/scp-commands" ]]
: > "$mock_root/scp-commands"
expect_exit 2 exuvia install --run-id "$install_id" --artifact "$artifact_dir" --app-name 'Maclab Fixture'
[[ ! -s "$mock_root/scp-commands" ]]
expect_exit 65 "$MACLAB_HOME/libexec/guest/linux/install-artifact.sh" "$symlink" 'Maclab Fixture'

# UI transport preserves the common normalized schema and omits typed values
# from its response payload.
snapshot=$(exuvia ui --run-id "$install_id" -- see --app 'Maclab Fixture' --json --path /tmp/fixture.png)
print -r -- "$snapshot" | /usr/bin/jq -e '
  .success == true and (.data.snapshot_id | startswith("sha256:"))
  and .data.window_bounds.width == 900
  and ([.data.ui_elements[] | select(.id == "atspi:0/1/4" and .role_description == "secure text field")] | length == 1)
' >/dev/null
typed=$(exuvia ui --run-id "$install_id" -- type 'value-that-must-not-return' --app 'Maclab Fixture' --json)
print -r -- "$typed" | /usr/bin/jq -e '.success == true and .data.action == "type" and .data.value_omitted == true' >/dev/null
[[ "$typed" != *'value-that-must-not-return'* ]]

# Once an application has launched, a blocked UI command retains a best-effort
# whole-desktop screenshot and a fresh window inventory instead of leaving only
# the error JSON.
exuvia ui --run-id "$install_id" --timeout 60 -- \
  app launch desktop:com.maclab.fixture.desktop --wait-until-ready --json >/dev/null
expect_exit 1 env MOCK_LINUX_UI_FAIL_SEE=1 "$MACLAB_HOME/bin/exuvia" ui \
  --run-id "$install_id" -- see --app 'Maclab Fixture' --json --path /tmp/blocked.png
install_result=$(result_for "$install_id")
[[ -s "$install_result/evidence/post-launch-blocked-1.png" ]]
/usr/bin/jq -e '.success == true and (.data.applications | length) == 1' \
  "$install_result/evidence/post-launch-blocked-1-windows.json" >/dev/null
assert_file_contains "$install_result/timeline.md" 'best-effort desktop screenshot and fresh AT-SPI/X11 window inventory'
# A failed screenshot transfer must not publish a partial file or suppress
# the independent window inventory.
expect_exit 1 env MOCK_LINUX_UI_FAIL_SEE=1 MOCK_FAIL_PULL=1 "$MACLAB_HOME/bin/exuvia" ui \
  --run-id "$install_id" -- see --app 'Maclab Fixture' --json --path /tmp/blocked.png
[[ ! -e "$install_result/evidence/post-launch-blocked-2.png" ]]
/usr/bin/jq -e '.success == true' "$install_result/evidence/post-launch-blocked-2-windows.json" >/dev/null
cat > "$temp/slow-scp" <<'MOCK'
#!/bin/zsh
touch "$MOCK_MACLAB_ROOT/scp-started"
sleep 4
touch "$MOCK_MACLAB_ROOT/scp-finished"
MOCK
chmod +x "$temp/slow-scp"
expect_exit 1 env MACLAB_SCP_BIN="$temp/slow-scp" MACLAB_SSH_TIMEOUT_SECONDS=1 MOCK_LINUX_UI_FAIL_SEE=1 \
  "$MACLAB_HOME/bin/exuvia" ui --run-id "$install_id" -- see --app 'Maclab Fixture' --json --path /tmp/blocked.png
[[ -e "$mock_root/scp-started" && ! -e "$mock_root/scp-finished" ]]
exuvia cleanup --run-id "$install_id" >/dev/null

# Secret entry uses stdin only. Marking a Linux run secret-bearing immediately
# purges any sensitive evidence collected before authentication.
secret_id=linux-secret
new_run_for linux "$secret_id" >/dev/null
exuvia up --run-id "$secret_id" >/dev/null
secret_result=$(result_for "$secret_id")
exuvia ui --run-id "$secret_id" -- see --app 'Maclab Fixture' --json --path /tmp/login-form.png > "$secret_result/evidence/login-form.json"
# Leave an unpublished journal stream behind by killing the collector.
cat > "$temp/journal-crash" <<'MOCK'
#!/bin/zsh
set -eu
if [[ "$*" == *'/usr/bin/journalctl --user-unit '* && $PPID == "$MOCK_CONTROLLER_PID" ]]; then
  print -r -- unfinished-journal
  kill -KILL "$MOCK_CONTROLLER_PID"
  exit 0
fi
exec "$MACLAB_HOME/tests/mocks/ssh-linux" "$@"
MOCK
chmod +x "$temp/journal-crash"
rc=0
MACLAB_SSH_BIN="$temp/journal-crash" /bin/zsh -c 'export MOCK_CONTROLLER_PID=$$; exec "$@"' test \
  "$MACLAB_HOME/bin/exuvia" collect --run-id "$secret_id" >/dev/null || rc=$?
[[ $rc == 137 ]]
grep -Rq unfinished-journal "$secret_result"
mkdir -p "$secret_result/crashes"
for name in system-journal.txt user-journal.txt coredumps.txt xsession-errors.txt app-unit.log; do
  print -r -- sensitive-placeholder > "$secret_result/logs/$name"
done
print -r -- sensitive-placeholder > "$secret_result/crashes/core.fixture"

sentinel='linux secret snow-雪 $dollars "quotes"'
set +e
secret_output=$(env MOCK_MACLAB_VALUE="$sentinel" "$MACLAB_HOME/bin/exuvia" secret type \
  --run-id "$secret_id" --name fixture.password --app 'Maclab Fixture' \
  --snapshot evidence/login-form.json --element-id atspi:0/1/4 2>"$temp/secret-error")
secret_status=$?
set -e
if (( secret_status != 0 )); then
  /bin/cat "$temp/secret-error" >&2
  [[ ! -f "$mock_root/ssh-commands" ]] || /usr/bin/tail -n 5 "$mock_root/ssh-commands" >&2
  /usr/bin/jq '{status,secret_bearing,secret_failure}' "$(state_path "$secret_id")" >&2
  print -u2 -r -- "Linux secret type unexpectedly exited $secret_status"
  exit 1
fi
[[ "$secret_output" == PASS ]]
print -r -- "$sentinel" > "$mock_root/expected-secret-stdin"
/usr/bin/cmp -s "$mock_root/expected-secret-stdin" "$mock_root/secret-stdin"
expect_exit 1 /usr/bin/grep -Fq -- "$sentinel" "$mock_root/secret-argv"

# The guest helper validates its coordinate pair as integers and exits 64 on
# anything else, before it will read the credential — and the matching `clear`
# fails the same way, which is what turns a rejected argument into a deleted VM.
# The fixture's field is deliberately odd-sized, so this asserts the host rounded
# rather than passing the raw half-pixel centre through.
# The helper drives AT-SPI and xdotool, so it needs the same session environment
# every other guest UI call gets. Bare SSH has none of it, and the failure is
# invisible: focus fails, the matching clear fails the same way, and the guest is
# deleted for an unprovable field rather than a missing DISPLAY.
for required in DISPLAY=:0 XAUTHORITY=/home/admin/.Xauthority XDG_SESSION_TYPE=x11 \
  XDG_RUNTIME_DIR=/run/user/ DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/; do
  if ! /usr/bin/grep -Fq -- "$required" "$mock_root/secret-argv"; then
    print -u2 -r -- "Linux secret argv is missing $required:"
    /bin/cat "$mock_root/secret-argv" >&2
    exit 1
  fi
done

if ! /usr/bin/grep -Eq ' 1079 413[[:space:]]*$' "$mock_root/secret-argv"; then
  print -u2 -r -- "Linux secret argv did not end in integer coordinates:"
  /bin/cat "$mock_root/secret-argv" >&2
  exit 1
fi
# And the real helper agrees: it gets past argument validation and fails later,
# at the field-focus step, because the guest UI driver is not on this host.
expect_exit 10 "$MACLAB_HOME/libexec/guest/linux/type-secret.sh" \
  type 'Maclab Fixture' 'Maclab Fixture' atspi:0/1/4 1079 413 </dev/null
expect_exit 64 "$MACLAB_HOME/libexec/guest/linux/type-secret.sh" \
  type 'Maclab Fixture' 'Maclab Fixture' atspi:0/1/4 1078.5 412.5 </dev/null

[[ $(/usr/bin/jq -r .secret_bearing "$(state_path "$secret_id")") == true ]]
for name in system-journal.txt user-journal.txt coredumps.txt xsession-errors.txt app-unit.log; do
  [[ ! -e "$secret_result/logs/$name" ]]
done
[[ ! -e "$secret_result/crashes" ]]
expect_exit 1 grep -Rq unfinished-journal "$secret_result"

exuvia ui --run-id "$secret_id" --timeout 60 -- \
  app launch desktop:com.maclab.fixture.desktop --wait-until-ready --json >/dev/null
expect_exit 1 env MOCK_LINUX_UI_FAIL_SEE=1 "$MACLAB_HOME/bin/exuvia" ui \
  --run-id "$secret_id" -- see --app 'Maclab Fixture' --json --path /tmp/blocked-secret.png
[[ -f "$secret_result/evidence/post-launch-evidence-skipped.txt" ]]
[[ ! -e "$secret_result/evidence/post-launch-blocked-1.png" ]]
[[ ! -e "$secret_result/evidence/post-launch-blocked-1-windows.json" ]]

: > "$mock_root/ssh-commands"
exuvia collect --run-id "$secret_id" --app 'Maclab Fixture' >/dev/null
[[ -f "$secret_result/logs/sensitive-evidence-skipped.txt" ]]
expect_exit 1 /usr/bin/grep -Eq 'journalctl|coredumpctl|xsession-errors|maclab-app-linux-secret|maclab-linux-ui health' "$mock_root/ssh-commands"
for name in system-journal.txt user-journal.txt coredumps.txt xsession-errors.txt app-unit.log; do
  [[ ! -e "$secret_result/logs/$name" ]]
done

exuvia down --run-id "$secret_id" >/dev/null

# Failure to clear after uncertain entry deletes the disposable Linux VM.
unsafe_id=linux-secret-unsafe
new_run_for linux "$unsafe_id" >/dev/null
exuvia up --run-id "$unsafe_id" >/dev/null
unsafe_result=$(result_for "$unsafe_id")
exuvia ui --run-id "$unsafe_id" -- see --app 'Maclab Fixture' --json --path /tmp/login-form.png > "$unsafe_result/evidence/login-form.json"
unsafe_vm=$(/usr/bin/jq -r .vm_name "$(state_path "$unsafe_id")")
expect_exit 2 env MOCK_SECRET_TYPE_FAIL=1 MOCK_SECRET_CLEAR_FAIL=1 \
  "$MACLAB_HOME/bin/exuvia" secret type --run-id "$unsafe_id" --name fixture.password \
  --app 'Maclab Fixture' --snapshot evidence/login-form.json --element-id atspi:0/1/4
/usr/bin/jq -e '.status == "deleted" and .secret_cleanup == "unsafe"' "$(state_path "$unsafe_id")" >/dev/null
[[ ! -e "$state/active/linux" ]]
expect_exit 1 /usr/bin/grep -Fxq "$unsafe_vm" "$mock_root/vms"

linux_report=$(exuvia report --run-id "$install_id" --status PASS --summary 'Mock Linux gate completed.')
assert_file_contains "$linux_report" 'arm64 smoke gate only; this is not native x64 release coverage'
assert_file_contains "$linux_report" "forced X11; Ubuntu's default Wayland path is not covered"

print -r -- 'PASS: Linux readiness, artifact policy, UI normalization, secrets, diagnostics, reporting, and rollback'
