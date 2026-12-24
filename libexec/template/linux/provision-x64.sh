#!/usr/bin/env bash
# Only the dedicated Ubuntu ARM guest gets the Apple runtime and amd64 packages.
set -euo pipefail
[[ $EUID == 0 && $(dpkg --print-architecture) == arm64 ]]
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
lib=/usr/local/libexec/maclab
runtime=/mnt/maclab-rosetta
install -d -m 0755 "$runtime" /etc/binfmt.d "$lib"

# This virtiofs device exports the system interpreter only, never a host path.
if ! grep -q '^maclab-rosetta ' /etc/fstab; then
  echo 'maclab-rosetta /mnt/maclab-rosetta virtiofs ro,nodev,nosuid,nofail,x-systemd.before=systemd-binfmt.service 0 0' >> /etc/fstab
fi
mountpoint -q "$runtime" || mount "$runtime"
[[ -x $runtime/rosetta ]]
# Match little-endian 64-bit x86 ET_EXEC and ET_DYN. Ignore OSABI and the
# ELF padding used by AppImage for its AI marker. Open the interpreter on
# registration, after the read-only runtime is mounted.
cat > /etc/binfmt.d/maclab-rosetta.conf <<'BINFMT'
:maclab-rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00\x00\x00\x00\xfe\xff\xff\xff:/mnt/maclab-rosetta/rosetta:F
BINFMT
systemctl daemon-reload
systemctl restart systemd-binfmt.service

# The ARM ports archive has no amd64 indices. Constrain the pinned image's
# existing entries before enabling multiarch, including on a staging retry.
if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]]; then
  sed -i -e '/^Architectures:/d' -e '/^Types:/a Architectures: arm64' /etc/apt/sources.list.d/ubuntu.sources
fi
if [[ -f /etc/apt/sources.list ]]; then
  sed -i -E '/ubuntu-ports/ s/^deb +http/deb [arch=arm64] http/' /etc/apt/sources.list
fi
cat > /etc/apt/sources.list.d/maclab-amd64.sources <<'SOURCES'
Types: deb
URIs: https://archive.ubuntu.com/ubuntu
Suites: noble noble-updates noble-security
Components: main universe
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
SOURCES
dpkg --add-architecture amd64
apt-get --error-on=any update
apt-get install --yes --no-install-recommends --no-remove \
  libc6:amd64 libstdc++6:amd64 libgtk-3-0t64:amd64 libfuse2t64:amd64 \
  libnss3:amd64 libasound2t64:amd64 libgbm1:amd64 libgl1:amd64

# Verify with a real, dynamically linked GTK editor from the signed Ubuntu
# archive. Extract only the proof binary. Functional clones can install the
# original DEB from scratch, without a second package download.
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
chown _apt:root "$work"
cd "$work"
apt-get download l3afpad:amd64=0.8.18.1.11-4build2
set -- l3afpad_*_amd64.deb
[[ $# == 1 && $(dpkg-deb -f "$1" Architecture) == amd64 ]]
printf '%s  %s\n' 77a385298053735a00a7b293f8015a90e6cfb6376601bb1ca14c1282c3f503a9 "$1" | sha256sum --check -
dpkg-deb -x "$1" extracted
install -m 0755 extracted/usr/bin/l3afpad "$lib/l3afpad"
install -m 0644 "$1" "$lib/fixture-amd64.deb"
cat > "$lib/check-linux-x64" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
[[ $(uname -m) == aarch64 && $(dpkg --print-architecture) == arm64 ]]
dpkg --print-foreign-architectures | grep -Fxq amd64
findmnt --mountpoint /mnt/maclab-rosetta --types virtiofs --source maclab-rosetta --options ro >/dev/null
entry=/proc/sys/fs/binfmt_misc/maclab-rosetta
grep -Fxq enabled "$entry"
grep -Fxq 'interpreter /mnt/maclab-rosetta/rosetta' "$entry"
loader=/lib64/ld-linux-x86-64.so.2
[[ $(file -Lb "$loader") == ELF*x86-64* ]]
"$loader" --verify /usr/local/libexec/maclab/l3afpad
echo 'maclab-rosetta-x86_64'
PROBE
chmod 0755 "$lib/check-linux-x64"
"$lib/check-linux-x64"
