# Testing Exuvia

For the first live run on a new Mac, follow the [installation guide](install.md). It uses the editor supplied by Ubuntu template verification. The [example report](example/report.md) shows what to inspect after a run.

## Host checks

On an Apple Silicon Mac running macOS 26, make sure Git, Rust 1.89 or newer with Cargo, Python 3.9 or newer, `/usr/bin/jq`, FFmpeg with `libx264` and `ffprobe` are available. Run the suite from the repository root.

```sh
zsh tests/run-host-tests.zsh
```

The runner builds the Rust controller and runs its unit tests. The host suites use temporary directories, a Codex stub and simulated guests. They check run ownership, platform selection, installation, UI targeting, recording, credential handling, diagnostic collection, reporting and teardown. They exercise failure paths such as conflicting clone destinations, ambiguous windows and missing proof of deletion. They run without a VM, template, Keychain login or Codex account.

## Live results

These live results were collected with the previous shell controller. On December 24, 2026, separate executors ran the following checks one at a time on a single Apple Silicon Mac. Each used a fresh guest and verified deletion. Ready, launched and deleted times start at run creation. The recording column gives the length of the silent guest video.

| Guest | Application | Ready | Launched | Deleted | Recording | Result |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| macOS ARM64 | ARM64 ZIP | 18s | 27s | 78s | 56.67s | PASS |
| Ubuntu ARM64 | Architecture-independent DEB | 20s | 22s | 55s | 29.25s | PASS |
| Ubuntu ARM64 | amd64 DEB via Rosetta | 19s | 22s | 60s | 34.25s | PASS |
| Windows 11 ARM64 | Emulated x64 portable EXE | 58s | 84s | 162s | 87.75s | PASS |

On macOS, native Ubuntu and Windows, the executor typed `accepted` into an ordinary field, pressed **Change state** and verified `maclab fixture changed: accepted`. The translated Ubuntu case used L3afpad and verified that typed text appeared and could be cleared. Both Ubuntu guests installed the DEB with `dpkg`. The translated case also verified the uploaded package checksum.

Each run included visual inspection, accessibility evidence and a timeline. All four recordings matched the saved size and SHA-256. Full decoding confirmed the frame count, changing images and one H.264 stream without audio. None of these runs used credentials. The macOS guest showed the expected Peekaboo consent renewal. The Windows evaluation watermark came from the guest image.

On December 23, successful runs also covered direct launch of a macOS app bundle (60s), a macOS DMG interaction (95s) and a native Windows ARM64 portable EXE (237s). These times include deletion. They are individual observations on one Mac.

**Coverage limits.** Linux uses GNOME on X11. Both x64 cases use translation on an ARM64 kernel. Native x64 performance, hardware, drivers, GPU behavior and Wayland remain untested. AppImage validation, MSI handling, the macOS Finder focus retry and discarding a recording before credential lookup have host-test coverage only.

## Run one live check

Read the [runbook](runner.md) and [verify the selected template](template-setup.md) first. Use a clean, trusted Exuvia checkout. Commands below run from its root. The launcher gives a separate Codex executor `danger-full-access` on your Mac. Trust the application repository, protocol and artifact before running it.

1. Choose one case below. Prepare its artifact before launching the executor. A fresh clone contains fixture sources and protocols. Build outputs under `dist/` stay local.
2. Append `--dry-run` to preview a launcher command. Check the harness, repository, protocol, platform, artifact and translation mode. Omit the flag for the actual run. Add `--record-video` only if you want a recording.
3. Set `output_dir` to the path printed by the launcher. While the executor is starting or running, repeat only the status command.

   ```sh
   python3 skills/exuvia/scripts/status.py "$output_dir" --wait-seconds 30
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
python3 skills/exuvia/scripts/run.py --repo "$repo" --platform macos \
  --artifact dist/Maclab-Fixture.zip --protocol tests/exuvia/default.md
```

To test another format after deletion, change the artifact to `'dist/Maclab Fixture.app'` or `dist/Maclab-Fixture.dmg`. Each executor tests only the supplied artifact. The generated protocol checks the local build's checksums. The [reference ZIP protocol](../tests/exuvia/macos-local.md) is reserved for the original pinned ZIP. Packaging and signing a fresh build can change its digest.

### Ubuntu ARM64

For native Ubuntu, build the architecture-independent DEB once if missing. Compare its SHA-256 with the [native protocol](../tests/exuvia/linux-local.md). Stop on a mismatch. The executor checks the visible status change through AT-SPI on the X11 desktop.

```sh
python3 tests/build-acceptance-fixtures.py --platform linux
```

```sh
python3 skills/exuvia/scripts/run.py --repo "$PWD" --platform linux \
  --artifact dist/linux/maclab-fixture_1.0.0_all.deb --protocol tests/exuvia/linux-local.md
```

For the [x64 editor check](../tests/exuvia/linux-x64.md), use the separate Rosetta template and the package saved by verification. Confirm the guest is `aarch64`, the artifact is `amd64` and `x64_emulated_smoke` is true.

```sh
state_dir=$(bin/exuvia state-dir) &&
  python3 skills/exuvia/scripts/run.py --repo "$PWD" --platform linux --linux-x64 \
    --artifact "$state_dir/template-linux-x64/fixture-amd64.deb" --protocol tests/exuvia/linux-x64.md
```

### Windows 11 ARM

Keep VMware Fusion open through cleanup. Both builds require .NET SDK 8.0.419 and its restore inputs. Prepare only the missing fixture for the selected case, then check its PE architecture and SHA-256 against its protocol. Missing prerequisites or a mismatched artifact mean `BLOCKED`. Use the portable EXE without installer switches.

For [native ARM64](../tests/exuvia/windows.md), build with PowerShell and `dotnet` on your path.

```sh
pwsh -NoProfile -File tests/create-windows-acceptance-fixture.ps1 -OutputDirectory dist/windows
```

```sh
python3 skills/exuvia/scripts/run.py --repo "$PWD" --platform windows \
  --artifact dist/windows/MaclabFixture.exe --protocol tests/exuvia/windows.md
```

For [emulated x64](../tests/exuvia/windows-x64.md), use the x64 build and protocol in a separate session.

```sh
dotnet_path=$(command -v dotnet) &&
  python3 tests/build-acceptance-fixtures.py --platform windows --architecture x64 --dotnet "$dotnet_path"
```

```sh
python3 skills/exuvia/scripts/run.py --repo "$PWD" --platform windows \
  --artifact dist/windows-x64/MaclabFixture.exe --protocol tests/exuvia/windows-x64.md
```

Both cases require an unlocked console, one exact window handle, verified WinApp input and a visible status change. Confirm the full clone was deleted. Report the two architectures separately. MSI acceptance requires its own trusted package and explicit protocol.

## Optional video checks

For a requested recording, open `evidence/recording.mp4` from the report. Verify the guest desktop changes during the actions and that the file has one H.264 stream with no audio. Compare its size and SHA-256 with `video.bytes` and `video.sha256` in `bin/exuvia status --run-id ID`. A failed requested recording blocks a pass. Always verify teardown. See [guest video](runner-reference.md#guest-video).

## Live secret check

Run `tests/test_secret_live.zsh` only as a separate, explicitly authorized macOS Keychain check. It builds a disposable fixture, creates a temporary Keychain entry with a generated test value, checks authentication through `bin/exuvia secret type`, scans run artifacts, deletes the VM and removes the entry. The test's direct Keychain setup is limited to that synthetic value. For application accounts, follow the [Keychain procedure](runner.md#keychain-backed-authentication).

Inspect both printed screenshots. The secure field must be empty before entry, no capture may occur while the value is present, and the authenticated state must omit it. In any separately authorized login run with recording requested, verify `video.status` is `omitted`, all partial and final recordings are absent and capture never resumes. Each platform needs its own live evidence before claiming credential coverage.

## Timing checks

```sh
zsh tests/benchmark_workflow.zsh
zsh tests/benchmark_workflow.zsh --count-jq
```

The benchmark uses the installed Codex CLI for its version check. The first command measures one mock workflow per platform, from run creation through launch, observation, timeline entry, diagnostics, deletion and reporting. A separate report render is outside the total. The second command counts controller `jq` invocations instead of measuring time. Both include mock SSH and SCP counts.

To compare revisions, pass a trusted checkout path as the final argument. Alternate revisions on the same host, keep recording off and compare medians from several runs. These measurements include mock overhead. Measure real boot, network and GUI latency with a live guest.
