# Recognize a scanned page in Rillo

Use the [Rillo 1.12.0 ARM64 DMG](https://github.com/mkuziuk/rillo/releases/tag/v1.12.0) and the [Harbor Almanac fixture](https://github.com/mkuziuk/rillo/blob/v1.12.0/output/pdf/Harbor-Almanac.pdf) from the same release. Allow 12 minutes. Verify both SHA-256 digests before boot. Stop on a mismatch.

| Input | SHA-256 |
| --- | --- |
| `Rillo-macOS-arm64.dmg` | `f64758681580265f2c6b9a98f519a87fd8cc87afc1c132a6277ed744ab8e7972` |
| `output/pdf/Harbor-Almanac.pdf` in the Rillo checkout | `43c680fce9bebc6b3fe08b0e9050a29344e44b815864f6b52d0d8561008d0445` |

This checks the [foreground reader](https://github.com/mkuziuk/rillo/blob/v1.12.0/tests/e2e/reader.spec.ts) in a disposable macOS guest. The [earlier hidden reader failure](../../docs/example/scan.md) belongs to a separate pre-release investigation. Do not start a hidden reader or attempt to reproduce that failure here.

1. Use `start` with the supplied DMG. Check the setup evidence and verify that Rillo opens an empty library. Follow the [runbook](../../docs/runner.md) for the narrow guest capture renewal.
2. Use `bin/exuvia push --run-id "$id" "$app_repo/output/pdf/Harbor-Almanac.pdf" /tmp/Harbor-Almanac.pdf`, then `bin/exuvia exec --run-id "$id" -- /usr/bin/open -a /Applications/Rillo.app /tmp/Harbor-Almanac.pdf`. Confirm that Rillo opens *Harbor Almanac*.
3. With the reader focused, use Right twice to reach page 3 of 5. Confirm the heading *The tide markers*, three orange markers and the line beginning *Nine gulls*. Save this checkpoint as `scan`.
4. Choose **Recognize text** once. Inspect the result after recognition completes. Right-click the words *Nine gulls* with Peekaboo’s `click --right` and verify the passage is selected and the selection toolbar appears. Save this checkpoint as `passage`. Leave the page unmodified.
5. Use `finish` to collect evidence, delete the guest and report. Verify deletion and, when requested, the saved silent video.

Use only Exuvia for guest operations. At each checkpoint inspect the full desktop, exact app window and accessibility tree from `observe`, then record the assertion with `timeline add --name`. Verify focus, app name, window ID and title for every input. Preserve any action retry and stop at a failed assertion. No builds, personal files, accounts, sync, chat, clipboard, host permissions or external actions are authorized.
