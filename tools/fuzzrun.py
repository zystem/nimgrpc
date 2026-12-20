#!/usr/bin/env python3
"""Run a fuzzer and write its result as JUnit XML (one file, one test case for each target).

  tools/fuzzrun.py libfuzz   TARGET SECONDS [--out DIR] [--junit FILE] [--log FILE] [-- COMMAND...]
  tools/fuzzrun.py mutation  TARGET SECONDS [--out DIR] [--junit FILE] [--log FILE] [-- COMMAND...]

libfuzz runs tools/libfuzz.sh, mutation builds tools/fuzz.nim under AddressSanitizer and runs it
(TARGET "all" is every target; the long fuzzing is tools/fuzz.py). The
program that is run is the one after "--" when it is given (the tests use that); its output is
read in the same way. The output goes to the console and to the log as it comes.

The exit code is the verdict, and the XML says why. A case fails when the fuzzer exits with a
code other than 0, leaves an input that made it fail (crash-*, timeout-*, oom-*, leak-* in
the output directory), reports no run, or ran for less time than it was asked to. The time of a
case is the time the fuzzer really ran, as the fuzzer itself reports it, and not the wall clock
of a deadline. A target of a mutation run that did not start because an earlier one stopped
the run is a skipped case, which tools/junitcheck.nim also counts as a failure.
"""

import argparse
import os
import random
import re
import shlex
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ARTIFACTS = ("crash-", "timeout-", "oom-", "leak-")
TAIL_LINES = 40
BAD_XML = re.compile("[^\u0009\u000a\u000d -퟿-�\U00010000-\U0010ffff]")

LIB_UNITS = re.compile(r"^stat::number_of_executed_units:\s+(\d+)", re.M)
LIB_RATE = re.compile(r"^stat::average_exec_per_sec:\s+(\d+)", re.M)
LIB_DONE = re.compile(r"^Done (\d+) runs in (\d+) second\(s\)", re.M)
MUT_START = re.compile(r"^running (\w+)$")
MUT_DONE = re.compile(r"^(\w+): (\d+) inputs, no finding \(seed (-?\d+), ([0-9.]+) s\)$")


def build_mutation(out):
    """The mutation fuzzer under AddressSanitizer (what tools/fuzz.sh did); returns its path."""
    binary = os.environ.get("FUZZ_BIN") or str(out / "fuzz-mutation")
    cmd = ["nim", "c", "-d:useMalloc", "--debugger:native", "--hints:off", "--passC:-fsanitize=address",
           "--passL:-fsanitize=address", "--nimcache:nimcache/fuzz", *shlex.split(os.environ.get("NIMFLAGS", "")),
           f"-o:{binary}", "tools/fuzz.nim"]
    if subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL).returncode != 0:
        sys.exit("fuzzrun: the mutation fuzzer did not build")
    return binary


def clean(text):
    return BAD_XML.sub("?", text)


def run(command, env, log_path):
    """Run the command, copy its output to the console and the log as it comes."""
    lines = []
    start = time.monotonic()
    with open(log_path, "w", encoding="utf-8", errors="replace") as log:
        proc = subprocess.Popen(
            command, env=env, cwd=ROOT, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding="utf-8", errors="replace",
        )
        assert proc.stdout is not None
        for line in proc.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            log.write(line)
            log.flush()
            lines.append(line.rstrip("\n"))
        code = proc.wait()
    return code, lines, time.monotonic() - start


def artifacts(out):
    found = []
    if out.is_dir():
        for p in sorted(out.iterdir()):
            if p.is_file() and p.name.startswith(ARTIFACTS):
                found.append(p.name)
    return found


class Case:
    def __init__(self, classname, name):
        self.classname = classname
        self.name = name
        self.time = 0.0
        self.props = {}
        self.failure = None  # a message: the case failed
        self.skipped = None  # a message: the case did not run
        self.output = ""


def libfuzz_case(target, seconds, code, lines, wall, out):
    c = Case("libfuzz", target)
    text = "\n".join(lines)
    units = LIB_UNITS.search(text)
    rate = LIB_RATE.search(text)
    done = LIB_DONE.search(text)
    c.props["requested_seconds"] = str(seconds)
    c.props["exit_code"] = str(code)
    corpus = out / f"corpus-{target}"
    c.props["corpus_files"] = str(sum(1 for p in corpus.iterdir() if p.is_file()) if corpus.is_dir() else 0)
    ran = int(done.group(2)) if done else None
    # the time the fuzzer ran, not the build before it: wall clock only when it said nothing
    c.time = float(ran) if ran is not None else wall
    if units:
        c.props["executions"] = units.group(1)
    elif done:
        c.props["executions"] = done.group(1)
    if rate:
        c.props["executions_per_second"] = rate.group(1)
    c.output = "\n".join(lines[-TAIL_LINES:])
    found = artifacts(out)
    problems = []
    if code != 0:
        problems.append(f"the fuzzer exited with code {code}")
    if found:
        problems.append("it left " + ", ".join(found))
    executed = int(units.group(1)) if units else (int(done.group(1)) if done else 0)
    if code == 0 and executed == 0:
        problems.append("it reported no run (0 executions)")
    if code == 0 and ran is not None and ran + 2 < seconds:
        problems.append(f"it ran {ran} s of the {seconds} s asked for")
    if problems:
        c.failure = "; ".join(problems)
    return [c]


def mutation_cases(target, seconds, code, lines, wall, out, expected):
    started = []
    results = {}
    for line in lines:
        m = MUT_START.match(line)
        if m:
            started.append(m.group(1))
            continue
        m = MUT_DONE.match(line)
        if m:
            results[m.group(1)] = (int(m.group(2)), m.group(3), float(m.group(4)))
    found = artifacts(out)
    current = [f for f in sorted(out.glob("current-*.bin"))] if out.is_dir() else []
    cases = []
    order = list(started)
    for t in expected:
        if t not in order:
            order.append(t)
    stopped = False
    for t in order:
        c = Case("mutation", t)
        c.props["requested_seconds"] = str(seconds)
        if t in results:
            rounds, seed, secs = results[t]
            c.time = secs
            c.props["executions"] = str(rounds)
            c.props["seed"] = seed
            problems = []
            if rounds == 0:
                problems.append("it ran 0 inputs")
            if secs + 2 < seconds:
                problems.append(f"it ran {secs} s of the {seconds} s asked for")
            if problems:
                c.failure = "; ".join(problems)
        elif t in started and not stopped:
            # the last one that started and did not finish is the one that stopped the run
            stopped = True
            c.failure = (f"the run stopped in this target (exit code {code})"
                         + (f"; it left {', '.join(found)}" if found else "")
                         + (f"; the input was {', '.join(p.name for p in current)}" if current else ""))
            c.output = "\n".join(lines[-TAIL_LINES:])
        else:
            c.skipped = "not run: an earlier target stopped the run" if stopped or code != 0 \
                else "not run: the fuzzer did not report it"
        cases.append(c)
    if not cases:
        c = Case("mutation", target)
        c.failure = f"the fuzzer reported no target (exit code {code})"
        c.output = "\n".join(lines[-TAIL_LINES:])
        cases.append(c)
    elif code != 0 and not any(c.failure for c in cases):
        cases[-1].failure = f"the fuzzer exited with code {code}"
        cases[-1].output = "\n".join(lines[-TAIL_LINES:])
    return cases


def write_junit(path, suite_name, cases):
    failures = sum(1 for c in cases if c.failure)
    skipped = sum(1 for c in cases if c.skipped)
    root = ET.Element("testsuites")
    suite = ET.SubElement(root, "testsuite", {
        "name": suite_name, "tests": str(len(cases)), "failures": str(failures),
        "errors": "0", "skipped": str(skipped),
        "time": f"{sum(c.time for c in cases):.3f}",
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()),
    })
    for c in cases:
        el = ET.SubElement(suite, "testcase", {
            "classname": c.classname, "name": c.name, "time": f"{c.time:.3f}"})
        if c.props:
            props = ET.SubElement(el, "properties")
            for k, v in c.props.items():
                ET.SubElement(props, "property", {"name": k, "value": v})
        if c.failure:
            f = ET.SubElement(el, "failure", {"message": clean(c.failure)})
            f.text = clean(c.output)
        elif c.skipped:
            ET.SubElement(el, "skipped", {"message": clean(c.skipped)})
        elif c.output:
            ET.SubElement(el, "system-out").text = clean(c.output)
    tree = ET.ElementTree(root)
    ET.indent(tree)
    path.parent.mkdir(parents=True, exist_ok=True)
    tree.write(path, encoding="utf-8", xml_declaration=True)
    ET.parse(path)  # what was written is read back: a file that does not parse is a failure here


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("kind", choices=["libfuzz", "mutation"])
    ap.add_argument("target")
    ap.add_argument("seconds", type=int)
    ap.add_argument("--out", default=os.environ.get("OUT", "fuzz-out"))
    ap.add_argument("--junit", default=None)
    ap.add_argument("--log", default=None)
    argv = sys.argv[1:]
    command = []
    if "--" in argv:  # what follows is the program to run, not for argparse
        k = argv.index("--")
        argv, command = argv[:k], argv[k + 1:]
    args = ap.parse_args(argv)
    args.command = command
    if args.seconds < 1:
        ap.error("seconds must be at least 1")
    if not re.fullmatch(r"\w+", args.target):
        ap.error("the target is a name")
    out = Path(args.out)
    if not out.is_absolute():
        out = ROOT / out
    junit = Path(args.junit) if args.junit else out / f"junit-{args.kind}-{args.target}.xml"
    log = Path(args.log) if args.log else out / f"{args.kind}-{args.target}.log"
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, OUT=str(out))
    if args.command:
        command = args.command
    elif args.kind == "libfuzz":
        command = [str(ROOT / "tools" / "libfuzz.sh"), args.target, str(args.seconds)]
    else:
        seed = os.environ.get("SEED") or str(random.randrange(2**32))
        command = [build_mutation(out), args.target, str(args.seconds), seed, str(out)]
    code, lines, wall = run(command, env, log)
    if args.kind == "libfuzz":
        cases = libfuzz_case(args.target, args.seconds, code, lines, wall, out)
    else:
        corpus = ROOT / "fuzz" / "corpus"
        every = sorted(p.name for p in corpus.iterdir() if p.is_dir()) if corpus.is_dir() else []
        expected = every if args.target == "all" else [args.target]
        cases = mutation_cases(args.target, args.seconds, code, lines, wall, out, expected)
    write_junit(junit, f"fuzz-{args.kind}-{args.target}", cases)
    bad = [c for c in cases if c.failure or c.skipped]
    for c in bad:
        print(f"fuzzrun: {c.classname} {c.name}: {c.failure or c.skipped}", file=sys.stderr)
    print(f"fuzzrun: {len(cases)} case(s), {len(bad)} not passed; {junit}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
