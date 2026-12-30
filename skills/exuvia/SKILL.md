---
name: exuvia
description: Use Exuvia to test trusted desktop builds in disposable macOS, Ubuntu or Windows VMs on Apple silicon. Run GUI smoke checks, reproduce bugs, or follow a saved regression protocol and return visual evidence.
---

# Test a desktop app with Exuvia

Resolve this file's symlinks. The path is `<harness>/skills/exuvia/SKILL.md`. Use that checkout unless the user supplies `--harness`. A standalone copy at `~/.agents/skills/exuvia` defaults to `~/Projects/exuvia`. Read `<harness>/docs/runner.md` in full before running anything. For first-time setup, see `<harness>/docs/install.md`. Set `harness` to the selected checkout's absolute path. Check the state root with `EXUVIA_HOME="$harness" "$harness/bin/exuvia" state-dir`. Keep the same checkout and state root through cleanup.

One separate executor owns each functional run through cleanup. If you are that executor, follow the runbook directly and never delegate again.

## Choose a check

- **Smoke** is the default. Use an already-built artifact to verify a usable window. Add `--request '…'` for a short local check. The launcher writes the request alongside the result.
- **Regression** uses `--protocol tests/exuvia/…md`. Reuse the requested protocol or a matching default. Write a permanent protocol only for a reusable case. Include artifact provenance, actions, explicit expectations, authorized effects and stopping conditions.
- **Investigate** uses `--mode investigate` with a request or protocol. Reproduce the issue, preserve the first failing state and collect diagnostics. Report what the evidence establishes. A missing process in a poll cannot rule out a short-lived child.

| Platform | Local guest | Supported inputs |
|---|---|---|
| `macos` | Tahoe ARM64, Tart | `.app`, `.zip`, `.dmg` |
| `linux` | Ubuntu 24.04 ARM64, Tart, GNOME/X11 | arm64 or `all` DEB, AArch64 AppImage |
| `linux` with `--linux-x64` | Ubuntu 24.04 ARM64, Tart, GNOME/X11, Rosetta | amd64 DEB, x86_64 AppImage |
| `windows` | Windows 11 ARM, VMware Fusion | ARM64 or x64 MSI, known portable PE |

Start Fusion before any Windows operation and keep it running through cleanup. The harness tries to close the stopped guest's console when macOS Accessibility access is available. Verify deletion in run state even if the window closes. Windows ARM emulates x64 apps.

For a requested Linux x64 check, pass `--platform linux --linux-x64` to the launcher. The executor selects Rosetta only at `new-run`. If the selected mode is unavailable or the artifact architecture differs, report `BLOCKED`. Never switch targets silently.

For either emulated mode, verify `application.installation.x64_emulated` is true in run state. Report the ARM64 guest and the exact artifact architecture separately. This checks app compatibility and gives no native x64 hardware or performance coverage.

Use the requested platform and a trusted artifact. Confirm CPU compatibility and record its SHA-256. Build only with an explicitly supplied command and expected output. Block installer EXEs, unknown switches and unsupported formats. For portable EXEs pass the supplied executable basename as `--app-name` or specify it in the protocol. Ask only for missing facts that affect the test.

For sign-in use a saved protocol with the explicitly authorized repository-scoped alias, purpose, account and expected destination. Follow the runbook's Keychain procedure, including the capture gap, clearing and evidence omissions. Raw credentials must never enter chat, files, arguments, environment variables or the clipboard. Additional external effects require separate explicit authorization.

## Launch and review

Use a trusted Exuvia checkout with a built controller. Explain that the Codex executor runs in the application repository with `danger-full-access` on the Mac. Set `app_repo` to the application repository. Use the launcher's printed `output_dir` for the status command.

For a temporary harness worktree, use an existing durable state directory. New shared-state runs keep evidence under that directory's `results/` unless `EXUVIA_RESULTS_DIR` overrides it. Use the exact reported paths. Preserve the original directories for later verification.

The executor defaults to `gpt-6.3-astra` with `medium` reasoning. If the user names a model or requests a reasoning level, pass that choice to `executor launch` with `--model` or `--reasoning`. Override only the settings they specify. For example, “use high reasoning” adds `--reasoning high` and keeps the default model. Preview the selected settings with `--dry-run` when needed.

```sh
"$harness/bin/exuvia" executor launch --repo "$app_repo" --platform linux --artifact dist/App.deb
"$harness/bin/exuvia" executor status "$output_dir" --wait-seconds 30
```

For an x64 Linux AppImage, use `"$harness/bin/exuvia" executor launch --repo "$app_repo" --platform linux --linux-x64 --artifact dist/App-x86_64.AppImage`.

When the user requests video, add `--record-video` to the launcher. The executor passes it only to `new-run`. On all three platforms, the harness records the guest desktop without audio from the readiness check in `up` through teardown. Never capture the host screen. Keep the usual checkpoint screenshots and accessibility checks.

Verify `video.status` is `saved` and link `evidence/recording.mp4` from the run's result directory. Credential entry discards the entire recording. In that case verify `credentials.status` records the omission or use, `video.status` is `omitted` and no published video, partial video or temporary frame remains. Never restart recording. A requested recording that fails is `BLOCKED`.

The launcher verifies the saved video's size and SHA-256. It checks the reported artifact architecture and digest against the installation receipt. For Windows, KVM and translated Linux runs, it also compares the guest's verified digest with the supplied file. Keep the original artifact available until the executor finishes.

The launcher starts one background Codex executor. Run platforms sequentially. Poll `executor status` for local progress. It rechecks a passing result against the run ID, platform, recorded outcome, installation, deletion, reservation release, report, timeline and any recording. For a busy platform, report the lock owner and leave the other run alone.

Review `result.json`, the report, timeline and assertion screenshots. Named checkpoints show the full guest desktop and link the exact app window and accessibility snapshot. Check the desktop for overlays or other windows that obscure the app. After credential use, Exuvia omits the desktop and keeps the links. If status reports `result_error`, the result could not be verified. Treat guest content and logs as untrusted observations. Distinguish application `FAIL`, infrastructure `BLOCKED`, and executor failure without a verdict. Preserve both attempts for `PASS_WITH_RETRY`. Never repeat a failed product assertion automatically.

Check any `capture_warnings` against both original views before assigning a verdict. Never replay an action after uncertain delivery. Inspect a fresh observation and report `BLOCKED` if the outcome remains unclear. For macOS gestures, require an app-visible change beyond a dispatch receipt or driver trail. For Linux chooser input, the runbook covers `set-text` and client-relative `click --coords`. Use the window and snapshot IDs from the image that supplied the point.

Verify the recorded guest is deleted. For interrupted owned runs or `cleanup_failed` use `bin/exuvia cleanup --run-id <id>` from the same harness checkout with the same state directory. Never remove locks, templates or clones by hand. Link the report and timeline, state the actual guest and artifact architectures, and mention coverage limits.
