#!/bin/zsh
# A configured checkout can reuse a verified state root in place. Never
# relocate VMX files or silently fall back to an independent set of locks.
if [[ -z ${EXUVIA_STATE_DIR:-} ]]; then
  state_file_path="$EXUVIA_HOME/config/state-dir.local"
  if [[ -e "$state_file_path" || -L "$state_file_path" ]]; then
    [[ -f "$state_file_path" && ! -L "$state_file_path" && -r "$state_file_path" ]] || {
      print -u2 'BLOCKED: config/state-dir.local must be a readable regular file'
      exit 2
    }
    EXUVIA_STATE_DIR=$(<"$state_file_path")
    [[ "$EXUVIA_STATE_DIR" == /* && "$EXUVIA_STATE_DIR" != / &&
       "$EXUVIA_STATE_DIR" != *$'\n'* && -d "$EXUVIA_STATE_DIR" &&
       "$EXUVIA_STATE_DIR" == "${EXUVIA_STATE_DIR:A}" ]] || {
      print -u2 'BLOCKED: config/state-dir.local must name an existing absolute, non-symlink state directory'
      exit 2
    }
  else
    EXUVIA_STATE_DIR="$EXUVIA_HOME/.state"
  fi
  unset state_file_path
fi
typeset -grx EXUVIA_STATE_DIR
