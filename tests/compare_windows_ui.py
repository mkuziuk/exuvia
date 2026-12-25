#!/usr/bin/env python3
"""Compare two release controllers on identical, generated Windows UI trees."""

import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import statistics
import tempfile
import time

from compare_workflows import ROOT, checkout
from test_windows_ui import WindowsUiContractTests


def fixture(work, cleanup, name, tree):
    if not (tree / "target/release/exuvia").is_file():
        raise ValueError(f"Missing release build in {tree}")
    case = WindowsUiContractTests()
    cleanup.callback(case.doCleanups)
    case.harness = checkout(work, name, tree)
    case.setUp()
    return case


def window_tree(depth, buttons):
    nodes = [
        dict(name=f"Button {i}", controlType="Button", selector=f"btn-{i}",
             automationId=f"btn-{i}", isEnabled=True, value="Synthetic fixture",
             boundingRectangle=dict(x=i % 60, y=i // 60, width=20, height=20))
        for i in range(buttons)
    ]
    for level in range(depth):
        nodes = [dict(selector=f"container-{level}", name="Panel", children=nodes)]
    return {"windows": [dict(hwnd=42, title="Fixture", elements=nodes)]}


def observe(case, tree, count, name):
    path = rf"C:\Windows\Temp\maclab-fixture-run-{name}.png"
    reply = json.dumps(case.bridge_reply(case.observation(tree, path)))
    start = time.perf_counter_ns()
    proc = case.cli("observe", "--name", name, "--app", "Fixture", reply=reply)
    ms = (time.perf_counter_ns() - start) / 1e6
    case.assertEqual(proc.returncode, 0, proc.stderr)
    summary = json.loads(proc.stdout)
    evidence = Path(summary["accessibility"])
    document = json.loads(evidence.read_bytes())
    case.assertEqual(document["data"]["windows"], tree["windows"])
    case.assertEqual(len(document["data"]["ui_elements"]), count)
    case.assertEqual(len(summary["controls"]) + summary["remaining"], count)
    for key in ("snapshot_id", "screenshot", "accessibility"):
        del summary[key]
    del document["data"]["snapshot_id"]
    # Earlier versions repeat descendants at every level of the flat index.
    # The complete driver tree was compared above, including every child.
    for control in document["data"]["ui_elements"]:
        control["raw"].pop("children", None)
    return ms, evidence.stat().st_size, summary, document


def compare(cases, depth, buttons, samples):
    tree = window_tree(depth, buttons)
    times = [[], []]
    for i in range(samples + 1):
        order = (0, 1) if i % 2 else (1, 0)
        name = f"tree-{depth}-{buttons}-{i}"
        pair = {k: observe(cases[k], tree, depth + buttons, name) for k in order}
        cases[0].assertEqual(pair[0][2:], pair[1][2:])
        if i:  # Exclude one warm-up per controller.
            for k in order:
                times[k].append(pair[k][0])
    old, new = map(statistics.median, times)
    print(f"{depth:5} {buttons:7} {old:8.1f} {new:8.1f} {old / new:7.2f}x"
          f" {pair[0][1]:10} {pair[1][1]:10}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path, help="trusted earlier Rust checkout with a release build")
    parser.add_argument("--samples", type=int, default=10)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("at least one sample is required")
    with tempfile.TemporaryDirectory() as work, ExitStack() as cleanup:
        cases = [fixture(Path(work).resolve(), cleanup, name, tree)
                 for name, tree in (("before", args.baseline.resolve()), ("after", ROOT))]
        print("depth buttons   old ms   new ms  speedup  old bytes  new bytes")
        for depth, count in [(1, 1), (20, 550), (12, 1600), (40, 1200)]:
            compare(cases, depth, count, args.samples)


if __name__ == "__main__":
    main()
