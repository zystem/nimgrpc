#!/usr/bin/env python3
"""A stand-in for a fuzzer, for tests/tfuzzrun.nim: prints what libFuzzer or tools/fuzz.nim
prints in one situation, and exits the way it would. Usage: fakefuzz.py MODE [DIR]"""
import os
import sys
from pathlib import Path

mode = sys.argv[1]
out = Path(os.environ["OUT"])


def libfuzzer(units, seconds, rate="9000"):
    print("INFO: Running with entropic power schedule (0xFF, 100).")
    print(f"Done {units} runs in {seconds} second(s)")
    print(f"stat::number_of_executed_units: {units}")
    print(f"stat::average_exec_per_sec:     {rate}")


if mode == "lib-pass":
    (out / "corpus-t").mkdir(parents=True, exist_ok=True)
    (out / "corpus-t" / "a").write_bytes(b"x")
    libfuzzer(540000, 60)
elif mode == "lib-crash":
    print("==1==ERROR: AddressSanitizer: heap-buffer-overflow")
    (out / "crash-abc").write_bytes(b"x")
    libfuzzer(100, 3)
    sys.exit(77)
elif mode == "lib-hidden-crash":
    # an exit code 0 with an input left behind is still a finding
    (out / "oom-abc").write_bytes(b"x")
    libfuzzer(100, 60)
elif mode == "lib-none":
    libfuzzer(0, 60, "0")
elif mode == "lib-short":
    libfuzzer(1000, 5)
elif mode == "lib-silent":
    print("hello")
elif mode == "mut-pass":
    for t in sys.argv[2:]:
        print(f"running {t}")
        print(f"{t}: 120000 inputs, no finding (seed 7, 60.0 s)")
elif mode == "mut-crash":
    names = sys.argv[2:]
    print(f"running {names[0]}")
    print(f"{names[0]}: 120000 inputs, no finding (seed 7, 60.0 s)")
    print(f"running {names[1]}")
    print("==1==ERROR: AddressSanitizer: stack-overflow")
    (out / f"current-{names[1]}.bin").write_bytes(b"x")
    sys.exit(1)
else:
    sys.exit("unknown mode")
