# Windows GUI acceptance — maclab fixture

Platform: **windows**. This protocol is Windows-only; do not run it elsewhere.

## Objective

Prove the Windows adapter can install a portable ARM64 executable, launch it,
read its UI, drive it, and observe the resulting state change — the full
checkpoint loop an application test depends on.

## Artifact

Already built. **Do not rebuild it.**

- Path: `dist/windows/MaclabFixture.exe`
- Self-contained single-file ARM64 portable GUI executable
- SHA-256: `39932aa9109b139d66232c145f6b925b5c4ed7f9278196da36d6fa41063b8657`

Install it as a portable PE with `--app-name MaclabFixture`. There is no MSI for
this fixture and one must not be created: no deterministic MSI toolchain is
pinned, so it is deliberately skipped rather than inferred.

This is an owned, disposable fixture. It has no network behaviour, no
credentials, no persistence, and no external side effects. Nothing here
authorizes any action outside its own window.

## Driver notes

- Exactly one HWND. The window title is exactly `Maclab Fixture`; duplicate
  titles are ambiguous and must fail rather than be resolved by picking one.
- Prefer the `AutomationId` selectors below over coordinates, and re-inspect
  before each action because runtime IDs go stale.
- Screenshot paths must be Windows paths under the existing `C:\Windows\Temp\`.
  A POSIX `/tmp` path fails, and WinApp does not create parent directories.

| AutomationId | Initial value | Purpose |
| --- | --- | --- |
| `fixture-status` | `maclab fixture ready` | Visible state assertion |
| `fixture-input` | `Fixture input` | Editable text field |
| `fixture-change-state` | `Change state` | State-change button |

## Steps

Capture a screenshot and accessibility snapshot at each checkpoint, inspect the
pulled PNG, and add a timeline entry for each. Use `observe --run-id <id> --name ready --window-title 'Maclab Fixture'` and `timeline add --name ready`. Repeat with fresh names after input and after invoking the button. Use the exact HWND and positional WinApp arguments in `docs/runner.md`.

1. Create a local Windows run. Use `start` with `--app-name MaclabFixture` to install and launch. Verify `local`, `fusion` and ARM64, then observe the
   `Maclab Fixture` window.
   **Expected:** one window titled exactly `Maclab Fixture`.

2. Read `fixture-status`.
   **Expected:** it reads exactly `maclab fixture ready`.

3. Set `fixture-input` to exactly `accepted`.
   **Expected:** `fixture-input` reads exactly `accepted`.

4. Invoke `fixture-change-state`.
   **Expected:** the invoke reports success.

5. Read `fixture-status` again.
   **Expected:** it reads exactly `maclab fixture changed: accepted`.

## Finishing state

Leave the fixture window open; teardown closes the guest. Use `finish` with the request and details, then verify the guest is deleted and the platform lock released.

## Budget

About 12 minutes from artifact readiness through cleanup and report. Slower than
that is not a failure — do not retry steps that are merely taking time.

## Fidelity

The guest is Windows 11 **ARM**. This artifact is a native arm64 PE, so this run
is not exercising x64 emulation — but the harness is not a native x64 release
gate either way, and any report must say so. Windows can emulate x64 user-mode
applications but not x64 kernel drivers; drivers, shell extensions,
architecture-specific native libraries, GPU behaviour and performance all
require native target coverage.
