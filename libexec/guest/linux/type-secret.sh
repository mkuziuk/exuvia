#!/usr/bin/env bash
set -euo pipefail

if (( $# != 6 )); then
  exit 64
fi

action=$1
app=$2
window_title=$3
element_id=$4
x=$5
y=$6

[[ -n "$app" && -n "$element_id" ]] || exit 64
[[ "$x" =~ ^-?[0-9]+$ && "$y" =~ ^-?[0-9]+$ ]] || exit 64

typeset -a target=(--app "$app")
if [[ -n "$window_title" ]]; then
  target+=(--window-title "$window_title")
fi

focus_field() {
  # The host checked the original bounds. Recheck the live role and focus
  # instead of trusting an old position or a reused accessibility path.
  /usr/local/bin/maclab-linux-ui click \
    --element-id "$element_id" "${target[@]}" --require-password --json </dev/null >/dev/null 2>&1
}

erase_field() {
  /usr/bin/xdotool key --clearmodifiers ctrl+a BackSpace </dev/null >/dev/null 2>&1
}

case "$action" in
  type)
    focus_field || exit 10
    # The verified field is expected to be empty before entry, so pre-type
    # clearing is hygiene. It must not prevent a valid secret from being read.
    erase_field || true

    IFS= read -r secret || exit 13
    [[ -n "$secret" && ! "$secret" == *$'\r'* ]] || exit 13
    extra=''
    if IFS= read -r extra || [[ -n "$extra" ]]; then
      exit 13
    fi
    # Keep the value out of process arguments, including during validation.
    secret_bytes=$(builtin printf '%s' "$secret" | /usr/bin/wc -c)
    (( secret_bytes >= 1 && secret_bytes <= 4096 )) || exit 13
    builtin printf '%s' "$secret" | /usr/bin/iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || exit 13

    builtin printf '%s' "$secret" | /usr/bin/xdotool type --clearmodifiers --delay 1 --file - >/dev/null 2>&1
    unset secret
    ;;
  clear)
    # Clearing is safety-critical: both exact-field focus and erasure must be
    # proven successful before the harness may capture any further evidence.
    focus_field || exit 11
    erase_field || exit 12
    ;;
  *)
    exit 64
    ;;
esac
