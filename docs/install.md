# Install Exuvia on an Apple Silicon Mac

Start with **one guest**. The walkthrough uses an Ubuntu desktop running an x64 editor under Rosetta. It provides its own test app. If you already have an app to test, you can [choose a different guest](#other-guests) and skip the editor example.

**Review the [security guide](../SECURITY.md) first.** The app runs inside the guest. The Codex executor runs in the app checkout with `danger-full-access` on your Mac. Use a trusted checkout, protocol and artifact.

If you already use a shell controller or an earlier Rust build, [finish that work before switching](#switching-from-an-earlier-controller).

## 1. Check the Mac

Use a logged-in macOS desktop session with an internet connection. Allow space for the downloads, a reusable VM image and a disposable clone. Each standard guest is configured with 8 GiB of RAM. Use your normal user account.

Install Git, Python 3.9 or newer and Rust 1.89 or newer with Cargo, then [install the Codex CLI and sign in](https://developers.openai.com/codex/cli/). Run these checks in Terminal with zsh.

```zsh
uname -sm
git --version
rustc --version
cargo --version
python3 --version
/usr/bin/jq --version
codex --version
codex exec --help | grep -E -- '--effort|--output-schema'
```

Expect `Darwin arm64`, a working system `/usr/bin/jq` and both Codex options. The harness requires Codex 0.145.0 or later. Use a current CLI if an option is missing. The launcher defaults to `gpt-6.3-astra` with `medium` reasoning. You can [override either setting](#test-another-repository) for a single run.

For the editor walkthrough, check that [Apple's Linux translation runtime](template-setup.md#linux-x64-apps-on-apple-silicon) is available. If your Mac requires a separate Rosetta installation, complete it first. Have `zstd` on your PATH if the system tar needs it to read the DEB. Video is optional and requires `ffmpeg` with `libx264` and `ffprobe`.

## 2. Add the Exuvia skill

If you followed the [README](../README.md#add-the-exuvia-skill), open that checkout. Otherwise, choose a stable location where you can keep Exuvia and its VM state. Skip cloning if you already have a trusted checkout.

```zsh
git clone https://github.com/mkuziuk/exuvia.git ~/Projects/exuvia &&
  cd ~/Projects/exuvia
```

Run the remaining commands from the Exuvia repository root. Codex already discovers the [bundled skill](../skills/exuvia/SKILL.md) through `.agents/skills/exuvia` in this checkout. If you only use Exuvia here, you can skip the user-wide link.

### Build the controller

Build from the trusted Exuvia checkout before preparing templates or starting an executor. Repeat after pulling controller or configuration changes.

```zsh
cargo build --locked --release --target-dir target &&
  bin/exuvia --version
```

The first build downloads the dependencies pinned in `Cargo.lock`. The `bin/exuvia` script selects the checkout and runs `target/release/exuvia`. Keep the binary with its checkout so it can find the templates and guest helpers. Cargo is only needed for building and testing. Template setup and some host tools still use system `jq`.

If the checkout's template pins change, the binary refuses to create or start a run until you rebuild. You can still inspect a current-format run and use `cleanup` with its original state directory.

### Use the skill in other projects

To make `$exuvia` available in your application repositories, run the installer once and check that the link points to this checkout.

```zsh
bin/install-skill &&
  test "$HOME/.agents/skills/exuvia/SKILL.md" -ef skills/exuvia/SKILL.md
```

The installer creates an absolute symlink from `~/.agents/skills/exuvia` to this checkout’s `skills/exuvia` directory. It does not prepare a guest or start a VM. Running it again for the same checkout is safe. If a file, directory or different link already occupies that path, the installer stops and leaves it untouched. Inspect the existing installation before deciding which checkout to use.

### Check the skill

Open Codex and look for `$exuvia`. [Codex follows skill directory symlinks](https://developers.openai.com/codex/skills/), so the skill and launcher update with the checkout. Restart Codex if the skill is missing. If two entries appear, choose the one pointing to the configured checkout.

```zsh
test .agents/skills/exuvia/SKILL.md -ef skills/exuvia/SKILL.md
bin/exuvia executor launch --help
```

The help should list `--linux-x64` and `--record-video`. The Rust controller runs both `executor launch` and `executor status`. Existing commands that use `skills/exuvia/scripts/run.py` or `status.py` forward to the built controller. Rebuild after upgrading, including before a preview. A built launcher can preview another checkout with `--harness /path/to/exuvia --dry-run` before that checkout is built.

## 3. Prepare Ubuntu for x64 apps

Read the [runbook](runner.md) before operating any guest. Run each step only after the previous one succeeds. Use one configured checkout for setup, testing and cleanup. Separate checkouts have independent locks by default.

```zsh
bin/bootstrap-host --platform linux
bin/exuvia template prepare --platform linux --linux-x64
bin/exuvia template verify --platform linux --linux-x64
bin/exuvia doctor --linux-x64
```

Bootstrap downloads and verifies Tart in `.tools/` and creates a dedicated SSH key under `~/.config/exuvia/` if needed. Preparation also runs bootstrap, so the first command is useful for diagnosing host setup separately. The initial image and package downloads can take several minutes.

Verification boots Ubuntu, runs the translated editor and checks keyboard input and screen capture. Look for `PASS: Linux host prerequisites` from the final command. Verification leaves the test package under `template-linux-x64/` in the state directory. The [editor protocol](../tests/exuvia/linux-x64.md) pins its checksum. The guest kernel remains ARM64.

## 4. Preview and run the first test

In the same zsh session, preview the request. This checks paths and prints JSON without starting Codex or a VM.

```zsh
state_dir=$(bin/exuvia state-dir) &&
editor_check=(
  bin/exuvia executor launch --repo "$PWD"
  --platform linux --linux-x64
  --artifact "$state_dir/template-linux-x64/fixture-amd64.deb"
  --protocol tests/exuvia/linux-x64.md
)
"${editor_check[@]}" --dry-run
```

Check that `harness` points to this checkout, `state_dir` matches the output of `bin/exuvia state-dir` and `linux_x64` is true. The live command starts a separate Codex executor with full host access. To record silent guest video, append `--record-video` to the launcher inside the array before previewing.

```zsh
out=$("${editor_check[@]}" | /usr/bin/jq -er .output_dir) &&
  printf 'Executor output: %s\n' "$out" &&
  bin/exuvia executor status "$out" --wait-seconds 30
```

Repeat **only the `bin/exuvia executor status` line** while the executor is starting or running. A completed executor can report a failed test. For a successful check, verify the following in the status JSON.

- `result.status` is `PASS` or `PASS_WITH_RETRY` and `run.status` is `deleted`.
- Open `result.timeline_path`. The document should start empty, show `exuvia x64 input`, then be empty again.
- Open `result.report_path`. Check the ARM64 guest and amd64 application details and, if requested, play the recording.

The launcher verifies the original result directory, report and timeline before accepting a pass. It records the SHA-256 of `result.json` in `process.json`. Keep the original artifact available until the executor finishes. Status checks the result digest and rechecks passing verdicts against the recorded run, installation, cleanup and evidence, including any requested video. If status shows `result_error`, treat the verdict as unverified.

`executor status` reads local files without claiming the run or contacting a guest. Add `--events 0` to omit recent messages or `--events 10` to show up to ten from the last 4 MiB of the event log. Use `bin/exuvia status --run-id ID` to inspect the full controller record.

## Other guests

Read the [runbook](runner.md), then create and verify one template at a time. Preparation runs the matching host bootstrap. Skip any guest you do not need.

### Native Ubuntu ARM64

```zsh
bin/exuvia template prepare --platform linux
bin/exuvia template verify --platform linux
```

Use an arm64 or architecture-independent DEB or an AArch64 AppImage. Both [Ubuntu templates](template-setup.md#linux) share a single Linux lock.

### macOS

```zsh
bin/exuvia template prepare --platform macos
```

Follow the [Peekaboo permission steps](template-setup.md#macos-tahoe) **inside the guest**. Once those are complete, run the verification.

```zsh
bin/exuvia template verify --platform macos
bin/exuvia doctor
```

### Windows 11 ARM

Install VMware Fusion 26.0.0 or newer in `/Applications` and keep it open. Setup downloads the pinned Windows evaluation ISO and WinApp archive. Allow space for the rebuilt ISO and full clones. Review [Windows preparation](template-setup.md#windows-11-arm) before starting.

With [macOS Accessibility access](https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac) for the app running Exuvia, the harness can close the stopped VM's console window automatically. This permission is optional. Exuvia matches the exact VMX or bundle URL, then checks that the window disappeared. The run's `cleanup.log` records the result separately from guest deletion. For a template build, see `template-windows/logs/build.log` in the state directory. If a console remains, verify the VM has stopped before closing that window manually. Leave Fusion running.

```zsh
bin/exuvia template prepare --platform windows
bin/exuvia template verify --platform windows
```

Windows translates supported x64 applications automatically. Supply the executable basename with `--app-name` for a known portable EXE. Installer EXEs are unsupported.

## Test another repository

Open Codex in your application repository if you [linked the skill](#use-the-skill-in-other-projects), or in the Exuvia checkout for the bundled skill. Give `$exuvia` the target repository, platform, existing artifact and expected behavior. For example, replace the paths below with your own.

```text
Use $exuvia on native Ubuntu for /path/to/app. Test its existing
dist/App.deb and verify that the Settings window opens. Stop at sign-in.
```

To choose the executor settings, include the model name or reasoning level in the skill request. For instance, “Use `gpt-6.3-astra` with high reasoning for this check.” From the harness root, the equivalent launcher options are `--model gpt-6.3-astra --reasoning high`. Each option works independently. `--repo` selects the application.

```zsh
bin/exuvia executor launch --repo /path/to/app \
  --platform linux --artifact dist/App.deb \
  --model gpt-6.3-astra --reasoning high \
  --request 'Open Settings and verify that its window appears.'
```

By default the launcher starts one background worker. Add `--foreground` to wait for Codex or `--dry-run` to inspect the exact arguments and prompt without writing files. The launcher passes `--reasoning` to Codex as `--effort`. Both launch and status show the selected model and reasoning level.

## Switching from an earlier controller

This is a breaking change for installations that predate `state_schema: 2` and Exuvia VM names. The controller does not convert earlier run records, locks, templates or credentials.

1. Use the original checkout and state directory to finish outstanding runs and template work. Confirm each disposable guest was deleted and its reservation released. Resolve any failed cleanup there before switching. Keep the previous checkout, templates, manifests, keys and results intact.
2. Build the current controller in a separate trusted checkout. Start with a fresh state directory. Check `bin/exuvia state-dir` before setup, especially if `EXUVIA_STATE_DIR` or `config/state-dir.local` is set. Never share a platform between the old and new installations while either has work in progress.
3. Follow [template setup](template-setup.md) for each guest you need. Bootstrap creates a dedicated key under `~/.config/exuvia/` by default. Prepare and verify fresh templates so guest services and helpers match the controller. Leave existing hypervisor assets alone. If a destination is already occupied, stop and check its owner.
4. Update local launchers and protocols to use `bin/exuvia`, `EXUVIA_*` settings and `tests/exuvia/`. Check the selected checkout with `--dry-run` before the first test. If a test needs authentication, register only the explicitly authorized alias through [interactive `secret set`](runner.md#keychain-backed-authentication). Exuvia uses a separate Keychain service for each repository and never copies existing entries.

## Reuse a verified state directory

Use these steps only to share a verified installation between checkouts using the current Exuvia format and VM names. Exuvia defaults to `.state/` inside its checkout. `bin/exuvia state-dir` prints the active path without starting a guest. Wherever this guide refers to `.state/`, use that directory.

When replacing a checkout, finish all runs and template operations first. Leave the existing state directory, manifests, VM files and saved results in place. Windows records absolute VMX paths. Moving a template, revising a manifest by hand or symlinking `.state` can invalidate the safety checks.

To use an existing state directory from a new checkout, put its absolute, physical path on one line in the ignored file `config/state-dir.local`. This file contains plain text. An explicit `EXUVIA_STATE_DIR` environment variable takes priority. Confirm the selected path with `bin/exuvia state-dir` and run `bin/exuvia doctor --all` for all three default guests, or check only your prepared platform. Check the translation profile with `bin/exuvia doctor --linux-x64`. Use the same state root and checkout for the entire run, including cleanup.

### Keep evidence across checkouts

With the checkout's own `.state/`, new runs still write to `results/` in that checkout. With a separate state directory, they default to `results/` **inside that state directory**. Point temporary worktrees at durable state before launching a run. An explicit `EXUVIA_RESULTS_DIR` takes priority in either case. Choose a private, persistent path.

The macOS and Linux executor launcher records the physical state path so you can verify a completed run after removing a temporary checkout. Windows keeps the supplied path for Fusion's symlink checks. Use an absolute physical path for shared state on every platform.

Use the `RESULT_DIR` printed by `new-run` or read `.result_dir` from `bin/exuvia status --run-id ID`. Keep that directory in place. Existing records keep their original paths and directory identities. A copy of a deleted directory cannot restore verification of an old pass.

## Troubleshooting and updates

| Symptom | Next step |
| --- | --- |
| `doctor` asks for a guest you skipped | Plain `doctor` checks macOS. Use `doctor --linux-x64` for the editor. `doctor --all` expects macOS, native Ubuntu and Windows. Each `start` checks its own target. |
| `BUSY` or an existing template | Leave the owner and assets alone. Reuse an already verified template. For an intentional rebuild, follow [replacement instructions](template-setup.md#replacing-a-verified-template). |
| `executor_failed` | Inspect `process.json` and `codex.err` under the printed output directory. Confirm CLI sign-in and model access. |
| Interrupted run | Check `bin/exuvia status --run-id ID` with the exact ID from `launch.json`. For your own interrupted guest, run `bin/exuvia cleanup --run-id ID` from the same checkout and confirm `deleted`. Never delete locks or VMs manually. |
| Unsupported run state version | Return to the original checkout and state root for cleanup. Never edit a schema number or owner to make a record load. |
| Linux cannot prove a writable profile | [Rebuild the template](template-setup.md#replacing-a-verified-template), including the separate Rosetta profile if installed. Older Linux helpers lack this proof. |

Keep `.tools/`, `.state/`, `results/` and SSH keys private. When the harness is idle, update a clean main checkout with `git pull --ff-only`. The repo skill updates with the code. Review [template changes](template-setup.md) before testing again because some guest helpers are baked into images.
