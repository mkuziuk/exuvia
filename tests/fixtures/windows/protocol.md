# Windows GUI acceptance fixture

This is an owned, disposable fixture for exercising Exuvia's Windows adapter.
It has no network behavior, credentials, persistence, or external side effects.

Run this exact command from the Exuvia repository root.

```powershell
pwsh -NoProfile -File tests/create-windows-acceptance-fixture.ps1 -OutputDirectory dist/windows
```

The expected artifact is `dist/windows/ExuviaFixture.exe`, a self-contained,
single-file ARM64 portable GUI executable. The build requires exactly .NET SDK
8.0.419 and reports `BLOCKED` when that SDK, its required restore inputs, or the
ARM64 publishing path is unavailable.

Do not create or test an MSI for this fixture. No deterministic MSI toolchain is pinned.

## Expected UI flow

Use the exact window title `Exuvia Fixture`. WinApp must observe exactly one of
each named element before acting.

| AutomationId | Accessible name or initial value | Purpose |
| --- | --- | --- |
| `fixture-status` | `exuvia fixture ready` | Visible state assertion |
| `fixture-input` | `Fixture input` | Editable text field |
| `fixture-change-state` | `Change state` | State-change button |

1. Launch the installed portable executable and wait for the `Exuvia Fixture`
   window.
2. Verify `fixture-status` says exactly `exuvia fixture ready`.
3. Set `fixture-input` to exactly `accepted`.
4. Invoke `fixture-change-state`.
5. Verify `fixture-status` says exactly
   `exuvia fixture changed: accepted`.

Capture and inspect the initial and changed screenshots and accessibility
snapshots. This protocol authorizes no action outside this fixture window.
