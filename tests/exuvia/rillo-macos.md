# Save a plot and reopen the book

Use a fresh macOS ARM64 guest and the unmodified [Rillo 1.12.0 DMG](https://github.com/mkuziuk/rillo/releases/tag/v1.12.0) from the owner's public release. The artifact is `Rillo-macOS-arm64.dmg`, SHA-256 `f64758681580265f2c6b9a98f519a87fd8cc87afc1c132a6277ed744ab8e7972`. Verify the digest before boot and stop on a mismatch. Do not build anything.

The test covers the [reading and canvas controls](https://github.com/mkuziuk/rillo/blob/v1.12.0/docs/guide.md) in a disposable local library. Allow 12 minutes. Use only Exuvia for guest operations. Stay in the Rillo window after startup. Do not sign in, enable sync, open chat, pair a device, grant new host permissions or access a personal library. Follow the [runbook](../../docs/runner.md) for the narrow Peekaboo consent renewal inside the guest.

1. Install and launch the DMG. Inspect the first window and verify an empty library.
2. In Settings, add the ten included starter books. Check the populated shelf and open *The Time Machine* by H. G. Wells.
3. Create a canvas note for this book. Open **Plot function** and enter `sin(4*x)*exp(-x^2/8)` over the default range of −6 to 6. Check the preview and insert the plot. A successful graph oscillates, crosses zero at the center and decays toward both edges.
4. Save the note. Return to the library, reopen the same book and open the saved note. Verify visually that the plot survived. A successful button press alone cannot establish that the graph is still visible.
5. Inspect a fresh screenshot and accessibility tree at each checkpoint. Use the exact app, window ID and title and verify focus for every input. Preserve any retries. Finish the run, verify deletion and check the silent recording if one was requested.

The public sample uses this protocol with guest video enabled. Its test data consists entirely of local starter content and a synthetic formula.
