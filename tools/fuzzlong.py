#!/usr/bin/env python3
"""A long libFuzzer run of every target, for a worker that is not the laptop (Buildbot).

  tools/fuzzlong.py --hours 6 --work /worker/nimgrpc-fuzz [--run NAME] [--targets a,b,c]

The hours are divided equally among the targets; each runs through tools/fuzzrun.py, so each has
its JUnit XML (`junit-libfuzz-TARGET.xml`) and its log in the folder of the run. The corpus of a
target is kept between runs in WORK/corpus/TARGET: it is copied into the run before the target
starts and what the run found is merged back after (an input that made a target fail is not a
part of the corpus: it stays in the folder of the run, with the log). The last 8 runs are kept in
WORK/runs/NAME.

The run goes on after a finding, so that the other targets still get their time. It ends with a
line `FUZZ RESULT: ...` and the exit code is 1 when a target failed, or when the fuzzers measured
less than 90 % of the hours asked for: the hours that did not run are not counted as a pass.
Needs clang (libFuzzer), nim, cmake and zlib: the same as tools/libfuzz.sh.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEEP = 8
HEARTBEAT = 600  # seconds: a line, so that a worker that watches for silence sees the run is alive


def targets_of_corpus():
    corpus = ROOT / "fuzz" / "corpus"
    return sorted(p.name for p in corpus.iterdir() if p.is_dir())


def run(cmd, env=None):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    return subprocess.run(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL).returncode


def merge_back(src, dst):
    """Copy the files of src that dst lacks (libFuzzer names a file by its hash)."""
    if not src.is_dir():
        return 0
    dst.mkdir(parents=True, exist_ok=True)
    added = 0
    for f in src.iterdir():
        if f.is_file() and not (dst / f.name).exists():
            shutil.copy2(f, dst / f.name)
            added += 1
    return added


def heartbeat(stop, what, started):
    while not stop.wait(HEARTBEAT):
        print(f"fuzzlong: {what} is running, {int(time.monotonic() - started)} s", flush=True)


def summarize(out, targets, asked_seconds):
    """Read the XML of the targets with an XML parser: the verdict does not come from the text."""
    measured = 0.0
    failed = []
    rows = []
    for t in targets:
        path = out / f"junit-libfuzz-{t}.xml"
        try:
            root = ET.parse(path).getroot()
        except (OSError, ET.ParseError) as e:
            failed.append(f"{t}: no readable result file ({e})")
            continue
        cases = list(root.iter("testcase"))
        if len(cases) != 1:
            failed.append(f"{t}: {len(cases)} cases in the file, one expected")
            continue
        c = cases[0]
        measured += float(c.get("time", "0"))
        props = {p.get("name"): p.get("value") for p in c.iter("property")}
        rows.append((t, c.get("time"), props.get("executions", "?"), props.get("corpus_files", "?")))
        for k in ("failure", "error", "skipped"):
            el = c.find(k)
            if el is not None:
                failed.append(f"{t}: {k}: {el.get('message', '')}")
    return measured, failed, rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--hours", type=float, required=True)
    ap.add_argument("--work", required=True, help="a folder that stays between runs (the corpus and the last runs)")
    ap.add_argument("--run", default=time.strftime("%Y%m%d-%H%M%S", time.gmtime()), help="the name of this run's folder")
    ap.add_argument("--targets", default="", help="a comma separated list (default: every directory of fuzz/corpus)")
    args = ap.parse_args()
    if not 0.01 <= args.hours <= 12:
        ap.error("hours must be between 0.01 and 12")
    if not re.fullmatch(r"[\w.-]+", args.run):
        ap.error("the run name is letters, digits, '.', '-' and '_'")
    targets = [t for t in args.targets.split(",") if t] or targets_of_corpus()
    known = set(targets_of_corpus())
    for t in targets:
        if t not in known:
            ap.error(f"unknown target {t}")
    work = Path(args.work)
    out = work / "runs" / args.run
    out.mkdir(parents=True, exist_ok=True)
    per = max(1, int(args.hours * 3600 / len(targets)))
    asked = per * len(targets)
    env = dict(os.environ)
    print(f"fuzzlong: {len(targets)} targets, {per} s each, {asked / 3600:.2f} h of fuzzing, the folder {out}", flush=True)

    # nghttp2 and zlib with the sanitizers: the coverage then reaches into them (tools/libfuzz.sh links them)
    if run(["tools/build-nghttp2.sh"], dict(env, FUZZ="1")) != 0 or run(["tools/build-zlib-fuzz.sh"], env) != 0:
        print("FUZZ RESULT: the sanitizer builds of nghttp2 or zlib failed; nothing was fuzzed", flush=True)
        return 1
    # the program that makes the seeds is built plain (tools/libfuzz.sh), with an nghttp2 of its own: there is none at /opt/nghttp2 on a worker
    if run(["tools/build-nghttp2.sh"], env) != 0:
        print("FUZZ RESULT: the plain build of nghttp2 failed; nothing was fuzzed", flush=True)
        return 1
    env["NIMFLAGS"] = (env.get("NIMFLAGS", "") + f" -d:nghttp2Prefix={ROOT}/deps/nghttp2").strip()

    new_inputs = {}
    for t in targets:
        kept = work / "corpus" / t
        run_corpus = out / f"corpus-{t}"
        if kept.is_dir():
            shutil.copytree(kept, run_corpus, dirs_exist_ok=True)
        stop = threading.Event()
        started = time.monotonic()
        beat = threading.Thread(target=heartbeat, args=(stop, f"target {t}", started), daemon=True)
        beat.start()
        code = run(["python3", "-I", "tools/fuzzrun.py", "libfuzz", t, str(per), "--out", str(out)], dict(env, OUT=str(out)))
        stop.set()
        beat.join()
        new_inputs[t] = merge_back(run_corpus, kept)
        print(f"fuzzlong: {t} ended with {code}; {new_inputs[t]} new input(s) kept in the corpus", flush=True)

    measured, failed, rows = summarize(out, targets, per)
    print("fuzzlong: target, seconds the fuzzer ran, executions, files in the corpus")
    for r in rows:
        print("fuzzlong:  ", *r)
    hours = measured / 3600
    if measured < 0.9 * asked:
        failed.append(f"the fuzzers measured {hours:.2f} h of the {asked / 3600:.2f} h asked for")
    print(f"FUZZ RESULT: {len(targets)} targets, {hours:.2f} of {asked / 3600:.2f} hours measured by the fuzzers, "
          f"failed: {failed or 'none'}", flush=True)

    runs = sorted((p for p in (work / "runs").iterdir() if p.is_dir()), key=lambda p: p.stat().st_mtime)
    for old in runs[:-KEEP]:
        shutil.rmtree(old)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
