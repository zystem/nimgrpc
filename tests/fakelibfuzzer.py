#!/usr/bin/env python3
"""A stand-in for a libFuzzer binary, for tests/tfuzzpy.nim: does what one does in one situation.
Usage: fakelibfuzzer.py MODE [libFuzzer arguments]. It tells the three jobs of tools/fuzz.py apart
the way libFuzzer does: -merge=1 DEST SRC... merges, -max_total_time=N DIR... fuzzes, and plain
file arguments are replayed once."""
import shutil
import sys
from pathlib import Path

mode = sys.argv[1]
flags = [a for a in sys.argv[2:] if a.startswith("-")]
pos = [a for a in sys.argv[2:] if not a.startswith("-")]


def flag(name, default=None):
    for f in flags:
        if f.startswith(name + "="):
            return f.split("=", 1)[1]
    return default


def libfuzzer(units, seconds):
    print("INFO: Running with entropic power schedule (0xFF, 100).")
    print(f"Done {units} runs in {seconds} second(s)")
    print(f"stat::number_of_executed_units: {units}")


if flag("-merge"):
    if mode == "merge-fail":
        print("merge: no")
        sys.exit(1)
    dest = Path(pos[0])
    sources = sorted(p for d in pos[1:] for p in Path(d).iterdir() if p.is_file())
    if mode == "merge-shrink":
        sources = sources[:1]
    for p in sources:
        shutil.copy2(p, dest / p.name)
    sys.exit(0)

if flag("-max_total_time") is None:  # a replay of saved inputs
    for p in pos:
        if Path(p).name.startswith("crash-") and mode == "replay-fail":
            print("==1==ERROR: AddressSanitizer: heap-buffer-overflow")
            sys.exit(77)
    sys.exit(0)

seconds = int(flag("-max_total_time"))
prefix = flag("-artifact_prefix", "")
corpus = Path(pos[0])
corpus.mkdir(parents=True, exist_ok=True)
if mode == "crash":
    print("==1==ERROR: AddressSanitizer: heap-buffer-overflow")
    (Path(prefix + "crash-abc")).write_bytes(b"x")
    libfuzzer(100, 1)
    sys.exit(77)
if mode == "hidden-crash":  # exit code 0 and an input left behind: still a finding
    (Path(prefix + "oom-abc")).write_bytes(b"x")
    libfuzzer(100, seconds)
elif mode == "none":
    libfuzzer(0, seconds)
elif mode == "short":
    libfuzzer(1000, max(1, seconds // 4))
elif mode == "silent":
    print("hello")
else:
    (corpus / "found-by-the-run").write_bytes(b"new")
    libfuzzer(540000, seconds)
