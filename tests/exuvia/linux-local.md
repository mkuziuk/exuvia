# Local Ubuntu GUI acceptance

Use platform `linux` and the supplied owned `dist/linux/exuvia-fixture_1.0.0_all.deb`. Verify SHA-256 `75be70dd6cca6ee866da09f9d7fadeec98a14771a97841c436da4b31fc97b542`. Do not rebuild it. The fixture has no credentials, network behavior or external effects. Budget about 12 minutes.

1. Create one run. Use `start` to boot and launch. Verify persisted host `local`, hypervisor `tart`, architecture `aarch64` and package architecture `all`.
2. Use `observe --run-id <id> --name ready --window-title 'Exuvia Fixture'`. Inspect the desktop, app window and accessibility tree. Check the visible status `exuvia fixture ready`. Use `timeline add --name ready` with the assertion. Repeat this capture, inspection and timeline sequence after typing and after the button, using fresh names.
3. Using the exact app, window title, and fresh AT-SPI ID for `Fixture input`, run `ui --run-id <id> -- click --app <app> --window-title 'Exuvia Fixture' --element-id <element-id> --json`. After a successful click use `ui --run-id <id> -- type accepted --app <app> --window-title 'Exuvia Fixture' --json`. Verify visible input `accepted`.
4. Click `Change state` using the new element ID. Verify `exuvia fixture changed: accepted`.
5. Use `finish` with this request and concise test details. Confirm `deleted`. Always clean up an owned guest on failure.

All expectations are explicit. Use only `bin/exuvia` for guest operations. Never choose between ambiguous matches by ordering. GNOME/X11 on ARM64 does not establish Wayland or x64 coverage.
