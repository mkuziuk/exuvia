#!/usr/bin/env bash
set -euo pipefail

if (( $# != 4 && $# != 5 )); then
  printf '%s\n' 'usage: provision-template.sh PUBLIC_KEY UI_SCRIPT INSTALL_SCRIPT SECRET_SCRIPT [X64_SCRIPT]' >&2
  exit 64
fi

public_key=$1
ui_script=$2
install_script=$3
secret_script=$4

for input in "$@"; do
  if [[ ! -f "$input" || ! -r "$input" ]]; then
    printf 'required provisioning input is not readable: %s\n' "$input" >&2
    exit 66
  fi
done

if [[ ! -r /etc/os-release ]]; then
  printf '%s\n' 'cannot identify the guest operating system' >&2
  exit 65
fi

# shellcheck disable=SC1091
source /etc/os-release
if [[ ${ID:-} != ubuntu || ${VERSION_ID:-} != 24.04 ]]; then
  printf '%s\n' 'this provisioner supports only Ubuntu 24.04 LTS' >&2
  exit 65
fi

architecture=$(/usr/bin/dpkg --print-architecture)
case "$architecture" in
  arm64|amd64) ;;
  *)
    printf '%s\n' 'this provisioner supports only Ubuntu arm64 or amd64' >&2
    exit 65
    ;;
esac

if ! /usr/bin/id admin >/dev/null 2>&1; then
  printf '%s\n' 'the Ubuntu template must provide the admin account' >&2
  exit 65
fi

work=$(/usr/bin/mktemp -d /tmp/maclab-linux-provision.XXXXXX)
cleanup() {
  /usr/bin/sudo -n /usr/bin/rm -rf -- "$work" 2>/dev/null || /usr/bin/rm -rf -- "$work"
}
trap cleanup EXIT INT TERM

as_root() {
  if (( EUID == 0 )); then
    "$@"
  elif /usr/bin/sudo -n /usr/bin/true 2>/dev/null; then
    /usr/bin/sudo -n -- "$@"
  else
    # The pinned Tart Ubuntu base image documents this one-time administrator
    # password. Password login is disabled later in this script.
    printf '%s\n' admin | /usr/bin/sudo -S -p '' -- "$@"
  fi
}

# Reject a multi-line or malformed authorized-key payload before replacing the
# account's only SSH authorization file.
if ! /usr/bin/awk 'END { exit NR == 1 ? 0 : 1 }' "$public_key"; then
  printf '%s\n' 'the SSH public key must contain exactly one line' >&2
  exit 65
fi
/usr/bin/ssh-keygen -l -f "$public_key" >/dev/null

# Keep networking independent of boot-time Netplan generation before
# the desktop upgrade can restart systemd-networkd. The host performs a
# bounded SSH readiness check, so the guest needs no wait-online boot gate.
network_unit="$work/10-maclab.network"
cat > "$network_unit" <<'NETWORK_UNIT'
[Match]
Name=en*
Name=eth*

[Link]
RequiredForOnline=no

[Network]
DHCP=ipv4
IPv6AcceptRA=no
LinkLocalAddressing=no

[DHCPv4]
ClientIdentifier=mac
NETWORK_UNIT
as_root /usr/bin/install -d -m 0755 /etc/systemd/network
as_root /usr/bin/install -m 0644 "$network_unit" /etc/systemd/network/10-maclab.network
as_root /usr/bin/systemctl enable systemd-networkd.service
as_root /usr/bin/systemctl disable systemd-networkd-wait-online.service >/dev/null 2>&1 || true
as_root /usr/bin/systemctl mask systemd-networkd-wait-online.service >/dev/null

# An interrupted upgrade can leave the staging image with unpacked packages.
# Complete their configuration before asking apt to resume installation.
if [[ -n $(/usr/bin/dpkg --audit) ]]; then
  as_root /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/dpkg --configure -a
fi

printf '%s\n' 'gdm3 shared/default-x-display-manager select gdm3' \
  | as_root /usr/bin/debconf-set-selections
if [[ $architecture == arm64 ]]; then
  # Both Tart profiles reboot after provisioning. Allow kernel dependencies
  # without removing packages or restarting the SSH transport mid-upgrade.
  as_root /usr/bin/rm -f /usr/local/libexec/maclab/updated-at
  as_root /usr/bin/apt-get --error-on=any update
  as_root /usr/bin/env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
    /usr/bin/apt-get --yes --with-new-pkgs --no-remove --no-install-recommends \
      -o Dpkg::Options::=--force-confold upgrade
else
  as_root /usr/bin/apt-get update
fi
as_root /usr/bin/env DEBIAN_FRONTEND=noninteractive \
  /usr/bin/apt-get install --yes --no-install-recommends \
    ubuntu-desktop-minimal \
    gdm3 \
    gnome-text-editor \
    openssh-server \
    at-spi2-core \
    python3-gi \
    gir1.2-atspi-2.0 \
    libglib2.0-bin \
    dbus-x11 \
    scrot \
    imagemagick \
    xdotool \
    x11-utils \
    libfuse2t64 \
    systemd-coredump \
    jq \
    lsof

as_root /usr/sbin/locale-gen en_US.UTF-8
as_root /usr/sbin/update-locale LANG=en_US.UTF-8 LANGUAGE=en_US:en

as_root /usr/bin/install -d -m 0755 /usr/local/bin /usr/local/libexec/maclab
as_root /usr/bin/install -m 0755 "$ui_script" /usr/local/bin/maclab-linux-ui
as_root /usr/bin/install -m 0755 "$install_script" /usr/local/libexec/maclab/install-artifact.sh
as_root /usr/bin/install -m 0755 "$secret_script" /usr/local/libexec/maclab/type-secret.sh
if (( $# == 5 )); then
  as_root /bin/bash "$5"
fi

as_root /usr/bin/install -d -o admin -g admin -m 0700 /home/admin/.ssh
as_root /usr/bin/install -o admin -g admin -m 0600 "$public_key" /home/admin/.ssh/authorized_keys

sshd_dropin="$work/maclab.conf"
printf '%s\n' \
  'PubkeyAuthentication yes' \
  'PasswordAuthentication no' \
  'KbdInteractiveAuthentication no' \
  'ChallengeResponseAuthentication no' \
  'AuthenticationMethods publickey' \
  'PermitRootLogin no' > "$sshd_dropin"
as_root /usr/bin/install -d -m 0755 /etc/ssh/sshd_config.d
as_root /usr/bin/install -m 0644 "$sshd_dropin" /etc/ssh/sshd_config.d/60-maclab.conf
as_root /usr/bin/install -d -m 0755 /run/sshd
as_root /usr/sbin/sshd -t

gdm_config="$work/custom.conf"
printf '%s\n' \
  '[daemon]' \
  'AutomaticLoginEnable=true' \
  'AutomaticLogin=admin' \
  'WaylandEnable=false' \
  'DefaultSession=ubuntu-xorg.desktop' \
  '' \
  '[security]' \
  '' \
  '[xdmcp]' \
  '' \
  '[chooser]' \
  '' \
  '[debug]' > "$gdm_config"
as_root /usr/bin/install -m 0644 "$gdm_config" /etc/gdm3/custom.conf
as_root /usr/bin/ln -sfn /usr/lib/systemd/system/gdm.service \
  /etc/systemd/system/display-manager.service
as_root /usr/bin/systemctl daemon-reload

session_setup="$work/maclab-session-setup.sh"
cat > "$session_setup" <<'SESSION_SETUP'
#!/usr/bin/env bash
set -euo pipefail

export DISPLAY=:0
uid=$(/usr/bin/id -u)
export XDG_RUNTIME_DIR="/run/user/$uid"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"

runtime_authority="$XDG_RUNTIME_DIR/gdm/Xauthority"
home_authority="$HOME/.Xauthority"
for _ in $(/usr/bin/seq 1 90); do
  [[ -S "$XDG_RUNTIME_DIR/bus" ]] || { /usr/bin/sleep 1; continue; }
  if [[ -r "$runtime_authority" ]]; then
    /usr/bin/cp -- "$runtime_authority" "$home_authority"
    /usr/bin/chmod 0600 "$home_authority"
  fi
  if [[ -r "$home_authority" ]] \
      && XAUTHORITY="$home_authority" /usr/bin/xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; then
    break
  fi
  /usr/bin/sleep 1
done

[[ -r "$home_authority" ]] || exit 1
export XAUTHORITY="$home_authority"
/usr/bin/xdpyinfo -display "$DISPLAY" >/dev/null

/usr/bin/dbus-update-activation-environment --systemd \
  DISPLAY XAUTHORITY XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
/usr/bin/systemctl --user import-environment \
  DISPLAY XAUTHORITY XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS

/usr/bin/xset s off
/usr/bin/xset -dpms
primary=$(/usr/bin/xrandr --query | /usr/bin/awk '$2 == "connected" && $3 == "primary" { print $1; exit }')
if [[ -z "$primary" ]]; then
  primary=$(/usr/bin/xrandr --query | /usr/bin/awk '$2 == "connected" { print $1; exit }')
fi
[[ -n "$primary" ]]
/usr/bin/xrandr --output "$primary" --mode 1440x900
[[ $(/usr/bin/xrandr --current | /usr/bin/awk '/\*/ { print $1; exit }') == 1440x900 ]]

/usr/bin/gsettings set org.gnome.desktop.interface toolkit-accessibility true
/usr/bin/gsettings set org.gnome.desktop.interface color-scheme 'default'
/usr/bin/gsettings set org.gnome.desktop.interface gtk-theme 'Yaru'
/usr/bin/gsettings set org.gnome.desktop.session idle-delay 'uint32 0'
/usr/bin/gsettings set org.gnome.desktop.screensaver lock-enabled false
/usr/bin/gsettings set org.gnome.desktop.screensaver idle-activation-enabled false
/usr/bin/gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-timeout 0
/usr/bin/gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-battery-timeout 0
SESSION_SETUP
as_root /usr/bin/install -m 0755 "$session_setup" /usr/local/libexec/maclab/session-setup.sh

user_unit="$work/maclab-session.service"
cat > "$user_unit" <<'USER_UNIT'
[Unit]
Description=Prepare the maclab X11 automation session
After=graphical-session-pre.target
PartOf=graphical-session.target

[Service]
Type=oneshot
Environment=DISPLAY=:0
ExecStart=/usr/local/libexec/maclab/session-setup.sh
RemainAfterExit=yes
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
USER_UNIT
as_root /usr/bin/install -d -o admin -g admin -m 0755 /home/admin/.config/systemd/user
as_root /usr/bin/install -o admin -g admin -m 0644 "$user_unit" \
  /home/admin/.config/systemd/user/maclab-session.service
as_root /usr/bin/install -d -o admin -g admin -m 0755 \
  /home/admin/.config/systemd/user/default.target.wants
as_root /usr/bin/ln -sfn ../maclab-session.service \
  /home/admin/.config/systemd/user/default.target.wants/maclab-session.service

sudoers="$work/maclab-sudoers"
cat > "$sudoers" <<'SUDOERS'
Cmnd_Alias MACLAB_DEB_INSTALL = /usr/bin/apt-get install --yes --no-install-recommends --no-remove /tmp/maclab-artifacts/artifact.deb, /usr/bin/dpkg --install /tmp/maclab-artifacts/artifact.deb
Cmnd_Alias MACLAB_APPIMAGE_INSTALL = /usr/bin/install -d -m 0755 /opt/maclab/apps, /usr/bin/install -m 0755 /tmp/maclab-artifacts/* /opt/maclab/apps/*.AppImage
Cmnd_Alias MACLAB_DIAGNOSTICS = /usr/bin/journalctl *, /usr/bin/coredumpctl *
admin ALL=(root) NOPASSWD: MACLAB_DEB_INSTALL, MACLAB_APPIMAGE_INSTALL, MACLAB_DIAGNOSTICS
SUDOERS
as_root /usr/sbin/visudo -cf "$sudoers"
as_root /usr/bin/install -d -m 0755 /etc/sudoers.d
as_root /usr/bin/install -m 0440 "$sudoers" /etc/sudoers.d/maclab
as_root /usr/sbin/usermod -a -G adm,systemd-journal admin

for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
  as_root /usr/bin/systemctl disable --now "$unit" >/dev/null 2>&1 || true
  as_root /usr/bin/systemctl mask "$unit" >/dev/null
done
for unit in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
  as_root /usr/bin/systemctl mask "$unit" >/dev/null
done

as_root /usr/bin/systemctl enable ssh.service gdm3.service
if [[ $architecture == arm64 ]]; then
  as_root /usr/bin/apt-get check
  /usr/bin/date -u +%FT%TZ > "$work/updated-at"
  as_root /usr/bin/install -m 0644 "$work/updated-at" /usr/local/libexec/maclab/updated-at
fi
as_root /usr/bin/sync
printf '%s\n' 'PASS: Linux guest provisioning complete'
