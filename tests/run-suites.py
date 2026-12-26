"""Run independent VM-free suites with private homes and grouped output."""

from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def run(suite):
    runner = {".py": sys.executable, ".zsh": "/bin/zsh"}[Path(suite).suffix]
    with tempfile.TemporaryDirectory(dir=os.environ["HOME"]) as home:
        start = time.monotonic()
        result = subprocess.run(
            [runner, f"tests/{suite}"], env={**os.environ, "HOME": home},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        return result, time.monotonic() - start


def main(suites):
    failed = []
    with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1)) as pool:
        pending = {pool.submit(run, suite): suite for suite in suites}
        for task in as_completed(pending):
            suite = pending[task]
            result, elapsed = task.result()
            print(f"tests/{suite} ({elapsed:.1f}s, exit {result.returncode})", flush=True)
            sys.stdout.buffer.write(result.stdout)
            sys.stdout.buffer.flush()
            if result.returncode:
                failed.append(suite)
    if failed:
        sys.exit("Failed host suites: " + ", ".join(failed))


if __name__ == "__main__":
    main(sys.argv[1:])
