# Exuvia macOS reference ZIP

Test one prebuilt ARM64 AppKit fixture on a fresh macOS guest. Budget about 12 minutes. The fixture has no network behavior or external effects. Leave its secure field and **Authenticate** button alone.

Use only `dist/macos-routing/Exuvia-Fixture.zip` from the harness checkout. Before boot, record its SHA-256 and compare it with `7f0cea57394ea41f31058d2bbe160d8d91095c9888503f75889e6ca8240630fa`. If it is missing or differs, report `BLOCKED`. Do not rebuild it or substitute a new archive.

For a separate test of a fresh local build, follow the [macOS fixture guide](../../docs/acceptance.md#macos). That procedure generates a separate protocol and checksums for the newly packaged files.

1. Create one run with `new-run --platform macos`. Use `start` for boot, guest capture setup, ZIP installation, exact launch and GUI activation. Assert persisted execution host `local` and hypervisor `tart`.
2. Review the saved setup evidence. The specific guest Peekaboo renewal in the [runbook](../../docs/runner.md) is authorized. If present, verify before and after evidence. If the renewal arrives after launch, review the additional evidence from `observe` or the pre-click focus check. No other permission changes are authorized.
3. Use `observe --run-id <id> --name ready --window-title 'Exuvia Fixture'`, inspect the desktop, app window and accessibility tree, then record `timeline add --name ready`. Verify one window and visible text `exuvia fixture ready`. Repeat the observe, inspect and timeline sequence after input and after clicking the button, with fresh names.
4. From a fresh snapshot, click the ordinary input identified by `fixture-input`, type `accepted`, and capture a screenshot proving the input contains that text. Use the exact window ID, title, `--foreground`, and `--no-auto-focus` on every action. Confirm that the fixture is frontmost and has keyboard focus before sending input. Use `--json` and verify the click's `targetApp` and `targetWindowId` match the fixture before typing. Never type after a targeting error. If the element click fails, capture fresh state. Retry once at the input center only with proof that no click reached the app. A timeout or lost receipt leaves delivery uncertain. Stop without repeating the click. For an authorized coordinate retry, subtract the window origin from the screen-space element center in the fresh snapshot to get window-relative `--coords`.
5. Click `Change state` from a fresh snapshot. Capture and visually assert `exuvia fixture changed: accepted`.
6. Use `finish` to collect, call down and report. Verify the recorded guest is deleted. Produce a concise report and chronological screenshot timeline. If interrupted or blocked, use `down` or `cleanup` for your own guest and verify deletion.

All expectations are explicit. Use only `bin/exuvia` for guest actions, and inspect each meaningful checkpoint with `view_image`. No credentials, clipboard, shares, purchases, messages, or external account changes are authorized. Select one exact window and never resolve ambiguity by ordering.
