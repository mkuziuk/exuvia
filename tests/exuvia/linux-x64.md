# Linux x64 application acceptance

Use one disposable local Ubuntu ARM64 guest with Rosetta and the L3afpad amd64 editor from Ubuntu's signed archive. This exercise covers an x86-64 GUI application under translation. The kernel, GNOME and X11 remain ARM64. Allow about 12 minutes.

## Input

Use the existing `$EXUVIA_STATE_DIR/template-linux-x64/fixture-amd64.deb` exported by template verification. The default state directory is the harness's `.state` directory. This check uses Ubuntu's `l3afpad:amd64` version `0.8.18.1.11-4build2`. Verify its SHA-256 is `77a385298053735a00a7b293f8015a90e6cfb6376601bb1ca14c1282c3f503a9` and matches `.fixture_sha256` in `template-manifest-linux-x64.json` in the same state root. Require `.translation == "rosetta"` and `.x64_proof == "passed"`. Stop if any check fails. No build, alternate package, account, network interaction with the editor, clipboard or saved document is authorized.

## Checks

1. Use `new-run --platform linux --linux-x64` with the supplied repository and run ID. Include `--record-video` if requested. Use `start` with the verified DEB. Require the recorded host `local`, hypervisor `tart`, guest architecture `aarch64`, artifact architecture `amd64`, and `application.installation.x64_emulated = true`. Confirm that the installed desktop entry launched L3afpad and that the transferred artifact checksum matches.
2. Run `observe --run-id "$id" --name ready`. Inspect the desktop, app window and accessibility JSON. Confirm a single L3afpad editor window with an empty document. Record the assertion with `timeline add --name ready`. Repeat the observation, visual inspection and timeline entry after each action below, using the indicated new name.
3. Use the exact app name and fresh window ID from the observation. Run `ui --run-id "$id" -- type 'exuvia x64 input' --app "$app" --window-id "$window" --json`. In `typed`, confirm the text appears in the document.
4. Refresh the window ID from `typed`. Run `ui --run-id "$id" -- type --clear --app "$app" --window-id "$window" --json`. In `cleared`, confirm the document is blank again. Leave it unsaved.
5. Use `finish` with the request and a concise account of each assertion. Verify `deleted` and the report's translation disclosure. For a requested recording, check that `video.status` is `saved` and the silent, playable `evidence/recording.mp4` shows the document changing.

Use only `bin/exuvia` for guest operations. Never choose an ambiguous match by order. Always call `down` or `cleanup` for an owned guest if `finish` does not prove deletion. These expectations are explicit.
