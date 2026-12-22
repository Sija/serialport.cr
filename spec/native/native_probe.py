"""Compile a focused C regression probe against the supplied native source."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def read_source(filename="serialport.c"):
    if len(sys.argv) != 2:
        raise SystemExit(f"Usage: {sys.argv[0]} <libserialport source directory>")
    return (Path(sys.argv[1]) / filename).read_text(encoding="utf-8")


def extract(source, start, end=None):
    """Include the opening marker, stopping before the following end marker."""
    first = source.find(start)
    if first < 0:
        raise ValueError(f"Native source missing start marker {start!r}")
    if end is None:
        return source[first:]
    last = source.find(end, first + len(start))
    if last < 0:
        raise ValueError(f"Native source missing end marker {end!r} after {start!r}")
    return source[first:last]


def run_probe(probe):
    with tempfile.TemporaryDirectory() as directory:
        binary = Path(directory) / "probe"
        subprocess.run(
            [os.environ.get("CC", "cc"), "-std=c99", "-x", "c", "-", "-o", str(binary)],
            input=probe, text=True, check=True,
        )
        subprocess.run([str(binary)], check=True, timeout=10)
