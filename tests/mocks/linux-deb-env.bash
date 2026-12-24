# Loaded only by the isolated guest installer test via BASH_ENV.
dpkg() { [[ $1 == --print-architecture ]] && echo arm64; }
dpkg-deb() {
  case "$3" in
    Architecture) echo "$MOCK_DEB_ARCH" ;;
    Package) echo fixture ;;
    Version) echo 1.0 ;;
    *) return 1 ;;
  esac
}
dpkg-query() {
  local name=fixture
  [[ $MOCK_DEB_ARCH == all ]] || name+=":$MOCK_DEB_ARCH"
  case "$1" in
    -L) [[ $2 == "$name" ]] && echo "$MOCK_DEB_ROOT/applications/fixture.desktop" ;;
    -W) [[ $3 == "$name" ]] && echo "install ok installed ${MOCK_DEB_VERSION:-1.0}" ;;
    *) return 1 ;;
  esac
}
function /usr/local/libexec/maclab/check-linux-x64 { return 0; }
function /usr/bin/apt-get {
  [[ $* == "--simulate -o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts=- --no-install-recommends --no-remove install $MOCK_DEB_ROOT/artifact.deb" &&
      ${MOCK_DEB_SOLVABLE:-yes} == yes ]]
}
function /usr/bin/apt-cache { echo "SHA256: ${MOCK_DEB_SHA:-submitted}"; }
function /usr/bin/sha256sum { echo "submitted  $1"; }
sudo() { echo "$*" >> "$MOCK_DEB_ROOT/invocations"; }
