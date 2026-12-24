#!/bin/zsh
set -euo pipefail

action=${1:-}
peekaboo=${2:-}
bridge_socket=${3:-}
app=${4:-}
snapshot=${5:-}
element_id=${6:-}
window_title=${7:-}
coords=${8:-}

if [[ -z "$action" || -z "$peekaboo" || -z "$bridge_socket" || -z "$app" || -z "$snapshot" || -z "$element_id" || -z "$coords" ]]; then
  exit 64
fi

typeset -a target
target=(--app "$app")
[[ -z "$window_title" ]] || target+=(--window-title "$window_title")

# `--foreground` because a click that does not raise the window first lands on
# whatever is actually frontmost. Apps that own an invisible helper window are
# the common case here, and a miss is silent: the click reports nothing useful,
# the caret never enters the field, and everything after it types into the void.
focus_field() {
  /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$bridge_socket" \
    "$peekaboo" click --coords "$coords" --global-coords --foreground "${target[@]}" --json >/dev/null 2>&1
}

erase_field() {
  /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$bridge_socket" \
    "$peekaboo" type --clear "${target[@]}" --json >/dev/null 2>&1
}

case "$action" in
  type)
    # Focus is mandatory: without it the value would be typed into whatever holds
    # the caret, which is the one outcome worse than not typing it at all.
    focus_field || exit 10
    # The erase before typing is hygiene, not safety — the field is expected to be
    # empty already, and an empty field is exactly where `--clear` has the least
    # to do and the most reason to report nothing. Treating that as fatal aborted
    # the script before the secret was ever read, which then read downstream as a
    # field that could not be cleared, and stranded the whole run.
    erase_field || true
    IFS= read -r secret
    escaped=${secret//\\/\\\\}
    /usr/bin/env "PEEKABOO_BRIDGE_SOCKET=$bridge_socket" \
      "$peekaboo" type "${target[@]}" --json -- "$escaped" >/dev/null 2>&1
    ;;
  clear)
    # The safety-critical direction. This one runs when the field may hold a real
    # value, so both halves must genuinely succeed — a tolerated failure here
    # would leave a credential on screen and report that it had been removed.
    focus_field || exit 11
    erase_field || exit 12
    ;;
  *)
    exit 64
    ;;
esac
