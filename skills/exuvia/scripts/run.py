#!/usr/bin/env python3
"""Compatibility entry point for bin/exuvia executor launch."""
import os
from pathlib import Path
import sys


def forward(action):
    skill = Path(__file__).resolve().parents[1]
    if skill == (Path.home() / '.agents/skills').resolve() / 'exuvia':
        harness = Path.home() / 'Projects/exuvia'
    else:
        harness = skill.parent.parent
    cli = harness / 'bin/exuvia'
    if action == 'launch' and not cli.is_file():
        # A standalone copy may have only the explicitly selected checkout.
        import argparse
        parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
        parser.add_argument('--harness', type=Path)
        args, _ = parser.parse_known_args()
        if args.harness:
            cli = args.harness.expanduser() / 'bin/exuvia'
    try:
        os.execv(cli, [str(cli), 'executor', action, *sys.argv[1:]])
    except OSError as error:
        print(f'BLOCKED: cannot run {cli}: {error.strerror}', file=sys.stderr)
        sys.exit(2)


if __name__ == '__main__':
    forward('launch')
