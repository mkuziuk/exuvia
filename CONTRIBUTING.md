# Contributing to Exuvia

Small changes with a reproducible check are welcome. For a bug, describe the host version, guest, artifact format and architecture, expected behavior, observed result and cleanup status. Use a minimal example that you can share publicly. For sensitive reports, follow the [security guide](SECURITY.md).

## Check a change

Run the same host checks as [CI](.github/workflows/host-tests.yml) from the repository root on an Apple silicon Mac with macOS 26, Git, Python 3.9 or later, system `jq`, FFmpeg with `libx264` and `ffprobe`.

```sh
zsh tests/run-host-tests.zsh
```

The suites use temporary state, simulated hypervisors and a version-only Codex stub. The final check [replays the public screenshots](docs/example/replay.py) with FFmpeg. They require no guest images, personal keys or Codex account. Add a regression test that fails before your fix. Keep live guest and Keychain checks out of CI.

- For the Codex skill, edit [the tracked skill](skills/exuvia/SKILL.md). The repo discovery path is a relative symlink. Keep the two result schemas in sync.
- For a new desktop behavior, describe the explicit expectation, artifact provenance, stop conditions and allowed actions in a [protocol](tests/exuvia/). Keep checkpoints independent of window ordering.
- For VM lifecycle changes, check startup failures, concurrent ownership, cleanup and evidence. Preserve recorded identities and the checks that prove a clone is gone.
- For guest helpers, check [which files require a new template](docs/template-setup.md#replacing-a-verified-template). Coordinate any replacement with the machine owner.

## Verify on a guest

Read the [runbook](docs/runner.md) and [acceptance guide](docs/acceptance.md). Use one configured checkout for the entire run. Never give an unreviewed pull request access to a real VM host, a personal Keychain or the full-access Codex executor.

In the pull request, summarize the behavior change and list the tests you ran. Distinguish mocked coverage from a live guest result. For a live check, report both architectures, translation mode, verdict and verified cleanup. Keep raw reports, logs, screenshots and VM files private.
