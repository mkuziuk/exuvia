# Exuvia report · PASS_WITH_RETRY

The wave survived closing and reopening *The Time Machine*. Clicking the book cover selected it. After checking a fresh screenshot, Codex reopened the book through **Open book** and inspected the full-size graph.

[Watch the short cut](../demo/plot.mp4?raw=1) · [Follow the timeline](timeline.md) · [Read the protocol](../../tests/exuvia/rillo-macos.md)

![The reopened note shows the equation, a zero crossing in the center and smaller peaks at each edge.](evidence/restored.png)

## What ran

This is an abridged report from a live run on December 24, 2026. Host paths, guest identifiers, logs, accessibility dumps and the full desktop recording stay private. All application expectations came from the [Rillo guide](https://github.com/mkuziuk/rillo/blob/v1.12.0/docs/guide.md) and were marked `INFERRED` before testing.

| Detail | Value |
| --- | --- |
| Build | [Rillo 1.12.0](https://github.com/mkuziuk/rillo/releases/tag/v1.12.0), published `Rillo-macOS-arm64.dmg`, no local build |
| Repository | [mkuziuk/rillo at 7bdc97dc62b8](https://github.com/mkuziuk/rillo/commit/7bdc97dc62b88ae263faabfb429c564a608d6a0e), clean |
| SHA-256 | `f64758681580265f2c6b9a98f519a87fd8cc87afc1c132a6277ed744ab8e7972` |
| Guest | macOS 26.5 ARM64 on local Tart, ARM64 application, Peekaboo |
| Recording | Silent H.264, 727 frames, 242.33 seconds. The README shows a cropped, annotated excerpt. |
| Credentials | None. The guest used bundled books and a synthetic equation. |
| Cleanup | `deleted` after 4 minutes 33 seconds |

## Results

| Check | Verdict | Evidence |
| --- | --- | --- |
| Verify and install the release | PASS | The checksum matched. The app launched in a fresh guest. |
| Populate the shelf | PASS | [Zero books](evidence/empty.png) became [ten](evidence/shelf.webp). |
| Create a canvas note on page 4 | PASS | The [preview](evidence/preview.png) and [inserted plot](evidence/inserted.png) showed a damped wave from −6 to 6. |
| Save the note | PASS | A [thumbnail](evidence/saved.png) appeared under Notes. |
| Reopen the book | PASS_WITH_RETRY | After [selection](evidence/selected.webp), one retry through the [book menu](evidence/menu.webp) returned to [Chapter I](evidence/reopened.png). The reason for the initial selection remains unknown. |
| Inspect the note | PASS | The [full-size curve](evidence/restored.png) crossed the origin and diminished toward both edges. |

The check covered reopening a book in the same Rillo process. It did not cover relaunching the app, syncing or opening a personal library.

## Check the pixels yourself

From the Exuvia root, run `python3 docs/example/replay.py` with FFmpeg on your path. This optional [analysis](replay.py) works offline on the published screenshots. The script reads the midpoint of the teal stroke in each column, converts its height to graph units using the labeled grid and compares it with `sin(4*x)*exp(-x^2/8)`. Every column must have a stroke within four screen pixels of the expected height.

| View | Columns with a trace | Median absolute error in y |
| --- | ---: | ---: |
| Before saving | 366 of 366 | 0.0053 |
| After reopening | 527 of 527 | 0.0039 |

The two views use different scales. This measurement supplements the visual check. The same script reproduces the [black page diagnosis](scan.md) from an earlier run.

## Timing and setup

The VM was ready after 22 seconds. The DMG was installed at 48 seconds and Rillo launched at 49 seconds. Diagnostics finished at 4 minutes 27 seconds. The adapter verified deletion six seconds later. These times include screenshot review.

A separate earlier setup attempt stopped before any input to Rillo because Finder retained focus after a guest permission dialog. Exuvia deleted that clone. This run began with a fresh clone and handled the dialog before installation. Its single action retry was the book menu recovery.
