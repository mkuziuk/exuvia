# From an empty library to a saved plot

The [Rillo test](report.md) ran on December 25, 2026. These nine checkpoints show the whole macOS guest desktop. Each **App window** link opens the matching window capture. Times are UTC.

## 08:55:30 · Empty library

**PASS** · Rillo opened with zero books. Two macOS notices covered part of the upper-right toolbar. The **Add books** button was visible in the center.

![The guest desktop with Rillo’s empty shelf, two notifications and the Dock](evidence/empty.desktop.webp)

[App window](evidence/empty.png)

## 08:56:00 · Ten starter books

**PASS** · The app window showed a count of ten while the shelf was still painting. The desktop capture a moment later showed two rows of covers. Codex opened *The Time Machine*, chose Notes and created a canvas on page 4.

![Ten starter covers, with The Time Machine first on the second row](evidence/shelf.desktop.webp)

[App window](evidence/shelf.webp)

## 08:57:43 · Preview the formula

**PASS** · The default sine wave changed to `sin(4*x)*exp(-x^2/8)`. The preview showed a central oscillation with smaller peaks toward each edge.

![The function editor with a damped wave over the range from negative six to six](evidence/preview.desktop.webp)

[App window](evidence/preview.png)

## 08:57:56 · Insert the curve

**PASS** · The blue wave appeared on the dotted canvas. Save became available.

![The new curve and equation on the page note](evidence/inserted.desktop.webp)

[App window](evidence/inserted.png)

## 08:58:09 · Save the note

**PASS** · A graph thumbnail appeared under page 4. Codex returned to the library.

![The Notes sidebar with a graph thumbnail beside Chapter I](evidence/saved.desktop.webp)

[App window](evidence/saved.png)

## 08:58:38 · Select the same book

**PASS** · The cover of *The Time Machine* showed a checkmark. The selection toolbar and the cover menu button were visible.

![The selected cover, checkmark and selection toolbar](evidence/selected.desktop.webp)

[App window](evidence/selected.webp)

## 08:58:56 · Inspect the menu

**PASS** · The selected cover’s menu offered **Open book**.

![The book menu with Open book as its first command](evidence/menu.desktop.webp)

[App window](evidence/menu.webp)

## 08:59:11 · Reopen the book

**PASS** · The book returned to Chapter I. The Notes tab still showed the page 4 thumbnail.

![The reopened book with its saved page 4 note](evidence/reopened.desktop.webp)

[App window](evidence/reopened.png)

## 08:59:25 · Read the full-size note

**PASS** · The equation, center crossing and decaying peaks were visible. [Replay the pixel check](report.md#check-the-pixels-yourself).

![The reopened note with the full blue curve visible on the guest desktop](evidence/restored.desktop.webp)

[App window](evidence/restored.png)

## 08:59:43 · Cleanup

**PASS** · Exuvia saved the silent recording, collected diagnostics, stopped the guest, verified its deletion and released the macOS lock.
