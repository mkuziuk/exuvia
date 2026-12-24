# Six text nodes on a black page

**FAIL** · In one offscreen reader, OCR produced six `.scan-word` elements while every pixel on the PDF canvas was black. Exuvia kept the evidence and verified that the guest was deleted.

[Watch the comparison](../demo/scan.mp4?raw=1) · [See the fixture generator](https://github.com/mkuziuk/rillo/blob/v1.12.0/tests/fixtures/books.ts)

![A split view of the illustrated page and the failed black canvas](../demo/scan.png)

## What the reader showed

This investigation ran on December 23, 2026 in a macOS 26.5 ARM64 guest on Tart. It used a pre-release build of Rillo. The [plot test](report.md) ran separately against the published 1.12.0 release.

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
