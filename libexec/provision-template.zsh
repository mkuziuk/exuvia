#!/bin/zsh
set -euo pipefail

if (( $# != 5 )); then
  print -u2 "usage: provision-template.zsh APP_ZIP CLI_TGZ PUBLIC_KEY EXPECTED_VERSION EXPECTED_TEAM_ID"
  exit 64
fi

app_archive=$1
cli_archive=$2
public_key_file=$3
expected_version=$4
expected_team=$5
work=$(mktemp -d /tmp/maclab-provision.XXXXXX)
trap '/bin/rm -rf "$work"' EXIT INT TERM

sudo_with_initial_password() {
  print -r -- admin | /usr/bin/sudo -S -p '' "$@"
}

mkdir -p "$work/app" "$work/cli"
/usr/bin/ditto -x -k "$app_archive" "$work/app"
/usr/bin/tar -xzf "$cli_archive" -C "$work/cli"
app=$(/usr/bin/find "$work/app" -maxdepth 4 -type d -name Peekaboo.app -print -quit)
cli=$(/usr/bin/find "$work/cli" -maxdepth 4 -type f -name peekaboo -perm +111 -print -quit)
[[ -n "$app" && -n "$cli" ]] || { print -u2 "Peekaboo archives have an unexpected layout"; exit 65; }

for signed_item in "$app" "$cli"; do
  /usr/bin/codesign --verify --deep --strict "$signed_item"
  team=$(/usr/bin/codesign -dv --verbose=4 "$signed_item" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p' | /usr/bin/head -1)
  [[ "$team" == "$expected_team" ]] || { print -u2 "unexpected Peekaboo Team ID"; exit 65; }
done
[[ "$($cli --version | /usr/bin/head -1)" == *"$expected_version"* ]] || { print -u2 "unexpected Peekaboo version"; exit 65; }

sudo_with_initial_password /bin/rm -rf /Applications/Peekaboo.app
sudo_with_initial_password /usr/bin/ditto "$app" /Applications/Peekaboo.app
sudo_with_initial_password /usr/bin/install -d -m 755 /usr/local/bin
sudo_with_initial_password /usr/bin/install -m 755 "$cli" /usr/local/bin/peekaboo

install -d -m 700 "$HOME/.ssh"
/bin/cp "$public_key_file" "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"

/usr/bin/defaults -currentHost write com.apple.screensaver idleTime -int 0
/usr/bin/defaults write com.apple.screensaver askForPassword -int 0
/usr/bin/defaults write com.apple.screensaver askForPasswordDelay -int 0
sudo_with_initial_password /usr/bin/pmset -a sleep 0 displaysleep 0 disksleep 0 hibernatemode 0

launch_agents="$HOME/Library/LaunchAgents"
install -d -m 755 "$launch_agents"
plist="$launch_agents/com.maclab.peekaboo.plist"
/usr/bin/plutil -create xml1 "$plist"
/usr/bin/plutil -insert Label -string com.maclab.peekaboo "$plist"
/usr/bin/plutil -insert ProgramArguments -json '["/usr/bin/open","-gja","/Applications/Peekaboo.app"]' "$plist"
/usr/bin/plutil -insert RunAtLoad -bool true "$plist"

sshd_config="$work/maclab.conf"
printf '%s\n' \
  'PasswordAuthentication no' \
  'KbdInteractiveAuthentication no' \
  'ChallengeResponseAuthentication no' > "$sshd_config"
sudo_with_initial_password /usr/bin/install -d -m 755 /etc/ssh/sshd_config.d
sudo_with_initial_password /usr/bin/install -m 644 "$sshd_config" /etc/ssh/sshd_config.d/maclab.conf
sudoers="$work/maclab-sudoers"
printf '%s\n' 'admin ALL=(root) NOPASSWD: /bin/rm, /usr/bin/ditto, /usr/bin/xattr' > "$sudoers"
sudo_with_initial_password /usr/sbin/visudo -cf "$sudoers"
sudo_with_initial_password /usr/bin/install -d -m 755 /etc/sudoers.d
sudo_with_initial_password /usr/bin/install -m 440 "$sudoers" /etc/sudoers.d/maclab
sudo_with_initial_password /usr/sbin/sshd -t

/usr/bin/open -gja /Applications/Peekaboo.app
print -r -- "PASS: guest provisioning complete"
