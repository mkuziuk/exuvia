#!/bin/zsh

# The dividing line between what a Windows golden image bakes in and what the
# harness ships to a guest at run time. The platform adapter and the template
# bootstrapper both source this so the two can never disagree about which side
# of that line a file is on.

: ${MACLAB_WINDOWS_GUEST_ROOT:='C:\ProgramData\maclab'}
: ${MACLAB_WINDOWS_UI:="$MACLAB_WINDOWS_GUEST_ROOT\\winapp.exe"}
: ${MACLAB_WINDOWS_INSTALLER:="$MACLAB_WINDOWS_GUEST_ROOT\\install-artifact.ps1"}
: ${MACLAB_WINDOWS_BRIDGE_CLIENT:="$MACLAB_WINDOWS_GUEST_ROOT\\bridge-client.ps1"}
: ${MACLAB_WINDOWS_RUNNER:="$MACLAB_WINDOWS_GUEST_ROOT\\interactive-runner.ps1"}

# Guest helpers the harness uploads on every `up`, emitted tab-separated as
# source basename and placement.
#
# `run-owned` helpers go in a directory the SSH session creates for itself. That
# is not a stylistic choice: the image's own C:\ProgramData\maclab\*.ps1 files
# were written by the elevated provisioner, and an OpenSSH session — whose token
# is not elevated — cannot overwrite them. A directory the session creates is
# owned by the session, so it can write there freely. The host decides where it
# invokes these two from, so moving them costs nothing.
#
# `fixed` means the guest path is baked into the image and cannot move: the
# registered \Maclab\Interactive task names the runner's exact path, and
# re-registering it needs elevation the harness does not have.
windows_runtime_helper_specs() {
  printf '%s\t%s\n' \
    bridge-client.ps1 run-owned \
    install-artifact.ps1 run-owned \
    interactive-runner.ps1 fixed
}

windows_runtime_helper_source() {
  local name=$1 path="${MACLAB_HOME:?}/libexec/guest/windows/$1"
  [[ "$name" == *.ps1 && "$name" != */* && "$name" != *..* ]] || return 2
  [[ -f "$path" && ! -L "$path" ]] || return 2
  print -r -- "$path"
}

# The provisioning payload is exactly what an image bakes in and the harness
# cannot replace afterwards: the host-side preparer, the shared guest
# provisioner, the template verifier, and the pinned WinApp build. The run-time
# helpers above are deliberately absent. Hashing them forced a full image
# rebuild for edits that never reached an already-built image, which made every
# helper edit look like template drift.
#
# File contents are hashed rather than shasum's path-bearing output, so the
# value is the same from a worktree, a clone, and the merged main checkout.
windows_provision_payload_sha256() {
  local home=${MACLAB_HOME:-} file digest payload=""
  [[ -n "$home" ]] || return 2
  for file in \
    "$home/libexec/template/windows/prepare-guest.ps1" \
    "$home/libexec/template/windows/verify-template.ps1" \
    "$home/libexec/guest/windows/provision-template.ps1"; do
    [[ -f "$file" && ! -L "$file" ]] || return 2
    digest=$(/usr/bin/shasum -a 256 -- "$file" | /usr/bin/awk '{print $1}') || return 2
    [[ "$digest" =~ '^[0-9a-f]{64}$' ]] || return 2
    payload+="${file:t} $digest"$'\n'
  done
  payload+="winapp $MACLAB_WINAPP_VERSION $MACLAB_WINAPP_ARM64_SHA256"$'\n'
  print -rn -- "$payload" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}
