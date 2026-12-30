# Local Ubuntu GUI acceptance

Use platform `linux` and the supplied owned `dist/linux/exuvia-fixture_1.0.0_all.deb`. Verify SHA-256 `1e8871ac95551b0f8178911feb36fc9b5126aa2d70224a441024f64090619251`. Do not rebuild it. The fixture has no credentials, network behavior or external effects. Budget about 12 minutes.

1. Create one run. Use `start` to boot and launch. Verify persisted host `local`, hypervisor `tart`, architecture `aarch64` and package architecture `all`.
2. Use `observe --run-id <id> --name ready --window-title 'Exuvia Fixture'`. Inspect the desktop, app window and accessibility tree. Check the visible status `exuvia fixture ready`. Use `timeline add --name ready` with the assertion. Repeat this capture, inspection and timeline sequence after typing and after the button, using fresh names.
3. Using the exact app, window title, and fresh AT-SPI ID for `Fixture input`, run `ui --run-id <id> -- click --app <app> --window-title 'Exuvia Fixture' --element-id <element-id> --json`. After a successful click use `ui --run-id <id> -- type accepted --app <app> --window-title 'Exuvia Fixture' --json`. Verify visible input `accepted`.
4. Click `Change state` using the new element ID. Verify `exuvia fixture changed: accepted`.
5. Click **Choose path** once. Use `ui --run-id <id> -- windows --json` to identify the separate desktop portal that owns **Exuvia path proof**. Observe that exact app, title and window ID. Require one fully visible chooser and a focused name field containing `initial.txt`. A dialog owned by the fixture cannot prove portal coverage.
6. Follow the runbook's Linux file chooser instructions. Use `set-text` once on the exact name field to replace the filename with `Exuvia proof.pdf`. Require exit zero and a successful receipt for that element with `value_omitted: true`. Inspect a fresh observation for the exact value, including the space and extension. A failed readback blocks a pass even if the image looks correct. Never repeat the edit, submit the dialog or open a file.
7. Test client-relative targeting by clicking **Cancel** once with `click --coords X,Y --snapshot-id ID`. Use the button center and `snapshot_id` from the same fresh chooser observation. Require a successful receipt for the exact portal window. Observe the fixture again and require the chooser to be gone and the status to read `exuvia fixture canceled`. Preserve the original evidence and stop on ambiguity or uncertain delivery.
8. Use `finish` with this request and concise test details. Confirm `deleted`. Always clean up an owned guest on failure.

All expectations are explicit. Use only `bin/exuvia` for guest operations. Never choose between ambiguous matches by ordering. GNOME/X11 on ARM64 does not establish Wayland or x64 coverage.
