# Exuvia fixture on Windows ARM64

Use one fresh Windows 11 ARM64 guest on local Fusion. Follow the [runbook](../../docs/runner.md) and keep Fusion open through cleanup.

## Objective

Install and launch the portable ARM64 executable, enter text and verify
the status after invoking the button.

## Artifact

Use the existing artifact. Check its SHA-256 and PE machine before boot.
Report `BLOCKED` if it is missing or differs. Do not rebuild it.

- Path: `dist/windows/ExuviaFixture.exe`
- Self-contained single-file ARM64 portable GUI executable
- SHA-256: `0cf2df3d29a706df5fade6a7407645e06327179f0444f9933ee06915f7061bce`

Install it as a portable PE with `--app-name ExuviaFixture`. Do not create an
MSI or run an installer.

This is an owned, disposable fixture. It has no network behaviour, no
credentials, no persistence, and no external side effects. Nothing here
authorizes any action outside its own window.

## Driver notes

- Require exactly one HWND titled `Exuvia Fixture`. Stop on ambiguity.
- Prefer the `AutomationId` selectors below over coordinates, and re-inspect
  before each action because runtime IDs go stale.
- Screenshot paths must be Windows paths under the existing `C:\Windows\Temp\`.
  A POSIX `/tmp` path fails, and WinApp does not create parent directories.

| AutomationId | Initial value | Purpose |
| --- | --- | --- |
| `fixture-status` | `exuvia fixture ready` | Visible state assertion |
| `fixture-input` | `Fixture input` | Editable text field |
| `fixture-change-state` | `Change state` | State-change button |

## Steps

Use `observe --run-id <id> --name ready --window-title 'Exuvia Fixture'` and `timeline add --name ready`. Repeat with fresh names after input and after invoking the button. At each checkpoint inspect both PNGs and the accessibility tree. Confirm that the fixture is visible on the guest desktop, including its status and the control being tested. A PowerShell console over the fixture blocks that check. Use the exact HWND and positional WinApp arguments in `docs/runner.md`.

1. Create a local Windows run. Use `start` with `--app-name ExuviaFixture` to
   install and launch. Verify `local`, `fusion`, guest and artifact architecture
   `arm64` and `application.installation.x64_emulated = false`. Observe the `Exuvia Fixture` window.

2. Verify `fixture-status` reads exactly `exuvia fixture ready`.

3. Use `set-value` to enter `accepted` in `fixture-input`. Verify it reads
   exactly `accepted`.

4. Invoke `fixture-change-state` and require a successful invocation.

5. Verify `fixture-status` reads exactly `exuvia fixture changed: accepted`.

## Finishing state

Leave the fixture window open for guest shutdown. Use `finish` with the request and details, then verify the guest is deleted and the platform lock released. Clean up the owned guest even on failure.

## Budget

About 12 minutes from artifact readiness through cleanup and report. Slower than
that is not a failure — do not retry steps that are merely taking time.

## Fidelity

Report this as native ARM64 coverage. Emulated applications and native x64
hardware require separate runs. Drivers, shell extensions, native libraries,
GPU behaviour and performance require coverage on the target hardware.
