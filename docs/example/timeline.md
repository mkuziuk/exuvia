# From an empty library to a saved plot

Selected checkpoints from the [Rillo report](report.md) on December 24, 2026. Times are UTC. Each screenshot opens at the original window size. The full local timeline includes setup, accessibility evidence and diagnostics.

## 15:18:34 · Empty library

**PASS** · Rillo opened with zero books. The published DMG had matched the release checksum.

![The first Rillo window with an empty shelf](evidence/empty.png)

## 15:19:03 · Ten starter books

**PASS** · Adding the starter collection filled two rows. Codex opened *The Time Machine*, selected Notes and created a canvas on page 4.

![The ten starter covers, with The Time Machine first on the second row](evidence/shelf.webp)

## 15:20:15 · Preview the formula

**PASS** · The default sine wave changed to `sin(4*x)*exp(-x^2/8)`. The preview showed a central oscillation with smaller peaks to the left and right.

![The function editor with the damped wave and range from negative six to six](evidence/preview.png)

## 15:20:23 · Insert the curve

**PASS** · The plot appeared on the dotted canvas. Save became available.

![The teal curve on the canvas before saving](evidence/inserted.png)

## 15:20:35 · Save and leave the reader

**PASS** · A thumbnail appeared under page 4. Codex returned to the shelf.

![A thumbnail in the Notes sidebar beside Chapter I](evidence/saved.png)

## 15:21:02 · The cover click selects the book

**BLOCKED** · The click reached the expected Rillo window. The selection border and the toolbar stayed on screen. A fresh capture confirmed the book was still selected.

![The selected cover, checkmark and selection toolbar](evidence/selected.webp)

## 15:21:09 · Inspect the menu

**PASS** · The selected cover’s menu offered **Open book**.

![The book menu with Open book as its first command](evidence/menu.webp)

## 15:21:16 · Reopen through the menu

**PASS_WITH_RETRY** · One retry returned to the same chapter. The thumbnail was still present.

![The reopened book with its page 4 note](evidence/reopened.png)

## 15:21:41 · Read the full-size note

**PASS** · The label, center crossing and decaying peaks were visible. [Replay the measurement](report.md#check-the-pixels-yourself) on the two canvas views.

![The reopened note with a larger version of the saved graph](evidence/restored.png)

## 15:22:10 · Cleanup

**PASS** · Exuvia saved the silent recording, collected diagnostics, stopped the guest, verified its deletion and released the macOS lock.
