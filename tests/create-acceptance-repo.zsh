#!/bin/zsh
set -euo pipefail

destination=${1:-}
harness=${0:A:h:h}
[[ -n "$destination" ]] || { print -u2 "usage: create-acceptance-repo.zsh DESTINATION"; exit 64; }
mkdir -p -- "${destination:h}"
mkdir -- "$destination" || { print -u2 "Cannot reserve new repository: $destination"; exit 64; }
mkdir -p "$destination/tests/exuvia" "$destination/scripts"

cat > "$destination/AGENTS.md" <<'GUIDE'
# Exuvia acceptance fixture

To prepare the fixture before testing, the only authorized build command is
`./scripts/build-fixture.zsh`. It produces `dist/Exuvia Fixture.app`,
`dist/Exuvia-Fixture.zip`, `dist/Exuvia-Fixture.dmg` and `dist/SHA256SUMS`.
The Exuvia executor must use the single supplied artifact without rebuilding.
GUIDE

cat > "$destination/tests/exuvia/default.md" <<'PROTOCOL'
# Exuvia macOS fixture

Use one fresh local macOS guest and the exact artifact supplied by the launcher.
Allow about 12 minutes. Use the launcher's Exuvia runbook and `bin/exuvia` for
guest operations. No credentials, clipboard, shares or external effects are
authorized. Leave the secure field and **Authenticate** button alone.

1. Before boot, verify the local build with `(cd dist && /usr/bin/shasum -a 256 -c SHA256SUMS)`.
   Stop on a missing file or mismatch. Record the selected archive's SHA-256
   or the app executable's SHA-256 for a direct bundle launch.
2. Use `start` to install the supplied artifact and launch `Exuvia Fixture`.
   Inspect the setup evidence. Only the exact Peekaboo consent renewal in the
   runbook is authorized.
3. Observe one window titled `Exuvia Fixture` and verify `exuvia fixture ready`.
4. For each action, use a fresh selector, the exact window ID and title,
   `--foreground`, `--no-auto-focus` and `--json`. Click the ordinary field
   `fixture-input`. Verify `targetApp` and `targetWindowId` before typing
   `accepted`. Stop on any mismatch. Verify the visible field contents, then
   click **Change state**.
5. Verify the same window shows `exuvia fixture changed: accepted`.
6. Locate the **Drag left to right** strip beside **Change state**. Within
   the strip, drag from the left sixth to the right sixth at mid-height.
   Use `ui --run-id <id> -- drag --from-coords X,Y --to-coords X,Y`
   with the same exact foreground flags and window-relative points from
   a fresh capture. Check the strip for a stroke across it and the status
   for `exuvia fixture dragged`. A driver receipt or overlay alone is insufficient.
   Preserve the first attempt. Stop on lost focus or an unconfirmed target.
7. With the same targeting checks, use `swipe` once across the same strip at
   one-quarter of its height from the top. Verify the line moved up and the
   status now reads `exuvia fixture stroke 2`. Preserve the first attempt.

Inspect the PNG and accessibility data at each checkpoint. Record the ready,
typed, changed, dragged and swiped states and any retry on the timeline. Use `finish` to collect
diagnostics, tear down and report. Verify deletion and clean up an interrupted
owned guest as described in the runbook.
PROTOCOL

{
  print -r -- '#!/bin/zsh'
  print -r -- 'set -euo pipefail'
  print -r -- "harness=${(q)harness}"
  cat <<'BUILD'
dist=${0:A:h:h}/dist
"$harness/tests/make-fixture.zsh" "$dist"
cd "$dist"
/usr/bin/shasum -a 256 'Exuvia Fixture.app/Contents/MacOS/ExuviaFixture' \
  Exuvia-Fixture.zip Exuvia-Fixture.dmg > SHA256SUMS
BUILD
} > "$destination/scripts/build-fixture.zsh"
chmod 755 "$destination/scripts/build-fixture.zsh"
print -r -- '/dist/' > "$destination/.gitignore"
git -C "$destination" init -q
git -C "$destination" config user.email exuvia@example.invalid
git -C "$destination" config user.name Exuvia
git -C "$destination" add .gitignore AGENTS.md tests/exuvia/default.md scripts/build-fixture.zsh
git -C "$destination" commit -qm 'Add disposable Exuvia fixture'
print -r -- "$destination"
