#!/usr/bin/env python3
"""Recheck the published Rillo screenshots offline with Python and FFmpeg."""
import math
from pathlib import Path
import subprocess
import sys


EVIDENCE = Path(__file__).resolve().parent / "evidence"
WIDTH, HEIGHT = 1280, 875


def screenshot(name):
    # Decode the original window pixels, never the resized README animation.
    data = subprocess.check_output([
        "ffmpeg", "-nostdin", "-v", "error", "-f", "image2pipe", "-c:v", "png",
        "-i", "pipe:0", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
    ], input=(EVIDENCE / f"{name}.png").read_bytes())
    if len(data) != WIDTH * HEIGHT * 3:
        raise ValueError(f"{name} has unexpected dimensions")
    return data


def wave(name, left, right, zero, unit):
    """Measure the center of the teal stroke against the plotted function."""
    data = screenshot(name)
    errors = []
    for col in range(left, right):
        stroke = []
        for row in range(math.floor(zero - unit) - 1, math.ceil(zero + unit) + 1):
            i = 3 * (row * WIDTH + col)
            r, g, b = data[i:i + 3]
            if g - r > 45 and b - r > 32 and b < g < 200:
                stroke.append(row + 0.5)
        if stroke:
            x = 12 * (col + 0.5 - left) / (right - left) - 6
            expected = math.sin(4 * x) * math.exp(-x * x / 8)
            actual = (zero - (stroke[0] + stroke[-1]) / 2) / unit
            errors.append(abs(actual - expected))

    errors.sort()
    median = errors[len(errors) // 2] if errors else math.inf
    print(f"{name:>8}   {len(errors)}/{right-left} columns   median error {median:.4f}")
    # These two axis scales allow for up to four pixels of rasterization error.
    return len(errors) == right - left and max(errors, default=math.inf) * unit <= 4


def black_page(name):
    """Sample inside the page, excluding the reader toolbar and shadow."""
    data = screenshot(name)
    for row in range(60, 820):
        start = 3 * (row * WIDTH + 350)
        if any(data[start:start + 570 * 3]):
            return False
    return True


def main():
    # These bounds come from the grid labels in the two different views.
    inserted = wave("inserted", 472, 838, 456.5, 81)
    restored = wave("restored", 398, 925, 453.5, 117)
    reference, hidden = black_page("scan"), black_page("black")
    print(f"All-black page interior   foreground={reference}   hidden={hidden}")
    if not (inserted and restored and not reference and hidden):
        raise SystemExit("The screenshots do not reproduce the documented results.")
    print("Reproduced both results. The saved plot survived and the hidden scan failed.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Could not read the screenshots with FFmpeg. {error}")
