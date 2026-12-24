#!/bin/zsh
export MACLAB_TARGETS_FILE="${0:A:h:h}/config/targets.local.json"
set -euo pipefail

typeset -gr MACLAB_HOME=${0:A:h:h}
typeset -gr MACLAB=${MACLAB:-$MACLAB_HOME/bin/exuvia}

temp=$(mktemp -d /tmp/maclab-secret-live.XXXXXX)
repo="$temp/repo"
run_id=""
service=""
alias_name=acceptance.password

cleanup() {
  if [[ -n "$run_id" ]]; then
    run_status=$("$MACLAB" status --run-id "$run_id" 2>/dev/null | /usr/bin/jq -r '.status // ""' 2>/dev/null || true)
    case "$run_status" in
      created|starting|running|blocked|cleanup_failed) "$MACLAB" cleanup --run-id "$run_id" >/dev/null 2>&1 || true ;;
    esac
  fi
  [[ -z "$service" ]] || /usr/bin/security delete-generic-password -s "$service" -a "$alias_name" >/dev/null 2>&1 || true
  [[ "$temp" != /tmp/maclab-secret-live.* ]] || /bin/rm -rf "$temp"
}
trap cleanup EXIT INT TERM

mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.email maclab@example.invalid
git -C "$repo" config user.name maclab
touch "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -qm initial

secret='-live secret "quotes" $dollars \slashes-'$(/usr/bin/uuidgen)
secret_hash=$(print -rn -- "$secret" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')
MACLAB_FIXTURE_SECRET_SHA256="$secret_hash" "$MACLAB_HOME/tests/make-fixture.zsh" "$repo/dist" >/dev/null

run_output=$("$MACLAB" new-run --repo "$repo")
run_id=$(print -r -- "$run_output" | /usr/bin/sed -n 's/^RUN_ID=//p')
result=$("$MACLAB" status --run-id "$run_id" | /usr/bin/jq -r .result_dir)
scope=$("$MACLAB" status --run-id "$run_id" | /usr/bin/jq -r .secret_scope)
service="com.maclab.secret.$scope"

# This disposable acceptance value is generated locally and is passed to
# security only to avoid an interactive prompt in the live test. Production
# values must be created with `exuvia secret set`, which never accepts a value.
/usr/bin/security add-generic-password -U -s "$service" -a "$alias_name" -T /usr/bin/security -w "$secret" >/dev/null
[[ "$("$MACLAB" secret check --repo "$repo" --name "$alias_name")" == PRESENT ]]

print -r -- '# Live secret acceptance' > "$temp/request.md"
print -r -- '' >> "$temp/request.md"
print -r -- '- Alias: `acceptance.password`.' >> "$temp/request.md"
print -r -- '- Purpose: authenticate the disposable maclab fixture account.' >> "$temp/request.md"
print -r -- '- Authorization: submit this credential to the owned fixture.' >> "$temp/request.md"
print -r -- '- Expected state: `maclab secret accepted`.' >> "$temp/request.md"

"$MACLAB" up --run-id "$run_id" >/dev/null
"$MACLAB" install --run-id "$run_id" --artifact "$repo/dist/Maclab Fixture.app" --app-name 'Maclab Fixture' >/dev/null
"$MACLAB" ui --run-id "$run_id" --timeout 60 -- \
  app launch '/Applications/Maclab Fixture.app' --wait-until-ready --json > "$result/evidence/launch.json"
"$MACLAB" ui --run-id "$run_id" -- \
  see --app 'Maclab Fixture' --window-title 'Maclab Fixture' --json --path /tmp/maclab-secret-login.png \
  > "$result/evidence/login-form.json"
"$MACLAB" pull --run-id "$run_id" /tmp/maclab-secret-login.png evidence/login-form.png >/dev/null

secure_id=$(/usr/bin/jq -r \
  '[.data.ui_elements[] | select(.identifier == "fixture-secret" and .role_description == "secure text field" and .is_actionable == true)]
   | if length == 1 then .[0].id else empty end' \
  "$result/evidence/login-form.json")
button_coords=$(/usr/bin/jq -r \
  '[.data.ui_elements[] | select(.identifier == "fixture-authenticate" and .is_actionable == true)]
   | if length == 1 then .[0] | "\(.bounds.x + (.bounds.width / 2)),\(.bounds.y + (.bounds.height / 2))" else empty end' \
  "$result/evidence/login-form.json")
[[ -n "$secure_id" && -n "$button_coords" ]] || {
  print -u2 -r -- 'BLOCKED: fixture secure field or submit control was not uniquely observable'
  exit 2
}

"$MACLAB" timeline add --run-id "$run_id" \
  --title 'Empty authentication form' \
  --description 'Verified the owned fixture login form before entering the authorized credential.' \
  --status PASS \
  --screenshot evidence/login-form.png \
  --accessibility evidence/login-form.json >/dev/null

"$MACLAB" secret type --run-id "$run_id" --name "$alias_name" --app 'Maclab Fixture' \
  --snapshot evidence/login-form.json --element-id "$secure_id" >/dev/null

if ! "$MACLAB" ui --run-id "$run_id" -- \
  click --coords "$button_coords" --global-coords --app 'Maclab Fixture' --window-title 'Maclab Fixture' --json >/dev/null; then
  "$MACLAB" secret clear --run-id "$run_id" --app 'Maclab Fixture' \
    --snapshot evidence/login-form.json --element-id "$secure_id" >/dev/null
  print -u2 -r -- 'BLOCKED: submit action failed after credential entry; the secure field was cleared'
  exit 2
fi

/bin/sleep 1
"$MACLAB" ui --run-id "$run_id" -- \
  see --app 'Maclab Fixture' --window-title 'Maclab Fixture' --json --path /tmp/maclab-secret-authenticated.png \
  > "$result/evidence/authenticated.json"
"$MACLAB" pull --run-id "$run_id" /tmp/maclab-secret-authenticated.png evidence/authenticated.png >/dev/null

outcome=PASS
summary='Disposable Keychain authentication completed without persisting the credential.'
if ! /usr/bin/jq -e \
  '[.data.ui_elements[] | select(.identifier == "fixture-status" and .label == "maclab secret accepted")] | length == 1' \
  "$result/evidence/authenticated.json" >/dev/null; then
  outcome=FAIL
  summary='The disposable fixture explicitly rejected the credential.'
fi

"$MACLAB" timeline add --run-id "$run_id" \
  --title 'Authenticated fixture state' \
  --description 'Captured the post-submit state after the fixture had synchronously cleared its secure field.' \
  --status "$outcome" \
  --screenshot evidence/authenticated.png \
  --accessibility evidence/authenticated.json >/dev/null
"$MACLAB" collect --run-id "$run_id" --app 'Maclab Fixture' >/dev/null
"$MACLAB" down --run-id "$run_id" >/dev/null

print -r -- "- $outcome: the hash-based fixture state was checked after the secure field was cleared." > "$temp/details.md"
report=$("$MACLAB" report --run-id "$run_id" --status "$outcome" --summary "$summary" \
  --request-file "$temp/request.md" --details-file "$temp/details.md")

state_root=$("$MACLAB" state-dir)
if print -r -- "$secret" | /usr/bin/grep -R -Fq -f - -- "$result" "$state_root/runs/$run_id"; then
  print -u2 -r -- 'FAIL: raw disposable credential was found in persisted run artifacts or state'
  exit 1
elif (( $? != 1 )); then
  print -u2 -r -- 'BLOCKED: unable to inspect every run artifact and state file'
  exit 2
fi
[[ "$(/usr/bin/stat -f '%Lp' "$result")" == 700 ]]
[[ -f "$result/logs/sensitive-evidence-skipped.txt" ]]
[[ ! -e "$result/logs/app-unified.log" ]]
[[ ! -e "$result/crashes/diagnostic-reports.tar.gz" ]]

print -r -- "PASS: live Keychain secret acceptance"
print -r -- "REPORT=$report"
print -r -- "LOGIN_SCREENSHOT=$result/evidence/login-form.png"
print -r -- "AUTHENTICATED_SCREENSHOT=$result/evidence/authenticated.png"
[[ "$outcome" == PASS ]]
