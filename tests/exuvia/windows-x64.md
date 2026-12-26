# Windows x64 application checks on Windows 11 ARM

Run the owned x64 portable fixture under Windows emulation in a local Fusion guest. One session owns one run through cleanup. Use only `bin/exuvia` for guest operations and follow the [runbook](../../docs/runner.md). Allow about 12 minutes from artifact readiness through cleanup and reporting.

## Artifact

Use the existing `dist/windows-x64/ExuviaFixture.exe` built from `tests/fixtures/windows`. Before boot, verify its SHA-256 is `696fd1354c441a17e5f60e6ca1b8483373007a3ede4e82c1796bcf7fedf2b154` and its PE machine is x64. If it is absent or mismatched, report `BLOCKED`. Do not rebuild it or run an installer.

The fixture uses no network, credentials or external services. Interact only with its window on the unlocked local console.

## Steps

1. Keep VMware Fusion open and use the default local targets. Create one run with `new-run --platform windows`. Before boot, confirm the record names host `local`, hypervisor `fusion` and expected architecture `arm64`. Use `start --run-id <id> --artifact dist/windows-x64/ExuviaFixture.exe --app-name ExuviaFixture`. Confirm guest architecture `arm64`, artifact architecture `x64` and `application.installation.x64_emulated = true`.
2. Run `observe --run-id <id> --name ready --window-title 'Exuvia Fixture'`. Require one window titled `Exuvia Fixture` and a visible `fixture-status` value of `exuvia fixture ready`. Stop on ambiguity.
3. From the fresh UI Automation tree, target `fixture-input` with `ui --run-id <id> -- set-value fixture-input accepted -w <hwnd> --json`. Observe again with the name `input` and verify the field reads exactly `accepted`.
4. Target `fixture-change-state` using the fresh selector and the same HWND. Run `ui --run-id <id> -- invoke fixture-change-state -w <hwnd> --json`. Require a successful invocation. Observe with the name `changed` and verify `fixture-status` reads exactly `exuvia fixture changed: accepted`.

For each observation, inspect the desktop, app window and accessibility JSON and record the result with `timeline add --name`. Record any evaluation watermark as a property of the guest.

## Cleanup and fidelity

Leave the app open and use `finish` with the executed request and per-check results. Verify the run is `deleted` and the Windows lock is released. If interrupted, follow the runbook to clean up the owned guest.

Report this as x64 user-mode emulation on Windows ARM. Native x64 release behavior, drivers, shell extensions, architecture-specific libraries, GPU acceleration and hardware performance require separate coverage.
