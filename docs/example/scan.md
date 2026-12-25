# Six text nodes on a black page

The [17-second comparison](../demo/scan.mp4?raw=1) opens with a new foreground recording. It ends with two views from an earlier pre-release investigation. The hidden reader failed in that earlier test.

## December 25 · Published Rillo 1.12.0

**PASS_WITH_RETRY** · In a fresh macOS 26.6.2 ARM64 guest on Tart, Rillo opened the [release PDF](https://github.com/mkuziuk/rillo/blob/v1.12.0/output/pdf/Harbor-Almanac.pdf). Page 3 showed the three orange tide markers. Codex chose **Recognize text** once. The [window capture](evidence/recognized.png) caught recognition in progress. The [desktop capture](evidence/recognized.desktop.webp) showed the completion message.

The first right-click command used an unsupported flag. Peekaboo rejected it before sending input. After checking a fresh observation, Codex retried with `--right`. The selection and toolbar appeared over the passage starting with *Nine gulls*. The page was left unmodified.

![Rillo on the guest desktop with the recognized passage selected and the selection toolbar visible](evidence/selection.desktop.webp)

[App window](evidence/selection.png) · [Foreground protocol](../../tests/exuvia/rillo-scan-macos.md)

The run took 2 minutes 53 seconds. Exuvia verified the 451-frame silent recording, deleted the guest and released the macOS lock. This check covered the foreground reader only.

## December 23 · Pre-release investigation

**FAIL** · In one hidden reader, OCR produced six `.scan-word` elements while every pixel on the PDF canvas was black. Both panels below come from that investigation in a macOS 26.5 ARM64 guest on Tart. Its [generated fixture](https://github.com/mkuziuk/rillo/blob/v1.12.0/tests/fixtures/books.ts) has a different illustration of the same tide markers. Exuvia verified deletion of that guest too.

![The original visible page next to the failed black canvas of the hidden reader](../demo/scan.png)

1. **Foreground.** The third page of *Harbor Almanac* showed [three tide markers](evidence/scan.png). After OCR, [two lines could be selected](evidence/passage.png).
2. **Hidden reader.** A separate diagnostic opened packaged readers concurrently inside the same guest. In sample 30, with accelerated 2D canvas disabled, the page was [initially blank](evidence/blank.png). The canvas lost its drawing context.
3. **After restoration.** A second read 1.5 seconds later found an opaque black canvas. After OCR, the diagnostic found six text nodes and [the page was still black](evidence/black.png).

The hidden windows had no foreground accessibility target. A Playwright probe in the guest captured their screenshots, canvas pixels and DOM counts. This was an application-specific diagnostic. The foreground session worked, and this one sample cannot establish a failure rate for physical Macs or the released app.

## Two ways to inspect it

The guest read a 942 × 1,244 canvas. The table shows the original counts for sample 30. The probe counted a pixel as black if it was opaque and its red, green and blue values summed to less than ten.

| Observation | Transparent pixels | Black pixels | OCR nodes |
| --- | ---: | ---: | ---: |
| First read | 1,171,848 | 0 | Unchecked |
| After `contextlost` and `contextrestored` | 0 | 1,171,848 | Unchecked |
| After recognition | 0 | 1,171,848 | 6 |

Run `python3 docs/example/replay.py` with FFmpeg installed to check the published screenshots independently. It samples a 570 × 760 rectangle inside the page, excluding the borders and toolbars. Every RGB channel in the failed crop is zero. The corresponding rectangle in the foreground window contains color.

The screenshots show the scaled reader view. The DOM count and full-resolution canvas measurements come from the guest probe, so the offline script only verifies the visible difference.
