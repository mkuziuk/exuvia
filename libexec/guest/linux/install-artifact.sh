#!/usr/bin/env bash
set -euo pipefail

if (( $# < 1 || $# > 3 )) || [[ $# == 3 && $3 != --linux-x64 ]]; then
  printf 'usage: install-artifact.sh ARTIFACT [APP_NAME [--linux-x64]]\n' >&2
  exit 64
fi

artifact=$1
wanted_name=${2:-}
[[ -f "$artifact" && ! -L "$artifact" ]] \
  || { printf 'BLOCKED: artifact must be a regular non-symlink file\n' >&2; exit 65; }

blocked() {
  printf 'BLOCKED: %s\n' "$1" >&2
  exit 65
}

guest_architecture=$(dpkg --print-architecture)
target=$guest_architecture
if [[ ${3:-} == --linux-x64 ]]; then
  [[ "$guest_architecture" == arm64 ]] || blocked "Linux translation requires an ARM64 guest"
  /usr/local/libexec/maclab/check-linux-x64 >/dev/null || blocked "Linux x64 translation is unavailable"
  target=amd64
fi

desktop_value() {
  local file=$1 key=$2
  awk -F= -v wanted="$key" '
    /^\[Desktop Entry\]$/ { in_entry=1; next }
    /^\[/ { in_entry=0 }
    in_entry && $1 == wanted { sub(/^[^=]*=/, ""); print; exit }
  ' "$file"
}

select_desktop() {
  local package=$1 candidate id display_name
  local -a candidates=() matches=()
  while IFS= read -r candidate; do
    [[ "$candidate" == /usr/share/applications/*.desktop || "$candidate" == /usr/local/share/applications/*.desktop ]] || continue
    [[ -f "$candidate" ]] && candidates+=("$candidate")
  done < <(dpkg-query -L "$package")

  if [[ -n "$wanted_name" ]]; then
    for candidate in "${candidates[@]}"; do
      id=${candidate##*/}
      id=${id%.desktop}
      display_name=$(desktop_value "$candidate" Name)
      if [[ "$wanted_name" == "$id" || "$wanted_name" == "$display_name" ]]; then
        matches+=("$candidate")
      fi
    done
    candidates=("${matches[@]}")
  fi

  (( ${#candidates[@]} == 1 )) || blocked "expected exactly one installed desktop entry, found ${#candidates[@]}"
  printf '%s\n' "${candidates[0]}"
}

case "$artifact" in
  *.deb)
    architecture=$(dpkg-deb --field "$artifact" Architecture 2>/dev/null) || blocked "invalid Debian package"
    [[ "$architecture" == "$target" || ( "$architecture" == all && "$target" == "$guest_architecture" ) ]] \
      || blocked "unsupported Debian package architecture: $architecture"
    package=$(dpkg-deb --field "$artifact" Package 2>/dev/null) || blocked "Debian package has no package name"
    version=$(dpkg-deb --field "$artifact" Version 2>/dev/null) || blocked "Debian package has no version"
    [[ "$package" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || blocked "Debian package name is invalid"

    installed="$package"
    [[ "$architecture" == all ]] || installed+=":$architecture"
    # APT can prefer a mirror over a supplied DEB of the same version. Ask its
    # solver about local dependencies first, with all repository lists hidden.
    # For self-contained installs, give the verified upload directly to dpkg.
    if /usr/bin/apt-get --simulate -o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts=- \
      --no-install-recommends --no-remove install "$artifact" >/dev/null 2>&1; then
      sudo /usr/bin/dpkg --install "$artifact"
    else
      # Preserve dependency resolution for applications needing more packages.
      # Refuse a repository candidate with the same version but different bytes.
      digest=$(/usr/bin/sha256sum "$artifact")
      digest=${digest%% *}
      while read -r field value; do
        [[ "$field" != SHA256: || "$value" == "$digest" ]] \
          || blocked "repository DEB differs from the submitted package"
      done < <(/usr/bin/apt-cache show "$installed=$version" 2>/dev/null)
      sudo /usr/bin/apt-get install --yes --no-install-recommends --no-remove "$artifact"
    fi
    [[ $(dpkg-query -W -f='${Status} ${Version}' "$installed") == "install ok installed $version" ]] \
      || blocked "the requested DEB version was not installed"
    desktop_entry=$(select_desktop "$installed")
    desktop_id=${desktop_entry##*/}
    desktop_id=${desktop_id%.desktop}
    executable=$(desktop_value "$desktop_entry" Exec)
    [[ -n "$executable" ]] || blocked "desktop entry has no executable"

    printf 'INSTALLED_APP=desktop:%s\n' "$desktop_id"
    printf 'PACKAGE_NAME=%s\n' "$package"
    printf 'PACKAGE_VERSION=%s\n' "$version"
    printf 'ARCHITECTURE=%s\n' "$architecture"
    printf 'DESKTOP_ENTRY=%s\n' "$desktop_entry"
    printf 'EXECUTABLE=%s\n' "$executable"
    /usr/bin/file --brief -- "$artifact"
    ;;

  *.AppImage|*.appimage)
    file_output=$(/usr/bin/file --brief -- "$artifact") || blocked "could not inspect AppImage"
    case "$target:$file_output" in
      arm64:ELF*ARM\ aarch64*) architecture=arm64 ;;
      amd64:ELF*x86-64*) architecture=amd64 ;;
      *) blocked "AppImage architecture does not match the $target target" ;;
    esac
    if [[ ${3:-} == --linux-x64 ]]; then
      # The AppImage runtime is an ELF with the AI signature at offset 8.
      signature=$(/usr/bin/od -An -tx1 -j8 -N3 "$artifact" | /usr/bin/tr -d '[:space:]')
      [[ "$signature" == 414901 || "$signature" == 414902 ]] || blocked "invalid x64 AppImage signature"
      architecture=x86_64
    fi
    app_name=${wanted_name:-${artifact##*/}}
    app_name=${app_name%.AppImage}
    app_name=${app_name%.appimage}
    [[ "$app_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || blocked "AppImage name is unsafe; pass --app-name with a safe name"
    destination="/opt/maclab/apps/$app_name.AppImage"
    sudo /usr/bin/install -d -m 0755 /opt/maclab/apps
    sudo /usr/bin/install -m 0755 "$artifact" "$destination"

    printf 'INSTALLED_APP=exec:%s\n' "$destination"
    printf 'PACKAGE_NAME=%s\n' "$app_name"
    printf 'PACKAGE_VERSION=\n'
    printf 'ARCHITECTURE=%s\n' "$architecture"
    printf 'DESKTOP_ENTRY=\n'
    printf 'EXECUTABLE=%s\n' "$destination"
    printf '%s\n' "$file_output"
    ;;

  *.tar.gz|*.tgz)
    blocked '.tar.gz artifacts have no deterministic installation contract'
    ;;
  *.flatpak|*.flatpakref)
    blocked 'Flatpak artifacts are not supported'
    ;;
  *.snap)
    blocked 'Snap artifacts are not supported'
    ;;
  *)
    blocked "unsupported Linux artifact type: ${artifact##*/}"
    ;;
esac
