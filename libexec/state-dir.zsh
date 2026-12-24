#!/bin/zsh
# A configured checkout can reuse a verified state root in place. Never
# relocate VMX files or silently fall back to an independent set of locks.
if [[ -z ${MACLAB_STATE_DIR:-} ]]; then
  state_file_path="$MACLAB_HOME/config/state-dir.local"
  if [[ -e "$state_file_path" || -L "$state_file_path" ]]; then
    [[ -f "$state_file_path" && ! -L "$state_file_path" && -r "$state_file_path" ]] || {
      print -u2 'BLOCKED: config/state-dir.local must be a readable regular file'
      exit 2
    }
    MACLAB_STATE_DIR=$(<"$state_file_path")
    [[ "$MACLAB_STATE_DIR" == /* && "$MACLAB_STATE_DIR" != / &&
       "$MACLAB_STATE_DIR" != *$'\n'* && -d "$MACLAB_STATE_DIR" &&
       "$MACLAB_STATE_DIR" == "${MACLAB_STATE_DIR:A}" ]] || {
      print -u2 'BLOCKED: config/state-dir.local must name an existing absolute, non-symlink state directory'
      exit 2
    }
  else
    MACLAB_STATE_DIR="$MACLAB_HOME/.state"
  fi
  unset state_file_path
fi
typeset -grx MACLAB_STATE_DIR
