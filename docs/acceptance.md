# Testing Exuvia

For the first live run on a new Mac, follow the [installation guide](install.md). It uses the editor supplied by Ubuntu template verification. The [example report](example/report.md) shows what to inspect after a run.

## Host checks

On an Apple Silicon Mac running macOS 26, make sure Git, Rust 1.89 or newer with Cargo, Python 3.9 or newer, `/usr/bin/jq`, FFmpeg with `libx264` and `ffprobe` are available. Run the suite from the repository root.

```sh
zsh tests/run-host-tests.zsh
```

The runner builds the Rust controller and runs its unit tests. The host suites use temporary directories, a Codex stub and simulated guests. They check run ownership, platform selection, installation, UI targeting, recording, credential handling, diagnostic collection, reporting and teardown. They exercise failure paths such as conflicting clone destinations, ambiguous windows and missing proof of deletion. They run without a VM, template, Keychain login or Codex account.

The [hosted checks](../CONTRIBUTING.md#check-a-change) report elapsed time and exit status for each suite. Up to four suites run concurrently in isolated homes. Use the job's start and finish times to measure execution, and the workflow creation time to include the runner queue. The eight-minute timeout applies to execution.

## Live results

### Pointer targeting on December 30, 2026

Both Ubuntu 24.04.5 ARM64 templates passed the profile write and editor checks. GNOME Text Editor rejected an AT-SPI caret setter during the first staging check. The revised check typed a prefix, clicked below the line, typed a suffix and verified both positions before replacing the text. It passed in GNOME Text Editor and the amd64 L3afpad fixture under Rosetta.

The architecture-independent DEB opened a separate GNOME portal on native ARM64 Ubuntu. On the first run the image showed the correct filename but the helper reported a mismatch. The revised check requires both the receipt and the visible value. On `6c4e046`, one edit verified `Exuvia proof.pdf` in the focused entry. The desktop showed a completion menu over the file list, with **Cancel** still visible. One click using the edited window's snapshot ID closed the chooser and the app confirmed cancellation. All eight checks passed without retries. Both guests were deleted and released the Linux slot.

On macOS 26.6.2 with Peekaboo 3.10.0, the first run stopped before button-down because the SSH probe could not identify the receiving window. After initializing AppKit in the probe, the same ARM64 ZIP passed in a fresh ARM64 guest. One drag drew a line across the fixture. One swipe moved the line up nine points and changed the accessible status to `exuvia fixture stroke 2`. Both guests were deleted and released the Mac slot. The ad hoc fixture ran despite a rejected Gatekeeper assessment. This check covers native AppKit gestures in one window.

### Ubuntu profiles and foreground input on December 27, 2026

Both Ubuntu 24.04.5 LTS images passed staging verification on an Apple silicon Mac. In each ARM64 guest the desktop user created a temporary app directory under `/home/admin/.config`, wrote settings and removed it. A click inside the editor reached the selected X11 client. The helper replaced the text with a path containing a space, read it back exactly and restored the keyboard marker. The second image also passed the x64 application probe under Rosetta. The editor check does not exercise a portal dialog.

The generated ARM64 AppKit fixture ZIP passed on macOS 26.6.2 with Peekaboo 3.10.0. After the ordinary input and button checks, one foreground drag drew a continuous stroke in the app. Both images showed the stroke and the accessibility status changed to `exuvia fixture dragged`. The guest was deleted and the lock released. That run covered a native drag only.

### Background Codex launch on December 27, 2026

On `d05a5ed`, the launcher returned a worker PID before the worker left the caller’s process group. The first launch ended before Codex started or a VM was created. Sending a hangup signal to that group immediately after launch reproduced the interruption in 20 of 20 tests with a Codex stub. On `8b015ee`, the worker started its own session before the launcher returned. All 20 tests completed.

On the fixed revision, `executor launch` started Codex CLI 0.180.0 in the background with the default `gpt-6.3-astra` model and `medium` reasoning. In a macOS 26.6.2 ARM64 guest, [Rillo 1.12.0 for ARM64](../tests/exuvia/rillo-macos.md) showed an empty library. Pressing Command-comma once opened Settings. The window capture still showed the library, while the subsequent desktop capture showed Settings. The smoke check ended there. The app launched in the guest even though the installation log recorded a rejected Gatekeeper assessment for its ad hoc signature.

`executor status` reported `completed` and `PASS`. The result digest, installation receipt, report and timeline matched. Exuvia confirmed deletion of the Tart clone 79 seconds after run creation and released the macOS lock.

### Local screenshot transfers on December 26, 2026

One Apple M4 Max ran the same five protocols on `a26176c` and `2ba129d` with identical templates and application hashes. All ten checks passed without retries. Exuvia deleted every guest and released each platform lock. The tests used neither credentials nor video. Each cell shows before → after.

| Guest and artifact | Start (s) | Observe (s) | Two PNGs (ms) | Creation to deletion (s) |
| --- | ---: | ---: | ---: | ---: |
| macOS, ARM64 ZIP | 26.30 → 26.01 | 1.79 → 1.73 | 214 → 134 | 93 → 94 |
| Ubuntu, architecture-independent DEB | 17.62 → 16.89 | 0.76 → 0.66 | 257 → 137 | 54 → 54 |
| Ubuntu, amd64 L3afpad via Rosetta | 18.29 → 18.12 | 0.81 → 0.69 | 263 → 137 | 67 → 55 |
| Windows, ARM64 EXE | 73.66 → 50.61 | 5.61 → 4.95 | 1622 → 990 | 155 → 129 |
| Windows, emulated x64 EXE | 52.53 → 52.39 | 6.07 → 5.10 | 1789 → 988 | 136 → 129 |

`/usr/bin/time -p` measured one `start` (clone through launch) and three `observe` calls per guest. Observe and PNG times are medians. The PNG interval estimates transfer, decoding and publication from the first temporary PNG’s creation to the JSON receipt’s final write. It falls inside `observe`. The final column includes screenshot review, diagnostics and teardown.

On Windows ARM64 the interval from VM start to the clone log’s creation fell from about 29 to 7 seconds. Both guests in a second pair passed in reverse build order and were deleted. With both clones near five seconds, `start` went from 49.77 to 59.37 seconds and median `observe` from 5.61 to 5.17 seconds. The screenshot interval fell from 1,633 to 990 ms. Observation improved in both pairs. Startup varied in both directions.

The [Rillo 1.12.0 protocol](../tests/exuvia/rillo-macos.md) also passed on `d83e0dc`. The saved plot survived reopening *The Time Machine*. The [pixel check](example/replay.py) found the expected curve within four pixels in every sampled column, 366 before saving and 527 after reopening. During the transition to Settings the desktop showed the panel while the earlier window image still showed the shelf. The guest was deleted.

### Rust controller

On December 24–25, 2026, one Mac ran 24 fresh clones. **21 passed, two failed a visual assertion and one was blocked.** All 24 guests were deleted. A separate executor ran each case without recording or credentials.

The first ten runs paired five protocols on the same artifacts and guest templates. They all passed without retries. The table shows cumulative seconds at three milestones for the first Rust version (`7219900`) and the indicated revision. Each executor checked the screenshots and accessibility data, then confirmed deletion and release of the platform lock.

| Guest and application | Revision | Desktop ready | App launched | Guest deleted |
| --- | --- | ---: | ---: | ---: |
| Tahoe 26.5, ARM64 ZIP | `0f5552a` | 18 → 16 | 26 → 26 | 84 → 88 |
| Ubuntu 24.04.5, architecture-independent DEB | `049a625` | 20 → 19 | 22 → 20 | 63 → 53 |
| Ubuntu 24.04.5, amd64 L3afpad via Rosetta | `049a625` | 19 → 17 | 22 → 19 | 70 → 56 |
| Windows 11 ARM64, native portable EXE | `0c0acad` | 57 → 44 | 77 → 61 | 168 → 138 |
| Windows 11 ARM64, emulated x64 portable EXE | `0c0acad` | 61 → 49 | 82 → 68 | 186 → 164 |

These are single observations. Timing starts at run creation and includes guest boot, review of each checkpoint, diagnostics and teardown. Executor reasoning time and host activity vary. The four fixture protocols checked the initial status, typed `accepted` and verified the change after pressing the button. The translated Linux protocol installed the pinned package, verified its guest SHA-256, typed `exuvia x64 input` and cleared the document.

Follow-up runs exercised the installer, readiness and evidence changes. Times are cumulative seconds from run creation. Every run ended with confirmed deletion and release of its platform lock, including the failed assertion.

| Guest and application | Revision | Desktop ready | App launched | Guest deleted | Result |
| --- | --- | ---: | ---: | ---: | --- |
| Windows 11, ARM64 EXE | `8e6460c` | 45 | 60 | 135 | PASS |
| Windows 11, x64 EXE | `8e6460c` | 41 | 56 | 129 | PASS |
| Windows 11, ARM64 EXE | `5dbcc9b` | 43 | 56 | 129 | PASS |
| Windows 11, x64 EXE | `5dbcc9b` | 39 | 53 | 135 | PASS |
| Ubuntu, amd64 L3afpad | `5dbcc9b` | 16 | 19 | 62 | PASS |
| Ubuntu, architecture-independent DEB | `5dbcc9b` | 17 | 19 | 52 | FAIL |
| Ubuntu, amd64 L3afpad | `1c72906` | 16 | 19 | 57 | PASS |
| Windows 11, ARM64 EXE | `0c695e7` | 43 | 57 | 131 | PASS |
| Windows 11, x64 EXE | `0c695e7` | 41 | 56 | 133 | PASS |
| Windows 11, ARM64 EXE | `837730a` | 42 | 55 | 124 | PASS |
| Windows 11, x64 EXE | `72592f0` | 41 | 55 | 132 | PASS |
| Ubuntu, amd64 L3afpad | `9234e93` | 18 | 21 | 57 | PASS |

Each follow-up Windows run verified the uploaded executable against its source SHA-256 inside the guest. The initial, typed and changed states shared one window handle. The last native run took 44 seconds less than the first Rust run. The last emulated run saved 54 seconds. Both reached the application in 55 seconds. No complete guest workflow demonstrated a twofold speedup.

On the last native Ubuntu run, click and type returned success but the field stayed empty. The two PNGs were byte-identical. GNOME logged desktop search activity during input. The executor stopped at that assertion without retrying. Later changes require keyboard focus on the exact X11 window and AT-SPI field. The independent template editor check exercises this path without repeating the failed product assertion.

After installing the focus fixes on both Ubuntu profiles, the template checks opened GNOME Text Editor and L3afpad, selected the text field, entered a marker and verified the text and screenshot. Two fresh translated clones then ran the L3afpad protocol on `1c72906` and `9234e93`. Both finished in 57 seconds. The screenshots showed the blank document, the expected text and the cleared document.

The [Rillo 1.12.0 protocol](../tests/exuvia/rillo-macos.md) also exercised an ARM64 DMG on Tahoe 26.5. Both attempts installed and launched it. The baseline stopped at Settings when navigation could not be established. On `c96fa14`, the first library capture showed only an empty window, so the first visual assertion failed. The evidence cannot distinguish an early capture from an application fault. Both clones were deleted. No timing comparison uses those incomplete scenarios.

### Tahoe 26.6.2 verification

On December 25, 2026, the replacement template passed verification on macOS 26.6.2 (25G83) with Peekaboo 3.10.0. Verification checked Accessibility, Screen Recording and Event Synthesizing, then confirmed the typed marker in TextEdit and captured its window. The previous template and manifest were backed up.

Two ZIP runs on `56478e7` stopped before installation with `WINDOW_NOT_FOUND`. A separate diagnostic clone showed that AccessibilityUIServer held focus without a window. Opening the existing Finder process restored a usable desktop.

Three fresh clones on `3af0643` exercised the same ARM64 fixture. The ZIP and DMG guests started with Terminal in front. The app bundle guest reproduced the windowless login. Exuvia opened Finder, confirmed its process ID and captured its window before installing the app. Each run verified the initial screen, typed `accepted` and confirmed the changed status in the same window after pressing **Change state**.

| Input | VM ready | App launched | Guest deleted | Result |
| --- | ---: | ---: | ---: | --- |
| ZIP | 18 | 25 | 83 | PASS |
| DMG | 17 | 39 | 109 | PASS |
| App bundle | 17 | 24 | 95 | PASS |

Times are cumulative seconds from run creation. All six clones were deleted and the platform lock was released. None used credentials or recording.

### Earlier shell controller

On December 24, 2026, separate executors ran the following checks one at a time on one Apple silicon Mac. Each used a fresh guest and verified deletion. Ready, launched and deleted times start at run creation. The recording column gives the length of the silent guest video.

| Guest | Application | Ready | Launched | Deleted | Recording | Result |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| macOS ARM64 | ARM64 ZIP | 18s | 27s | 78s | 56.67s | PASS |
| Ubuntu ARM64 | Architecture-independent DEB | 20s | 22s | 55s | 29.25s | PASS |
| Ubuntu ARM64 | amd64 DEB via Rosetta | 19s | 22s | 60s | 34.25s | PASS |
| Windows 11 ARM64 | Emulated x64 portable EXE | 58s | 84s | 162s | 87.75s | PASS |

On macOS, native Ubuntu and Windows, the executor typed `accepted` into an ordinary field, pressed **Change state** and verified that the changed status displayed the entered text. The translated Ubuntu case used L3afpad and verified that typed text appeared and could be cleared. Both Ubuntu guests installed the DEB with `dpkg`. The translated case also verified the uploaded package checksum.

Each run included visual inspection, accessibility evidence and a timeline. All four recordings matched the saved size and SHA-256. Full decoding confirmed the frame count, changing images and one H.264 stream without audio. None of these runs used credentials. The macOS guest showed the expected Peekaboo consent renewal. The Windows evaluation watermark came from the guest image.

On December 23, successful runs also covered direct launch of a macOS app bundle (60s), a macOS DMG interaction (95s) and a native Windows ARM64 portable EXE (237s). These times include deletion. They are individual observations on one Mac.

**Coverage limits.** Linux uses GNOME on X11. Both x64 cases use translation on an ARM64 kernel. Native x64 performance, hardware, drivers, GPU behavior and Wayland remain untested. AppImage validation, MSI handling, the macOS Finder focus retry and discarding a recording before credential lookup have host-test coverage only.

## Run one live check

Read the [runbook](runner.md) and [verify the selected template](template-setup.md) first. Use a clean, trusted Exuvia checkout. Commands below run from its root. The launcher gives a separate Codex executor `danger-full-access` on your Mac. Trust the application repository, protocol and artifact before running it.

1. Choose one case below. Prepare its artifact before launching the executor. A fresh clone contains fixture sources and protocols. Build outputs under `dist/` stay local.
2. Append `--dry-run` to preview a launcher command. Check the harness, repository, protocol, platform, artifact and translation mode. Omit the flag for the actual run. Add `--record-video` only if you want a recording.
3. Set `output_dir` to the path printed by the launcher. While the executor is starting or running, repeat only the status command.

   ```sh
   bin/exuvia executor status "$output_dir" --wait-seconds 30
   ```

4. Review the report and timeline at `result.report_path` and `result.timeline_path`. Check the recorded guest and artifact architectures, SHA-256, launch identity, every screenshot and accessibility assertion, and any retry. A pass requires `PASS` or `PASS_WITH_RETRY`, `run.status` of `deleted` and release of the platform lock. Never retry a failed product assertion automatically.
5. If interrupted, use `bin/exuvia status --run-id ID` with the exact ID from `launch.json`. For an owned guest that still needs teardown, use `bin/exuvia cleanup --run-id ID` in the same checkout. Confirm deletion before starting another case in a fresh executor.

Allow about 12 minutes from artifact readiness through cleanup and reporting. Template preparation and fixture builds take additional time. Keep raw logs, executor output, screenshots and recordings private.

### macOS

Use the verified Tahoe template and a working Swift compiler with the macOS SDK. For a fresh build, create a temporary application repository and build its AppKit fixture once.

```zsh
work=$(mktemp -d) &&
  repo="$work/app" &&
  tests/create-acceptance-repo.zsh "$repo" &&
  "$repo/scripts/build-fixture.zsh"
```

Keep the shell open and run one case from the Exuvia checkout. The launcher finds the protocol and artifact relative to the generated application repository.

```sh
bin/exuvia executor launch --repo "$repo" --platform macos \
  --artifact dist/Exuvia-Fixture.zip --protocol tests/exuvia/default.md
```

In the generated fixture, the drag strip checks for a press on the left, movement into the right third and release there. Check the drag and then a swipe at a different height. Verify the new stroke in the window and the changed status in the accessibility snapshot after each action. A driver trail on the desktop alone is inconclusive.

To test another format after deletion, change the artifact to `'dist/Exuvia Fixture.app'` or `dist/Exuvia-Fixture.dmg`. Each executor tests only the supplied artifact. The generated protocol checks the local build's checksums. Use the [reference ZIP protocol](../tests/exuvia/macos-local.md) only for the pinned `dist/macos-routing/Exuvia-Fixture.zip` in the harness checkout. Packaging and signing a fresh build can change its digest.

### Ubuntu ARM64

For native Ubuntu, build the architecture-independent DEB from the current fixture. Compare its SHA-256 with the [native protocol](../tests/exuvia/linux-local.md). Stop on a mismatch. The executor checks the visible status change through AT-SPI, replaces a filename in the desktop portal and clicks **Cancel** using the chooser image. The fixture never opens or saves the selected file.

```sh
python3 tests/build-acceptance-fixtures.py --platform linux
```

```sh
bin/exuvia executor launch --repo "$PWD" --platform linux \
  --artifact dist/linux/exuvia-fixture_1.0.0_all.deb --protocol tests/exuvia/linux-local.md
```

For the [x64 editor check](../tests/exuvia/linux-x64.md), use the separate Rosetta template and the package saved by verification. Confirm the guest is `aarch64`, the artifact is `amd64` and `application.installation.x64_emulated` is true.

```sh
state_dir=$(bin/exuvia state-dir) &&
  bin/exuvia executor launch --repo "$PWD" --platform linux --linux-x64 \
    --artifact "$state_dir/template-linux-x64/fixture-amd64.deb" --protocol tests/exuvia/linux-x64.md
```

### Windows 11 ARM

Keep VMware Fusion open through cleanup. Both builds require .NET SDK 8.0.419 and its restore inputs. Prepare only the missing fixture for the selected case, then check its PE architecture and SHA-256 against its protocol. Missing prerequisites or a mismatched artifact mean `BLOCKED`. Use the portable EXE without installer switches.

For [native ARM64](../tests/exuvia/windows.md), build with PowerShell and `dotnet` on your path.

```sh
pwsh -NoProfile -File tests/create-windows-acceptance-fixture.ps1 -OutputDirectory dist/windows
```

```sh
bin/exuvia executor launch --repo "$PWD" --platform windows \
  --artifact dist/windows/ExuviaFixture.exe --protocol tests/exuvia/windows.md
```

For [emulated x64](../tests/exuvia/windows-x64.md), use the x64 build and protocol in a separate session.

```sh
dotnet_path=$(command -v dotnet) &&
  python3 tests/build-acceptance-fixtures.py --platform windows --architecture x64 --dotnet "$dotnet_path"
```

```sh
bin/exuvia executor launch --repo "$PWD" --platform windows \
  --artifact dist/windows-x64/ExuviaFixture.exe --protocol tests/exuvia/windows-x64.md
```

Both cases require an unlocked console, one exact window handle, verified WinApp input and a visible status change. Confirm the full clone was deleted. Report the two architectures separately. MSI acceptance requires its own trusted package and explicit protocol.

## Optional video checks

For a requested recording, open `evidence/recording.mp4` from the report. Verify the guest desktop changes during the actions and that the file has one H.264 stream with no audio. Compare its size and SHA-256 with `video.bytes` and `video.sha256` in `bin/exuvia status --run-id ID`. A failed requested recording blocks a pass. Always verify teardown. See [guest video](runner-reference.md#guest-video).

## Live secret check

Run `tests/test_secret_live.zsh` only as a separate, explicitly authorized macOS Keychain check. It builds a disposable fixture, creates a temporary Keychain entry with a generated test value, checks authentication through `bin/exuvia secret type`, scans run artifacts, deletes the VM and removes the entry. The test's direct Keychain setup is limited to that synthetic value. For application accounts, follow the [Keychain procedure](runner.md#keychain-backed-authentication).

Inspect both printed screenshots. The secure field must be empty before entry, no capture may occur while the value is present, and the authenticated state must omit it. In any separately authorized login run with recording requested, verify `video.status` is `omitted`, all partial and final recordings are absent and capture never resumes. Each platform needs its own live evidence before claiming credential coverage.

## Timing checks

For a quick VM-free sample, [build the controller](install.md#build-the-controller) and run these commands from the repository root.

```sh
zsh tests/benchmark_workflow.zsh
zsh tests/benchmark_workflow.zsh --include-x64
```

The first command measures one mock workflow per platform with the installed Codex CLI for the version check. The second adds translated Ubuntu and Windows app profiles. Both report stage times and SSH and SCP counts.

### Compare two release builds

Set `baseline` to a separate trusted checkout that supports the current state format, guest identities and `EXUVIA_STATE_DIR`. Build both revisions in release mode. The driver uses the same mock programs and version-only Codex stub with temporary state and recording off. Each controller uses its own helpers and configuration. The driver checks SSH and SCP counts against a warm-up run for each build and alternates which revision runs first in each pair.

```sh
baseline=/path/to/trusted/exuvia-checkout
cargo build --locked --release --target-dir target &&
  (cd "$baseline" && cargo build --locked --release --target-dir target) &&
  python3 tests/compare_workflows.py "$baseline" --samples 20 &&
  python3 tests/compare_workflows.py "$baseline" --samples 5 --retry-ssh &&
  python3 -B tests/compare_windows_ui.py "$baseline" --samples 12
```

The default timing case has an immediately available SSH server. `--retry-ssh` makes the first readiness probe fail once, then requires a successful retry and exactly one additional SSH call. The mock adds no delay. Report this case separately because it measures the controller’s retry schedule.

Add `--json` to the timing command for the individual times and quartiles. Each total sums the elapsed time for `new-run`, `start`, `observe`, `timeline add` and `finish`. That includes Git, the command launcher, mock hypervisors and guest tools, collection, cleanup and reporting. The independent report rerender appears separately. A sample must produce the checkpoint files, a report, a passing outcome, verified deletion and a released platform lock. Both x64 cases must preserve the separate guest and app architectures.

Use these measurements to compare controller overhead. They exclude real VM boot, networking, display rendering and application execution. Measuring those costs requires fresh live runs on the same host.

To include trusted artifact files, set `artifacts` to a directory containing `macos.dmg`, `linux.deb`, `linux-x64.deb`, `windows.exe` and `windows-x64.exe`. The driver hashes each source before timing and checks the recorded SHA-256 after each start. The guests still use simulated installers.

```sh
python3 -B tests/compare_workflows.py "$baseline" --artifacts "$artifacts" --samples 12 --json
```

With `a26176c` as the baseline, `d83e0dc` finished first in 181 of 185 alternating workflow pairs on the same Apple M4 Max. Across the five simulated profiles, median elapsed time fell 4.6–5.3% for small inputs (20 pairs each), 24.7–34.7% with one missed SSH probe (5 pairs) and 3.7–5.3% with the Rillo DMG, both DEBs and the two portable EXEs (12 pairs). SSH and SCP counts stayed the same. In 12 pairs per [Windows UI tree](#windows-accessibility-trees), `observe` was 1.52–1.61× as fast. The normalized accessibility trees and summaries matched.

### Repeat measurements against the first Rust version

The measurements below are historical. The cited revisions used their own benchmark fixtures and a different state format. Use the current driver only with builds that support the current format.

The same Apple M4 Max ran locked release builds of `7219900` and `9234e93` with the [paired driver](https://github.com/mkuziuk/exuvia/blob/9234e932b1704b88785576c85a455b32e9269969/tests/compare_workflows.py). Each cell gives two medians in milliseconds and their ratio. The three scenarios use the same five simulated guest profiles. The revised controller finished first in 185 of 185 [individual pairs](controller-repeat.csv). The [earlier measurements](https://github.com/mkuziuk/exuvia/blob/c19aead083b533052cd989607be92940916367e0/docs/acceptance.md#repeat-measurements-against-the-first-rust-version) used `1c72906` and the previous Windows transport fixture.

| Profile | Small inputs, 20 pairs | First SSH probe fails, 5 pairs | Supplied files, 12 pairs |
| --- | ---: | ---: | ---: |
| macOS | 237.35 → 166.95 (1.42×) | 2269.80 → 454.80 (4.99×) | 545.55 → 239.55 (2.28×) |
| Ubuntu | 233.00 → 160.65 (1.45×) | 2268.80 → 442.80 (5.12×) | 234.40 → 161.05 (1.46×) |
| Windows | 509.75 → 385.45 (1.32×) | 2536.00 → 665.60 (3.81×) | 825.75 → 559.40 (1.48×) |
| Ubuntu, amd64 app | 249.05 → 172.00 (1.45×) | 2281.60 → 455.30 (5.01×) | 253.50 → 174.85 (1.45×) |
| Windows, x64 app | 507.80 → 384.20 (1.32×) | 2545.40 → 669.80 (3.80×) | 805.40 → 548.10 (1.47×) |

With small inputs, `new-run` alone improved by 2.74–2.81×. macOS used one fewer SSH call. Ubuntu and Windows each used two fewer SSH calls. Windows also saved two SCP transfers and macOS saved one. A missed probe benefits from the shorter initial retry delay. A guest that still needs to boot may miss several probes.

The supplied files in this batch were the [Rillo 1.12.0 DMG](../tests/exuvia/rillo-macos.md), the native Linux fixture, [L3afpad](../tests/exuvia/linux-x64.md) and the ARM64 and x64 Windows fixtures from the measured revision. Guest installation, rendering and input were simulated. These measurements do not establish an application verdict.

### Windows accessibility trees

The [Windows observation benchmark](../tests/compare_windows_ui.py) times `observe` on a simulated guest with a fixed PNG. It checks every node in the original window tree, each control's own fields, the displayed summary and the remaining count. The flat index no longer repeats subtrees under every parent. Descendants remain in `data.windows`.

On the same Apple M4 Max, the medians below exclude one warm-up per controller and use 12 alternating pairs. Times include launching the CLI and the mock transport. The last two columns measure the saved accessibility JSON.

| Nested panels | Buttons | `7219900` | `9234e93` | Speedup | Earlier bytes | Revised bytes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 35.8 ms | 34.1 ms | 1.05× | 1,532 | 1,332 |
| 20 | 550 | 69.5 ms | 36.9 ms | 1.88× | 2,484,961 | 348,806 |
| 12 | 1,600 | 97.3 ms | 40.5 ms | 2.40× | 4,764,828 | 1,009,841 |
| 40 | 1,200 | 164.1 ms | 39.5 ms | 4.15× | 10,147,202 | 764,547 |

### Earlier shell-to-Rust measurements

The table compares the [shell controller](https://github.com/mkuziuk/exuvia/commit/cc9a6ff788a86c97a94d7f6a02789ac702675e01) (`cc9a6ff`) with the [Rust release build](https://github.com/mkuziuk/exuvia/commit/f9adbb733e830e9644aa96e8285739a6316f59a2) (`f9adbb7`) on an Apple M4 Max running macOS 27.3 (26C62), Rust 1.97.1 and Apple jq 1.7.1. Both batches used the same controller binary and clean source archives. Each batch ran 20 alternating pairs per profile.

The first two timing columns give the initial medians in milliseconds and the 25th to 75th percentiles in parentheses. Each speedup is the shell median divided by the Rust median for that batch. Counts match across batches and show shell → Rust, or one number where both made the same number of calls.

| Mock workflow | Shell, ms | Rust, ms | Speedup | Repeat speedup | Controller jq calls | SSH calls | SCP calls |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS | 668.1 (666.0–669.7) | 232.5 (230.0–233.9) | 2.87× | 2.85× | 90 → 0 | 19 | 6 |
| Ubuntu | 656.4 (652.8–661.3) | 229.4 (227.5–232.4) | 2.86× | 2.85× | 91 → 0 | 26 → 25 | 2 |
| Windows | 1691.6 (1687.2–1695.3) | 1015.0 (1012.4–1016.9) | 1.67× | 1.67× | 144 → 0 | 17 | 7 |
| Ubuntu, amd64 app | 687.0 (684.7–691.8) | 245.4 (243.5–246.2) | 2.80× | 2.81× | 96 → 0 | 28 → 27 | 2 |
| Windows, x64 app | 1689.8 (1687.2–1697.4) | 1015.2 (1011.1–1017.5) | 1.66× | 1.67× | 144 → 0 | 17 | 7 |

Rust finished faster in all 200 pairs. The `start` command accounted for the largest drop in median time on every profile. The speedup for each profile changed by less than 1% between batches. These results measure the mock workflow on this host.

The Ubuntu fixture used an architecture-independent DEB by default and an amd64 DEB with Rosetta. The Windows fixtures simulated ARM64 and x64 MSI packages. Both x64 profiles used ARM64 guests. The Linux controller reused the desktop user ID verified during readiness, saving one SSH call. The archived jq count covered only the controller's configured JSON tool. It excluded mock programs and template maintenance.

[Individual timings](controller-benchmark.csv) include the batch, every measured stage, pair number and order within the pair. The separate `report_ms` column is excluded from `total_ms`. Each column is rounded independently to 0.1 ms.
