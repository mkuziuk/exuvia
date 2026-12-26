# A submitted job is kept alive even when Tart exits successfully. A
# one-shot launchd job lets the guest flush its disk and stay powered off.
tart_template_launch() {
  local manager=$1 label=$2 logs=$3 domain="gui/$(id -u)" plist
  shift 3
  "$manager" remove "$label" >/dev/null 2>&1 || true
  "$manager" enable "$domain/$label" >/dev/null 2>&1 || return 1
  plist=$(mktemp -d /tmp/exuvia-launch.XXXXXXXX) || return 1
  {
    /usr/bin/jq -n --arg label "$label" --arg logs "$logs" --args '
      {Label:$label, ProgramArguments:$ARGS.positional, RunAtLoad:true, KeepAlive:false,
       StandardOutPath:($logs + "/tart.stdout.log"), StandardErrorPath:($logs + "/tart.stderr.log")}
    ' -- "$@" | /usr/bin/plutil -convert xml1 -o "$plist/job.plist" - || return 1
    "$manager" bootstrap "$domain" "$plist/job.plist" || return 1
  } always {
    /bin/rm -f "$plist/job.plist"
    /bin/rmdir "$plist" || true
  }
}

# Read the entire local inventory before testing a name. With pipefail, a
# short-circuiting grep can turn a successful match into a Tart SIGPIPE.
tart_template_power() {
  local inventory
  inventory=$("$1" list --source local --format json) || return 2
  /usr/bin/jq -ers --arg name "$2" '
    select(length == 1) | .[0] | select(type == "array") |
    select(all(.[]; (.Name | type == "string" and length > 0) and (.Running | type == "boolean"))) |
    select((map(.Name) | unique | length) == length) |
    map(select(.Name == $name)) |
    if length == 0 then "absent" elif .[0].Running then "running" else "stopped" end
  ' <<< "$inventory" || return 2
}

# Stop can complete before the inventory catches up. Activation needs an
# existing stopped VM. Only failed-command cleanup can accept its absence.
tart_template_wait_stopped() {
  local power deadline=$(( SECONDS + 5 ))
  while true; do
    power=$(tart_template_power "$1" "$2") || return 2
    [[ "$power" == stopped || ( "$power" == absent && ${3:-} == allow-absent ) ]] && return 0
    [[ "$power" == running && $SECONDS -lt $deadline ]] || return 1
    /bin/sleep 0.25
  done
}

# The same three named grants are required on the staging Mac and each clone.
tart_macos_permissions() {
  /usr/bin/jq -se --arg required "$EXUVIA_PEEKABOO_PERMISSIONS" '
    length == 1 and .[0].success == true and
    (.[0].data.permissions as $p | ($p | type == "array" and all(.isGranted == true)) and
      all($required | split("|")[]; . as $name | [$p[] | select(.name == $name)] | length == 1))
  ' "$1" >/dev/null
}

tart_macos_textedit() {
  /usr/bin/jq -ne --slurpfile launch "$1/textedit-launch.json" \
    --slurpfile input "$1/textedit-type.json" --slurpfile capture "$1/textedit-see.json" '
    all($launch, $input, $capture; length == 1 and .[0].success == true) and
    $launch[0].data.bundle_id == "com.apple.TextEdit" and
    ($input[0].data | .success == true and .typedText == "EXUVIA-VM-42") and
    ($capture[0].data | .success == true and .application_name == "TextEdit" and
      .capture_mode == "window" and .is_dialog == false and .window_title == "Untitled" and
      ([.ui_elements[] | select(.role == "textField" and .identifier == "First Text View") |
        .label] == [$input[0].data.typedText]) and
      .screenshot_raw == "/tmp/exuvia-template-textedit.png" and
      (.snapshot_id | type == "string" and length > 0))
  ' >/dev/null
}
