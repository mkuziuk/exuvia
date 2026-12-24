#!/bin/zsh
set -euo pipefail

if (( $# < 1 || $# > 2 )); then
  print -u2 "usage: install-artifact.zsh ARTIFACT [APP_NAME]"
  exit 64
fi

artifact=$1
wanted_name=${2:-}
work_dir=$(mktemp -d /tmp/maclab-install.XXXXXX)
mount_point=""

cleanup() {
  if [[ -n "$mount_point" ]]; then
    /usr/bin/hdiutil detach "$mount_point" -quiet >/dev/null 2>&1 || true
  fi
  /bin/rm -rf "$work_dir"
}
trap cleanup EXIT INT TERM

select_app() {
  local root=$1
  local -a apps
  apps=("${(@f)$(/usr/bin/find "$root" -maxdepth 4 -type d -name '*.app' -prune -print)}")
  apps=("${(@)apps:#}")
  if [[ -n "$wanted_name" ]]; then
    local -a matching
    local candidate
    matching=()
    for candidate in "${apps[@]}"; do
      [[ "${candidate:t}" == "$wanted_name.app" ]] && matching+=("$candidate")
    done
    apps=("${matching[@]}")
  fi
  if (( ${#apps} != 1 )); then
    print -u2 "BLOCKED: expected exactly one app bundle, found ${#apps}"
    (( ${#apps} > 0 )) && printf '%s\n' "${apps[@]}" >&2
    exit 65
  fi
  print -r -- "$apps[1]"
}

case "$artifact" in
  *.app)
    source_app=$artifact
    ;;
  *.zip)
    /usr/bin/ditto -x -k "$artifact" "$work_dir/unpacked"
    source_app=$(select_app "$work_dir/unpacked")
    ;;
  *.dmg)
    plist_file="$work_dir/attach.plist"
    /usr/bin/hdiutil attach "$artifact" -readonly -nobrowse -plist > "$plist_file"
    index=0
    while true; do
      candidate=$(/usr/libexec/PlistBuddy -c "Print :system-entities:$index:mount-point" "$plist_file" 2>/dev/null || true)
      if [[ -n "$candidate" ]]; then
        mount_point=$candidate
        break
      fi
      (( index += 1 ))
      if (( index > 32 )); then
        print -u2 "BLOCKED: DMG attached without a mount point"
        exit 67
      fi
    done
    source_app=$(select_app "$mount_point")
    ;;
  *)
    print -u2 "BLOCKED: unsupported artifact type: $artifact"
    exit 66
    ;;
esac

app_name=${source_app:t}
destination="/Applications/$app_name"
sudo /bin/rm -rf "$destination"
sudo /usr/bin/ditto "$source_app" "$destination"
sudo /usr/bin/xattr -dr com.apple.quarantine "$destination" 2>/dev/null || true

plist_path="$destination/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist_path" 2>/dev/null || true)
short_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist_path" 2>/dev/null || true)
bundle_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist_path" 2>/dev/null || true)
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist_path" 2>/dev/null || true)

print -r -- "INSTALLED_APP=$destination"
print -r -- "BUNDLE_ID=$bundle_id"
print -r -- "SHORT_VERSION=$short_version"
print -r -- "BUNDLE_VERSION=$bundle_version"
print -r -- "EXECUTABLE=$executable"
if [[ -n "$executable" && -e "$destination/Contents/MacOS/$executable" ]]; then
  /usr/bin/file "$destination/Contents/MacOS/$executable"
fi
/usr/bin/codesign -dv --verbose=4 "$destination" 2>&1 || true
/usr/sbin/spctl -a -vv -t exec "$destination" 2>&1 || true
