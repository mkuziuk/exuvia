#!/bin/zsh
# Shortcuts use exactly the same persisted run and platform adapters as the
# individual commands. Only the executor can judge product assertions.

checkpoint_name() {
  [[ "$1" =~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$' ]] \
    || fail "checkpoint name must be 1–64 letters, digits, _ or -, starting with a letter or digit" 64
}

capture_checkpoint() {
  local run_id=$1 name=$2 result platform remote base
  shift 2
  checkpoint_name "$name"
  result=$(state_get "$run_id" result_dir) || return 2
  platform=$(run_platform "$run_id") || return 2
  base="$result/evidence/$name"
  [[ -d "$result/evidence" && ! -L "$result/evidence" && ! -e "$base.png" && ! -L "$base.png" \
     && ! -e "$base.json" && ! -L "$base.json" ]] || fail "BLOCKED: unsafe or used checkpoint: $name" 2
  if [[ "$platform" == windows ]]; then
    remote="C:\\Windows\\Temp\\maclab-${run_id}-$name.png"
  else
    remote="/tmp/maclab-${run_id}-$name.png"
  fi
  cmd_ui --run-id "$run_id" -- see "$@" --json --path "$remote" > "$base.json" \
    || fail "BLOCKED: capture failed; see $base.json" 2
  "$MACLAB_JQ_BIN" -e --arg remote "$remote" '
    .success == true and (.data.snapshot_id | type == "string" and length > 0) and
    (.data.ui_elements | type == "array") and
    (.data.screenshot_raw // .data.image_path // .data.screenshot.filePath // .data.screenshot.path) == $remote
  ' "$base.json" >/dev/null || fail "BLOCKED: incomplete capture; see $base.json" 2
  cmd_pull --run-id "$run_id" "$remote" "evidence/$name.png" >/dev/null \
    || fail "BLOCKED: could not pull $name.png" 2
  [[ -f "$base.png" && ! -L "$base.png" && $(/usr/bin/file -b "$base.png") == 'PNG image data,'* ]] \
    || fail "BLOCKED: invalid PNG at $base.png" 2
}

macos_capture_setup() {
  local run_id=$1 dir=$2 name=${3:-setup-desktop} snapshot button
  capture_checkpoint "$run_id" "$name" --mode screen
  if [[ "$name" == (setup-desktop|setup-prelaunch) ]] && "$MACLAB_JQ_BIN" -e '.data.is_dialog == false and .data.application_name != "UserNotificationCenter"' "$dir/$name.json" >/dev/null; then
    [[ "$name" != setup-prelaunch ]] || return 0
    add_timeline_entry "$run_id" "Desktop ready" "Captured the guest desktop with no capture dialog." PASS "evidence/$name.png" "evidence/$name.json"
    return
  fi
  "$MACLAB_JQ_BIN" -e '.data | .application_name == "UserNotificationCenter" and .is_dialog == true' "$dir/$name.json" >/dev/null \
    || fail "BLOCKED: unexpected guest dialog; inspect $dir/$name.png" 2
  capture_checkpoint "$run_id" consent-before --mode screen --app UserNotificationCenter
  snapshot=$("$MACLAB_JQ_BIN" -er '.data.snapshot_id | select(test("^[0-9]+-[0-9]+$"))' "$dir/consent-before.json") \
    || fail "BLOCKED: invalid guest permission snapshot" 2
  button=$("$MACLAB_JQ_BIN" -er '
    .data | select(.application_name == "UserNotificationCenter" and .is_dialog == true) |
    select([.ui_elements[] | select(.role == "other" and .label ==
      "“Peekaboo” is requesting to bypass the system private window picker and directly access your screen and audio.")] | length == 1) |
    [.ui_elements[] | select(.role == "button" and .label == "Allow")] |
    select(length == 1 and .[0].is_actionable == true) | .[0].id | select(test("^elem_[0-9]+$"))
  ' "$dir/consent-before.json") || fail "BLOCKED: unrecognized capture dialog; inspect $dir/consent-before.png" 2
  add_timeline_entry "$run_id" "Peekaboo consent" "Identified the guest capture renewal and its unique Allow button." PASS evidence/consent-before.png evidence/consent-before.json
  cmd_ui --run-id "$run_id" -- click --app UserNotificationCenter --on "$button" --snapshot "$snapshot" --json > "$dir/consent-allow.json" \
    && "$MACLAB_JQ_BIN" -e '.success == true' "$dir/consent-allow.json" >/dev/null \
    || fail "BLOCKED: guest capture permission action failed" 2
  capture_checkpoint "$run_id" consent-after --mode screen
  "$MACLAB_JQ_BIN" -e '.data.is_dialog == false and .data.application_name != "UserNotificationCenter"' "$dir/consent-after.json" >/dev/null \
    || fail "BLOCKED: guest capture dialog did not clear" 2
  add_timeline_entry "$run_id" "Desktop ready" "Confirmed the guest capture dialog disappeared." PASS evidence/consent-after.png evidence/consent-after.json
}

macos_activate() {
  local run_id=$1 app=$2 evidence=$3 dir=${3:h} delay selected window=""
  if cmd_ui --run-id "$run_id" -- app switch --to "$app" --verify --json > "$evidence" \
      && "$MACLAB_JQ_BIN" -e '.success == true' "$evidence" >/dev/null; then
    return 0
  fi
  # A longer installation can let the renewal get in front of app launch.
  # This is only a hint to capture the screen. The exact dialog checks
  # above still have to pass before any permission action is allowed.
  if [[ ${evidence:t} == activate.json && ! -e "$dir/consent-before.json" ]] \
      && "$MACLAB_JQ_BIN" -e '.error.message == "App switch verification failed: frontmost is UserNotificationCenter"' "$evidence" >/dev/null; then
    macos_capture_setup "$run_id" "$dir" setup-focus
    macos_activate "$run_id" "$app" "$dir/reactivate.json"
    return
  fi
  # Finder sometimes becomes frontmost as the renewal closes. Allow an
  # asynchronous switch to settle, tracking one unique, stable window.
  if "$MACLAB_JQ_BIN" -e '.error.message == "App switch verification failed: frontmost is Finder"' "$evidence" >/dev/null; then
    for delay in 0.25 0.5 1; do
      /bin/sleep "$delay"
      selected=$(macos_target_window "$run_id" "$app" "" "") || continue
      [[ -n "$window" ]] || window=$("$MACLAB_JQ_BIN" -er .id <<< "$selected")
      if "$MACLAB_JQ_BIN" -ce --argjson id "$window" 'select(.id == $id and .front)' <<< "$selected" > "$dir/focus-confirmed.json"; then
        return 0
      fi
    done
    # Retry activation once only after the authorized renewal, with a fresh
    # non-dialog Finder observation. Never click, type or change window IDs.
    if [[ ${evidence:t} == reactivate.json && -n "$window" && -s "$dir/consent-after.json" ]] \
        && "$MACLAB_JQ_BIN" -e '.secret_bearing == false' "$(require_state "$run_id")" >/dev/null; then
      capture_checkpoint "$run_id" focus-before-retry --mode screen
      if "$MACLAB_JQ_BIN" -e '.data | .application_name == "Finder" and .is_dialog == false' "$dir/focus-before-retry.json" >/dev/null \
          && macos_target_window "$run_id" "$app" "" "" | "$MACLAB_JQ_BIN" -e --argjson id "$window" '.id == $id and .front == false' >/dev/null; then
        add_timeline_entry "$run_id" "App activation" "Finder retained focus after the capture renewal." BLOCKED evidence/focus-before-retry.png evidence/focus-before-retry.json
        if cmd_ui --run-id "$run_id" -- window focus --app "$app" --window-id "$window" --verify --json > "$dir/focus-retry.json" \
            && "$MACLAB_JQ_BIN" -e '.success == true' "$dir/focus-retry.json" >/dev/null \
            && macos_target_window "$run_id" "$app" "" "" | "$MACLAB_JQ_BIN" -ce --argjson id "$window" \
              'select(.id == $id and .front)' > "$dir/focus-confirmed.json"; then
          add_timeline_entry "$run_id" "App activation retry" "Confirmed that the original application window now has keyboard focus." PASS_WITH_RETRY "" evidence/focus-confirmed.json
          return 0
        fi
      fi
    fi
  fi
  fail "BLOCKED: could not activate the launched app; see $evidence" 2
}

# Peekaboo's list windows and window list spell the same properties differently.
# A layer-zero menu surface can be visible even when the real window is dimmed.
macos_target_window() {
  local run_id=$1 app=$2 title=$3 window=$4
  cmd_ui --run-id "$run_id" -- list windows --app "$app" --json |
    "$MACLAB_JQ_BIN" -ce --arg title "$title" --arg window "$window" '
      select(.success == true) | [.data.windows[] |
        (.title // .window_title // "") as $name |
        select((.isOnScreen // .is_on_screen) == true and .isMinimized != true and .layer == 0 and
          ($window == "" or (.window_id | tostring) == $window) and
          (if $title != "" then $name == $title else $window != "" or $name != "" or .subrole == "AXStandardWindow" end))] |
      select(length == 1) | .[0] | select(.window_id | type == "number" and . > 0) |
      {id:.window_id, front:((.isFrontmost // .is_frontmost) == true and (.isKeyWindow // .is_key) == true)}'
}

# The first screen capture can trigger a renewal after launch or even
# between an observation and a click. Resolve it before sending the click,
# never in the middle of typing or after the run has handled credentials.
macos_prepare_target() {
  local run_id=$1 app=$2 title=$3 window=$4 action=$5 selected dir
  selected=$(macos_target_window "$run_id" "$app" "$title" "$window") \
    || fail "BLOCKED: expected one visible app window; check list windows and use an exact target" 2
  window=$("$MACLAB_JQ_BIN" -r .id <<< "$selected")
  if ! "$MACLAB_JQ_BIN" -e '.front' <<< "$selected" >/dev/null; then
    dir="$(state_get "$run_id" result_dir)/evidence"
    if [[ "$action" == (observe|click) && ! -e "$dir/consent-before.json" ]] \
        && "$MACLAB_JQ_BIN" -e --arg app "$app" '.launched_app == $app and .secret_bearing == false' "$(require_state "$run_id")" >/dev/null; then
      macos_capture_setup "$run_id" "$dir" setup-focus
      macos_activate "$run_id" "$app" "$dir/reactivate.json"
      macos_target_window "$run_id" "$app" "$title" "$window" | "$MACLAB_JQ_BIN" -e '.front' >/dev/null \
        || fail "BLOCKED: the app window did not regain focus" 2
    elif [[ "$action" != observe ]]; then
      fail "BLOCKED: requested macOS window does not own keyboard focus" 2
    fi
  fi
  print -r -- "$window"
}

check_start_artifact() {
  local run_id=$1 platform=$2 artifact=$3 app_name=$4 expected arch kind
  # Translation is an explicit application target. The guest CPU stays ARM64.
  expected=$("$MACLAB_JQ_BIN" -er '
    if .linux_x64 == true then
      select(.platform == "linux" and .hypervisor == "tart" and .execution_host == "local"
             and .expected_architecture == "aarch64") | "linux-x64"
    else .expected_architecture end' "$(require_state "$run_id")") \
    || fail "BLOCKED: invalid recorded artifact target" 2
  case "$platform:${artifact:l}" in
    macos:*.app) [[ -d "$artifact" ]] || fail "BLOCKED: expected an app bundle" 2; return ;;
    macos:*.dmg|macos:*.zip|windows:*.msi|windows:*.exe|linux:*.deb|linux:*.appimage) ;;
    *) fail "BLOCKED: unsupported artifact for $platform" 2 ;;
  esac
  [[ -f "$artifact" && ! -L "$artifact" ]] || fail "BLOCKED: expected a regular artifact" 2
  # Reject incompatible CPUs before cloning. The installer remains authoritative.
  case "${artifact:l}" in
    *.deb)
      arch=$(/usr/bin/tar -xOf "${artifact:A}" 'control.tar*' | /usr/bin/tar -xOf - control \
        | /usr/bin/awk '$1 == "Architecture:" { print $2 }') || fail "BLOCKED: unreadable DEB control data" 2
      case "$expected:$arch" in
        linux-x64:amd64|aarch64:arm64|x86_64:amd64|aarch64:all|x86_64:all) ;;
        *) fail "BLOCKED: DEB architecture '$arch' cannot run on $expected" 2 ;;
      esac ;;
    *.exe|*.appimage)
      kind=$(/usr/bin/file -b "${artifact:A}") || fail "BLOCKED: cannot identify artifact" 2
      if [[ "$platform" == windows ]]; then
        [[ "$app_name" =~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' ]] \
          || fail "BLOCKED: portable EXE needs an explicit --app-name" 2
        [[ "$kind" == PE32+* ]] || fail "BLOCKED: expected a portable ARM64 or x64 PE" 2
      fi
      case "$platform:$expected:${kind:l}" in
        linux:linux-x64:elf*64-bit*x86-64*)
          local signature
          signature=$(/usr/bin/od -An -tx1 -j8 -N3 "${artifact:A}" | /usr/bin/tr -d '[:space:]')
          [[ "$signature" == 414901 || "$signature" == 414902 ]] || fail "BLOCKED: invalid x64 AppImage signature" 2 ;;
        linux:aarch64:*aarch64*|linux:x86_64:*x86-64*|windows:arm64:*aarch64*|windows:*:*x86-64*) ;;
        *) fail "BLOCKED: incompatible executable for $platform/$expected" 2 ;;
      esac ;;
  esac
}

cmd_start() {
  local run_id="" artifact="" app_name="" platform result installed token app
  while (( $# )); do
    (( $# >= 2 )) || fail "missing value for $1" 64
    case "$1" in
      --run-id) run_id=$2 ;;
      --artifact) artifact=$2 ;;
      --app-name) app_name=$2 ;;
      *) fail "unknown start option: $1" 64 ;;
    esac
    shift 2
  done
  [[ -n "$run_id" && -e "$artifact" ]] || fail "usage: exuvia start --run-id ID --artifact PATH [--app-name NAME]" 64
  load_run_adapter "$run_id"
  platform=$MACLAB_SELECTED_PLATFORM
  result=$(state_get "$run_id" result_dir) || return 2
  check_start_artifact "$run_id" "$platform" "$artifact" "$app_name" || return 2
  cmd_up --run-id "$run_id" || return 2
  if [[ "$platform" == macos ]]; then
    macos_capture_setup "$run_id" "$result/evidence" || return 2
  fi
  installed=$(cmd_install --run-id "$run_id" --artifact "$artifact" --app-name "$app_name") \
    || { notice "$installed"; return 2; }
  token=$(print -r -- "$installed" | /usr/bin/sed -n 's/^INSTALLED_APP=//p')
  [[ -n "$token" && "$token" != *$'\n'* && "$token" != *$'\r'* ]] \
    || fail "BLOCKED: expected exactly one installed app token" 2
  state_set "$run_id" '.installed_app = $token' --arg token "$token"
  # A renewal triggered by the first screenshot can arrive while a large
  # artifact is installing. Resolve it before it can steal launch focus.
  if [[ "$platform" == macos && ! -e "$result/evidence/consent-before.json" ]]; then
    macos_capture_setup "$run_id" "$result/evidence" setup-prelaunch || return 2
  fi
  cmd_ui --run-id "$run_id" --timeout 60 -- app launch "$token" --wait-until-ready --json > "$result/evidence/launch.json" \
    || fail "BLOCKED: launch failed; see $result/evidence/launch.json" 2
  app=$("$MACLAB_JQ_BIN" -er 'select(.success == true) | .data | (.app_name // .app // .processId)
    | select(type == "string" or type == "number") | tostring | select(length > 0)' "$result/evidence/launch.json") \
    || fail "BLOCKED: launch did not identify one app" 2
  state_set "$run_id" '.launched_app = $app' --arg app "$app"
  if [[ "$platform" == macos ]]; then
    macos_activate "$run_id" "$app" "$result/evidence/activate.json"
  fi
  add_timeline_entry "$run_id" "App launched" "Launched the installed app and waited for the driver to report readiness." PASS
  print -r -- "APP=$app"
}

cmd_observe() {
  local run_id="" name="" app="" title="" window="" platform result base
  local -a target
  while (( $# )); do
    (( $# >= 2 )) || fail "missing value for $1" 64
    case "$1" in
      --run-id) run_id=$2 ;;
      --name) name=$2 ;;
      --app) app=$2 ;;
      --window-title) title=$2 ;;
      --window-id) window=$2 ;;
      *) fail "unknown observe option: $1" 64 ;;
    esac
    shift 2
  done
  [[ -n "$run_id" && -n "$name" ]] || fail "usage: exuvia observe --run-id ID --name STEP [--app APP] [--window-title TITLE] [--window-id ID]" 64
  checkpoint_name "$name"
  [[ $(state_get "$run_id" status) == running ]] || fail "BLOCKED: observe requires a running guest" 2
  load_run_adapter "$run_id"
  platform=$MACLAB_SELECTED_PLATFORM
  result=$(state_get "$run_id" result_dir) || return 2
  base="$result/evidence/$name"
  [[ -n "$app" ]] || app=$(state_get "$run_id" launched_app) || fail "supply --app or use start first" 64
  target=(--app "$app")
  if [[ "$platform" == macos ]]; then
    window=$(macos_prepare_target "$run_id" "$app" "$title" "$window" observe) || return 2
  fi
  [[ -z "$title" ]] || target+=(--window-title "$title")
  [[ -z "$window" ]] || target+=(--window-id "$window")
  capture_checkpoint "$run_id" "$name" "${target[@]}"
  "$MACLAB_JQ_BIN" -e --arg title "$title" --arg window "$window" '
    .data | ($title == "" or .window_title == $title) and
    ($window == "" or ((.window_id // .observation.target.window_id) | tostring) == $window)
  ' "$base.json" >/dev/null || fail "BLOCKED: screenshot target did not match" 2
  "$MACLAB_JQ_BIN" -c --arg base "$base" --arg app "$app" -f "$MACLAB_HOME/libexec/observe.jq" "$base.json"
}

# PowerShell writes CLIXML progress to stderr even for successful commands.
# Preserve that stream separately from machine-readable guest output.
collect_log_sync() {
  local run_id=$1 destination=$2
  shift 2
  if [[ "$destination" == *.json ]]; then
    remote_exec "$run_id" "$@" > "$destination" 2> "${destination:r}.stderr.log" || true
  else
    remote_exec "$run_id" "$@" > "$destination" 2>&1 || true
  fi
}

# Each adapter groups independent, best-effort reads and waits before recording
# collection. KVM renews its lease through a shared state file, so keep its SSH
# calls serial. Only the two local backends can run reads concurrently.
collect_log() {
  case "${MACLAB_SELECTED_BACKEND:-}" in
    tart|fusion) collect_log_sync "$@" & ;;
    *) collect_log_sync "$@" ;;
  esac
}

cmd_finish() {
  local run_id="" outcome="" summary="" app="" bundle="" stage reason="" result
  local -a files
  files=()
  while (( $# )); do
    (( $# >= 2 )) || fail "missing value for $1" 64
    case "$1" in
      --run-id) run_id=$2 ;;
      --status) outcome=$2 ;;
      --summary) summary=$2 ;;
      --app) app=$2 ;;
      --bundle-id) bundle=$2 ;;
      --request-file|--details-file) files+=("$1" "$2") ;;
      *) fail "unknown finish option: $1" 64 ;;
    esac
    shift 2
  done
  [[ -n "$run_id" && -n "$summary" ]] || fail "usage: exuvia finish --run-id ID --status STATUS --summary TEXT [report/collect options]" 64
  case "$outcome" in PASS|PASS_WITH_RETRY|FAIL|BLOCKED|SKIPPED) ;; *) fail "invalid finish status: $outcome" 64 ;; esac
  stage=$(state_get "$run_id" status) || return 2
  result=$(state_get "$run_id" result_dir) || return 2
  if [[ "$stage" == running ]]; then
    # Adapters may exit on error. Keep collection failure from skipping teardown.
    (cmd_collect --run-id "$run_id" --app "$app" --bundle-id "$bundle") || reason="Collection failed."
  fi
  case "$stage" in
    created) reason="Startup never acquired a guest. No VM was removed." ;;
    deleted) ;;
    *) (cmd_down --run-id "$run_id") || reason="${reason:+$reason }Cleanup could not be proved." ;;
  esac
  if [[ -n "$reason" ]]; then
    notice "BLOCKED: $reason"
    outcome=BLOCKED
    summary="$reason $summary"
  fi
  cmd_report --run-id "$run_id" --status "$outcome" --summary "$summary" "${files[@]}" || return 2
  [[ -z "$reason" ]] || return 2
}
