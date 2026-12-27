#!/usr/bin/env python3
"""Compatibility entry point for bin/exuvia executor status."""
import sys

sys.dont_write_bytecode = True
from run import forward

if __name__ == '__main__':
    forward('status')
