"""Compare two trusted controller checkouts with identical VM-free fixtures."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PROFILES = ("macos", "linux", "windows", "linux-x64", "windows-x64")
STAGES = ("create", "start", "observe", "timeline", "finish", "total", "report")


def artifact_inputs(directory, env):
    """Hash trusted benchmark inputs once, outside the measured commands."""
    for profile in PROFILES:
        family = profile.split("-")[0]
        extension = {"macos": "dmg", "linux": "deb", "windows": "exe"}[family]
        path = directory / f"{profile}.{extension}"
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"expected a regular benchmark artifact at {path}")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        key = profile.replace("-", "_")
        env[f"BENCH_FILE_{key}"] = str(path)
        env[f"BENCH_SHA_{key}"] = digest.hexdigest()


def checkout(work, name, tree):
    # The controllers keep their own helpers and pins. Both see precisely
    # the same fixture programs, version stub, input files and workflow.
    path = work / name
    path.mkdir()
    for part in ("bin", "config", "libexec", "skills"):
        if (tree / part).is_dir():
            shutil.copytree(tree / part, path / part, symlinks=True,
                            ignore=shutil.ignore_patterns("state-dir.local", "__pycache__"))
    controller = tree / "target/release/exuvia"
    if controller.is_file():
        (path / "target/release").mkdir(parents=True)
        shutil.copy2(controller, path / "target/release/exuvia")
    (path / "tests").mkdir()
    (path / "tests/mocks").symlink_to(ROOT / "tests/mocks")
    shutil.copy2(tree / "tests/platform_test_helpers.zsh", path / "tests")
    return path


def sample(tree, env, count=False, retry_ssh=False):
    command = ["/bin/zsh", str(ROOT / "tests/benchmark_workflow.zsh"), "--include-x64"]
    if count:
        command.append("--count-jq")
    if retry_ssh:
        command.append("--retry-ssh")
    command.append(str(tree))
    data = subprocess.check_output(command, env=env, text=True)
    rows = list(csv.DictReader(data.splitlines(), delimiter="\t"))
    if [(row["platform"], row["stage"]) for row in rows] != [
            (platform, stage) for platform in PROFILES for stage in STAGES]:
        raise ValueError(f"{tree.name} did not complete all benchmark stages")
    return rows


def fixtures(work, baseline):
    (work / "home").mkdir()
    (work / "bin").mkdir()
    (work / "bin/codex").symlink_to(ROOT / "tests/mocks/codex")
    env = {"HOME": str(work / "home"), "PATH": f"{work}/bin:{os.environ['PATH']}",
           "LANG": "en_US.UTF-8", "PYTHONDONTWRITEBYTECODE": "1"}
    trees = [checkout(work, "before", baseline), checkout(work, "after", ROOT)]
    return trees, env


def check_migration(trees, env):
    baseline, current = trees
    for stage in ("create", "start", "timeline"):
        profiles = subprocess.check_output(
            ["/bin/zsh", ROOT / "tests/benchmark_workflow.zsh", "--include-x64",
             "--migrate-after", stage, baseline, current], env=env, text=True,
        ).splitlines()
        if tuple(profiles) != PROFILES:
            raise ValueError(f"Incomplete migration after {stage}: {profiles}")
        print(f"PASS shell → Rust after {stage} on {len(profiles)} profiles, including repeat cleanup",
              flush=True)


def compare(trees, env, samples, retry_ssh=False):
    # Instrumented runs count controller jq processes and warm the cache.
    # No counter, Git checkout or compilation is inside a timed interval.
    counts = {tree.name: sample(tree, env, count=True) for tree in trees}
    if retry_ssh:
        # Compare each controller with its own immediate-readiness control.
        # Only the failed SSH probe may add work, once in start and its total.
        for tree in trees:
            retries = sample(tree, env, count=True, retry_ssh=True)
            for row, control in zip(retries, counts[tree.name]):
                expected = control.copy()
                if row["stage"] in ("start", "total"):
                    expected["ssh"] = str(int(control["ssh"]) + 1)
                if row != expected:
                    raise ValueError(f"Unexpected retry counts in {tree.name}: {row} vs {expected}")
            counts[tree.name] = retries
    results = {tree.name: [] for tree in trees}
    for index in range(samples):
        print(f"Measuring pair {index + 1}/{samples}", file=sys.stderr)
        for tree in trees:
            trial = sample(tree, env, retry_ssh=retry_ssh)
            for row, expected in zip(trial, counts[tree.name]):
                if any(row[key] != expected[key] for key in ("ssh", "scp")):
                    raise ValueError(f"Unstable transport counts in {tree.name}: {row}")
            results[tree.name].append(trial)
        trees.reverse()

    for i, row in enumerate(counts["before"]):
        result = {"platform": row["platform"], "stage": row["stage"]}
        if retry_ssh:
            result["scenario"] = "first-ssh-probe-fails"
        elif "BENCH_FILE_macos" in env:
            result["scenario"] = "supplied-artifacts"
            result["sha256"] = env["BENCH_SHA_" + row["platform"].replace("-", "_")]
        for name, trials in results.items():
            times = [float(trial[i]["ms"]) for trial in trials]
            q1, median, q3 = statistics.quantiles(times, n=4, method="inclusive")
            result[name] = {key: int(float(counts[name][i][key])) for key in ("jq", "ssh", "scp")}
            result[name].update(median_ms=median, p25_ms=q1, p75_ms=q3, samples_ms=times)
        result["speedup"] = result["before"]["median_ms"] / result["after"]["median_ms"]
        yield result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path, help="trusted, runnable previous checkout")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--samples", type=int, default=12, help="timed pairs, alternating order")
    mode.add_argument("--migration", action="store_true", help="check one-way recovery of shell runs")
    scenario = parser.add_mutually_exclusive_group()
    scenario.add_argument("--retry-ssh", action="store_true",
                          help="fail only the first SSH readiness probe on every profile")
    scenario.add_argument("--artifacts", type=Path, help="directory of trusted DMG, DEB and EXE benchmark inputs")
    parser.add_argument("--json", action="store_true", help="include all timings in milliseconds")
    args = parser.parse_args()
    if args.migration and (args.json or args.retry_ssh or args.artifacts):
        parser.error("--json, --artifacts and --retry-ssh require timed samples")
    if args.samples < 2:
        parser.error("quartiles require at least two samples")
    for tree in (args.baseline, ROOT):
        if not (tree / "bin/exuvia").is_file():
            parser.error(f"not an Exuvia checkout: {tree}")
    with tempfile.TemporaryDirectory(prefix="exuvia-compare-") as directory:
        trees, env = fixtures(Path(directory).resolve(), args.baseline.resolve())
        if args.artifacts:
            try:
                artifact_inputs(args.artifacts.resolve(), env)
            except (OSError, ValueError) as error:
                parser.error(str(error))
        if args.migration:
            check_migration(trees, env)
            return
        rows = list(compare(trees, env, args.samples, retry_ssh=args.retry_ssh))
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if args.retry_ssh:
        print("First SSH readiness probe fails once per guest")
    elif args.artifacts:
        print("Supplied files, simulated guests and applications")
    print("profile      stage       old ms    new ms  speedup   jq old/new  ssh old/new  scp old/new")
    for row in rows:
        a, b = row["before"], row["after"]
        counts = "  ".join(f"{a[key]:>6}/{b[key]:<4}" for key in ("jq", "ssh", "scp"))
        print(f"{row['platform']:12} {row['stage']:9} {a['median_ms']:8.1f} {b['median_ms']:9.1f}"
              f" {row['speedup']:7.2f}x {counts}")


if __name__ == "__main__":
    main()
