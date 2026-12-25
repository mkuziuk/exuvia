# Contributing to Exuvia

Small changes with a reproducible check are welcome. For a bug, describe the host version, guest, artifact format and architecture, expected behavior, observed result and cleanup status. Use a minimal example that you can share publicly. For sensitive reports, follow the [security guide](SECURITY.md).

## Check a change

Run the same host checks as [CI](.github/workflows/host-tests.yml) from the repository root on an Apple silicon Mac with macOS 26, Git, Rust 1.89 or later with Cargo, Python 3.9 or later, system `jq`, FFmpeg with `libx264` and `ffprobe`.

```sh
zsh tests/run-host-tests.zsh
```

The runner builds the release controller and its unit tests from `Cargo.lock`, then runs both against isolated fixtures. For a faster development cycle use `cargo test --locked`. Before submitting Rust changes run `cargo fmt --all -- --check` and `cargo clippy --locked --all-targets -- -D warnings`. Rebuild with `cargo build --locked --release --target-dir target` before using individual shell suites or benchmarking.

Up to four suites run at a time. Each gets a private home, temporary state, simulated hypervisors and a version-only Codex stub. The final check [replays the public screenshots](docs/example/replay.py) with FFmpeg. They require no guest images, personal keys or Codex account. Add a regression test that fails before your fix. Keep live guest and Keychain checks out of CI.

The hosted job has an eight-minute execution limit. Runner assignment can add queue time. A new push cancels obsolete checks on the same pull request. Pushes to `main` and ordinary manual runs keep the Apple silicon job described below.

Pull requests use Intel macOS 26 runners with pinned [FFmpeg and ffprobe archives](tests/ci-intel-media.zsh). The full VM-free suite runs alongside the default controller check for `aarch64-apple-darwin`. Both must pass. CI reuses Cargo dependencies and the two video archives within a pull request when the compiler and pins match. It removes Exuvia build outputs before saving that cache and verifies both archives on every run.

Use `--ci-fixtures` only in a disposable checkout with the Apple silicon Rust target installed. It writes a fixture build to `target/release` whose local host checks require the suite's sandbox and mock tools. These two fixture binaries skip compiler optimization. Dependencies keep their release settings. Rebuild with the default features before using Exuvia on a real host or measuring performance.

- For controller changes, start with [the command definitions](src/cli.rs), [run state](src/state.rs), [ownership checks](src/run.rs) and [lifecycle](src/lifecycle.rs). Resolve the target at creation. Preserve unknown top-level fields on current records and use the persisted target through cleanup. Keep [upgrades from earlier controllers](docs/install.md#switching-from-an-earlier-controller) outside the runtime.
- Keep template pins in [one place](config/pins.zsh). The build imports literal assignments from that file. Rebuild after a pin change. Use [the paired benchmark](docs/acceptance.md#timing-checks) to compare two release builds that support the current state format.
- For the Codex skill, edit [the tracked skill](skills/exuvia/SKILL.md). The repo discovery path is a relative symlink. Keep the two result schemas in sync.
- For a new desktop behavior, describe the explicit expectation, artifact provenance, stop conditions and allowed actions in a [protocol](tests/exuvia/). Keep checkpoints independent of window ordering.
- For VM lifecycle changes, check startup failures, concurrent ownership, cleanup and evidence. Preserve recorded identities and the checks that prove a clone is gone.
- For guest helpers, check [which files require a new template](docs/template-setup.md#replacing-a-verified-template). Coordinate any replacement with the machine owner.

## When GitHub has no Mac runner

After pushing reviewed changes to `mkuziuk/exuvia` main, the repository owner runs this from the clean checkout in a fresh session. Leave it running until it prints the result.

```sh
bin/check-host
```

Use the configured Apple silicon host with an authenticated `gh` owner session, Xcode command line tools, a [built controller](docs/install.md#build-the-controller), Cargo, Homebrew FFmpeg under `/opt/homebrew` and a [verified macOS template](docs/template-setup.md). The command gives GitHub two minutes from job creation to assign a Mac. Set `--wait-seconds` to 0–840 to change that window. Use `--run-id` to select a specific push of the current commit.

If GitHub assigns a runner, its result stands. Otherwise the host builds the controller and Rust unit tests from the exact reviewed commit archive. Exuvia sends that archive, both executables and the media tools to the disposable Mac. It checks both archive digests and probes the executables there before requesting cancellation. The guest runs the same tests without installing a compiler. A busy VM slot leaves the hosted job alone. The fallback runs the same suite only after GitHub confirms the job never started. It can also recover GitHub's explicit runner acquisition timeout. Failed tests and manual cancellations stop the check.

GitHub credentials stay on the host. After the suite passes and the VM is gone, the owner posts **Exuvia / Local Mac** on the commit. A separate [Actions run](.github/workflows/host-tests.yml) verifies that result against the unassigned job and commit. The original job keeps its cancellation or capacity failure. Pull requests always use GitHub-hosted runners.

## Verify on a guest

Read the [runbook](docs/runner.md) and [acceptance guide](docs/acceptance.md). Use one configured checkout for the entire run. Never give an unreviewed pull request access to a real VM host, a personal Keychain or the full-access Codex executor.

In the pull request, summarize the behavior change and list the tests you ran. Distinguish mocked coverage from a live guest result. For a live check, report both architectures, translation mode, verdict and verified cleanup. Keep raw reports, logs, screenshots and VM files private.
