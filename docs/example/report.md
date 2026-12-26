# Exuvia report · PASS

The wave survived closing and reopening *The Time Machine*. Codex selected the cover, chose **Open book** and checked the full-size graph. All assertions passed on the first attempt.

[Watch the 26-second recording](../demo/plot.mp4?raw=1) · [Follow the timeline](timeline.md) · [Read the protocol](../../tests/exuvia/rillo-macos.md)

![The reopened note shows the equation, a zero crossing in the center and smaller peaks at each edge.](evidence/restored.desktop.webp)

[App window](evidence/restored.png)

## What ran

This is an abridged report from December 25, 2026. The [protocol](../../tests/exuvia/rillo-macos.md) specified each assertion. Host paths, guest identifiers, logs, accessibility dumps and the unedited recording stay private.

| Detail | Value |
| --- | --- |
| Build | [Rillo 1.12.0](https://github.com/mkuziuk/rillo/releases/tag/v1.12.0), published `Rillo-macOS-arm64.dmg`, no local build |
| Repository | [mkuziuk/rillo at 7bdc97dc62b8](https://github.com/mkuziuk/rillo/commit/7bdc97dc62b88ae263faabfb429c564a608d6a0e), clean |
| SHA-256 | `f64758681580265f2c6b9a98f519a87fd8cc87afc1c132a6277ed744ab8e7972` |
| Guest | macOS 26.6.2 ARM64 on local Tart, ARM64 application, Peekaboo 3.10.0 |
| Recording | Silent H.264, 904 frames, 301.33 seconds. The README shows a 26-second edit with the full desktop in view. |
| Credentials | None. The guest used bundled books and a synthetic equation. |
| Cleanup | `deleted` after 5 minutes 22 seconds |

## Results

| Check | Verdict | Evidence |
| --- | --- | --- |
| Verify and install the release | PASS | The checksum matched. The app launched in a fresh guest. |
| Populate the shelf | PASS | [Zero books](evidence/empty.png) became [ten](evidence/shelf.desktop.webp). |
| Create a canvas note on page 4 | PASS | The [preview](evidence/preview.png) and [inserted plot](evidence/inserted.png) showed a damped wave from −6 to 6. |
| Save the note | PASS | A [thumbnail](evidence/saved.png) appeared under Notes. |
| Reopen the book | PASS | After [selection](evidence/selected.webp), **Open book** in the [cover menu](evidence/menu.webp) returned to [Chapter I](evidence/reopened.png). |
| Inspect the note | PASS | The [full-size curve](evidence/restored.png) crossed the origin and diminished toward both edges. |

The check covered reopening a book in the same Rillo process. It did not cover relaunching the app, syncing or opening a personal library.

## Check the pixels yourself

From the Exuvia root, run `python3 docs/example/replay.py` with FFmpeg on your path. This optional [analysis](replay.py) works offline on the published screenshots. The script reads the midpoint of the blue stroke in each column, converts its height to graph units using the labeled grid and compares it with `sin(4*x)*exp(-x^2/8)`. Every column must have a stroke within four screen pixels of the expected height.

| View | Columns with a trace | Median absolute error in y |
| --- | ---: | ---: |
| Before saving | 366 of 366 | 0.0064 |
| After reopening | 527 of 527 | 0.0042 |

The two views use different scales. This measurement supplements the visual check. The same script reproduces the [black page diagnosis](scan.md) from an earlier run.

## Timing and setup

The VM was ready after 20 seconds. Exuvia dismissed two macOS setup banners in the guest before installation. The [first desktop capture](evidence/empty.desktop.webp) shows Rillo’s full toolbar. The DMG was installed at 46 seconds and Rillo launched at 48 seconds. Diagnostics finished at 5 minutes 21 seconds. Exuvia confirmed deletion one second later. These times include review of 18 desktop and window pairs.
