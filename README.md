<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark) and (prefers-reduced-motion: reduce)" srcset="docs/brand/night-still.png">
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/brand/day-still.png">
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/night.png">
    <img src="docs/brand/day.png" alt="A sleeping turquoise gecko with three glowing spots" width="92" height="92">
  </picture>
  <br>
  Exuvia
</h1>

<p align="center">
  Give Codex a fresh desktop for every test.<br>
  Test macOS, Ubuntu and Windows builds in disposable VMs on one Apple silicon Mac.<br>
  Run <a href="#test-x64-apps-on-apple-silicon">x64 apps</a> on Ubuntu with Rosetta and on Windows 11 with built-in emulation.
</p>

<p align="center">
  <a href="#add-the-exuvia-skill">Add the skill</a> ·
  <a href="#replay-the-evidence">Replay the evidence</a> ·
  <a href="docs/example/report.md">Example report</a> ·
  <a href="docs/install.md">Set up a guest</a> ·
  <a href="#supported-apps">Supported apps</a> ·
  <a href="docs/runner.md">Runbook</a>
</p>

## Add the Exuvia skill

To use [`$exuvia`](skills/exuvia/SKILL.md) from any project, paste this into your coding agent.

```text
Add the Exuvia skill to Codex. Reuse my trusted mkuziuk/exuvia checkout
or clone https://github.com/mkuziuk/exuvia.git into ~/Projects/exuvia.
Run bin/install-skill from that checkout and verify ~/.agents/skills/exuvia
links to its skills/exuvia directory. Keep any existing skill intact.
Stop before setting up or starting a VM.
```

Or run these commands in Terminal with Git and Python 3.9+. If you already have a checkout, run just `bin/install-skill` from its root.

```sh
git clone https://github.com/mkuziuk/exuvia.git ~/Projects/exuvia &&
  cd ~/Projects/exuvia &&
  bin/install-skill
```

Codex already discovers the skill inside the Exuvia checkout. Restart Codex if `$exuvia` is missing. Before running a test, [build the Rust controller](docs/install.md#build-the-controller) and [prepare your first guest](docs/install.md#3-prepare-ubuntu-for-x64-apps).

**Upgrading from an earlier controller?** [Finish outstanding runs with their original checkout](docs/install.md#switching-from-an-earlier-controller) before switching. Exuvia uses a new run format, VM names and guest tools.

## Does the plot survive closing the book?

<a href="docs/demo/plot.webp">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/demo/plot.png">
    <img src="docs/demo/plot.webp" width="900" alt="In a fresh macOS guest, Codex saves a damped wave in The Time Machine. A click selects the book, so Codex reopens it through the menu and checks the full plot. The guest is deleted.">
  </picture>
</a>

Exuvia installed [Rillo](https://github.com/mkuziuk/rillo) in a clean macOS guest. Codex plotted a wave on page 4 of *The Time Machine*, saved it and went back to the shelf. Clicking the cover selected the book. Codex inspected the screen, tried **Open book** from the menu and found the curve intact.

**PASS_WITH_RETRY** · [Watch the recording](docs/demo/plot.mp4?raw=1) · [Follow the screenshots](docs/example/timeline.md) · [Read the report](docs/example/report.md)

## Catch a black page that still has text

<a href="docs/demo/scan.webp">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/demo/scan.png">
    <img src="docs/demo/scan.webp" width="900" alt="A visible reader shows three orange tide markers. In a separate offscreen test the scan goes blank, then black. Six OCR text nodes exist while every pixel on the canvas is black.">
  </picture>
</a>

In an earlier Rillo release candidate, the scan looked fine in the foreground. A diagnostic running two hidden readers in the guest caught a different result. OCR populated six text nodes while **all 1,171,848 pixels** on one page were black. A test that only counted text would have passed.

**FAIL** · [Watch the comparison](docs/demo/scan.mp4?raw=1) · [Inspect the failure](docs/example/scan.md)

## Replay the evidence

With Python 3 and FFmpeg installed, run this from the checkout. It checks both pairs of screenshots locally. It needs no VM or Codex account.

```sh
python3 docs/example/replay.py
```

The [script](docs/example/replay.py) compares the teal stroke with `sin(4*x)*exp(-x^2/8)` column by column. It also checks the interior of each scanned page for solid black.

## Test your app

**The Codex executor has full access to your Mac.** It runs with `danger-full-access` in the application checkout. Use only trusted repositories, protocols and builds. Read the [security guide](SECURITY.md) before running a live test.

Once [a guest is ready](docs/install.md), give [`$exuvia`](skills/exuvia/SKILL.md) a repository, a built artifact and a behavior to check. Exuvia boots a clean clone, installs the build, lets Codex inspect and interact with its windows, then verifies that the clone is gone.

```text
Use $exuvia on macOS for ~/Projects/reader with dist/Reader.zip.
Create a note, close the book and reopen it. Verify the note is still there.
Stop at sign-in.
```

You can also [launch from Terminal](docs/install.md#test-another-repository). Use `--dry-run` to preview the request, `--protocol` to repeat a [regression check](tests/exuvia/rillo-macos.md) or `--record-video` to save a silent recording of the guest desktop. Recording is off by default. [Credential entry](docs/runner.md#keychain-backed-authentication) discards the entire video before reading a secret.

## Supported apps

| Desktop | Guest | Builds |
| --- | --- | --- |
| macOS Tahoe | ARM64 · Tart · Peekaboo | `.app`, `.dmg`, `.zip` |
| Ubuntu 24.04 | ARM64 · Tart · GNOME on X11 | arm64 or `all` DEB, AArch64 AppImage |
| Ubuntu with `--linux-x64` | ARM64 · Tart · Rosetta | amd64 DEB, x86_64 AppImage |
| Windows 11 | ARM64 · VMware Fusion · WinApp | ARM64 or x64 MSI, portable EXE |

Keep Fusion open during Windows tests. Installer EXEs are unsupported. Ubuntu uses X11. Wayland needs separate testing.

### Test x64 apps on Apple silicon

Both guests run ARM64 operating systems. Translation lets you check whether your x64 app installs, launches and responds to input. Use native x64 hardware to test drivers, GPU behavior and performance.

- **Ubuntu** — Ask `$exuvia` for Ubuntu x64 or pass `--platform linux --linux-x64` to the launcher. The [Rosetta template](docs/install.md#3-prepare-ubuntu-for-x64-apps) runs amd64 DEBs and x86_64 AppImages.
- **Windows 11** — Use `--platform windows`. [Windows on Arm](docs/install.md#windows-11-arm) automatically emulates x64 apps. For a portable EXE, supply its executable name with `--app-name`.

In [live tests of the Rust controller](docs/acceptance.md#rust-controller), Exuvia typed and cleared text in an amd64 Ubuntu editor and verified that an x64 Windows app updated its status after a button click. The [paired benchmarks](docs/acceptance.md#repeat-measurements-against-the-first-rust-version) use simulated guests to isolate controller changes.

Exuvia is experimental. See [what’s been tested](docs/acceptance.md) and [how to contribute](CONTRIBUTING.md).

[Template setup](docs/template-setup.md) · [Diagnostics](docs/runner-reference.md) · [Artwork and demos](docs/credits.md) · [MIT license](LICENSE)
