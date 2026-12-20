#!/usr/bin/env python3
"""The one entry point of the long fuzzing of nimgrpc (the same contract in every repository).

  python3 -I tools/fuzz.py --seconds N --corpus DIR --crashes DIR --junit FILE [--cache DIR] [--targets a,b]
                           [--work DIR] [-- COMMAND...]

It builds every libFuzzer target (clang, AddressSanitizer, UndefinedBehaviorSanitizer; the targets
are the directories of fuzz/corpus) and divides the N seconds equally among them. For each target:

  DIR/TARGET/        the corpus, kept between runs. When it is empty the seed corpus of the
                     repository (fuzz/corpus/TARGET) is copied in. After the run it is merged
                     (libFuzzer -merge=1) so that it does not grow without end.
  CRASHES/TARGET/    every input that made the target fail. The inputs saved there are replayed
                     before the run: one that still fails fails the target at once.

  CACHE (--cache)    a folder the runner gives, which outlives the run but may be wiped at any time:
                     the Nim packages (NIMBLE_DIR), nghttp2 and zlib built with the sanitizers, and the
                     compiler caches go there and nowhere else (not into the corpus, not into HOME or the
                     checkout). A wiped cache only makes the next run slower. Without --cache the packages
                     go where nimble puts them and the builds into deps/ of the checkout.

The result is one JUnit XML file, a test case for each target, with the properties
seconds_requested, seconds_measured (the time the fuzzer says it ran, not a deadline), execs and
corpus_files. A crash or a saved input that still fails is a failure; a target that did not build or
did not run is an error. Exit 0 only when no target failed and each one measured at least 90 % of
its seconds. The fuzzing needs no network and no secret: what comes before it does (`nimble install -y
--depsOnly` for the Nim packages, and the builds of nghttp2 and zlib, tools/build-nghttp2.sh and
tools/build-zlib-fuzz.sh, which fetch their sources by a version and a checksum); the runner needs the
network for that first part.

After "--" comes the command that is used in place of the built fuzzer (the tests use it): it gets
the libFuzzer arguments and the target in the environment variable FUZZ_TARGET.
Environment: CLANG (default clang, else clang-18), NIMFLAGS (for example -d:nghttp2Prefix=...).
"""

import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ARTIFACTS = ("crash-", "timeout-", "oom-", "leak-")
TAIL_LINES = 40
MIN_SHARE = 0.9
BAD_XML = re.compile("[^\u0009\u000a\u000d -퟿-�\U00010000-\U0010ffff]")
UNITS = re.compile(r"^stat::number_of_executed_units:\s+(\d+)", re.M)
DONE = re.compile(r"^Done (\d+) runs in (\d+) second\(s\)", re.M)
SANITIZERS = "fuzzer-no-link,address,undefined"


def clean(text):
    return BAD_XML.sub("?", text)


def mmap_check():
    """An ASan binary of an old libasan crashes now and then when vm.mmap_rnd_bits is above 28."""
    try:
        bits = int(Path("/proc/sys/vm/mmap_rnd_bits").read_text())
    except OSError as e:
        print(f"fuzz.py: vm.mmap_rnd_bits was not read ({e.strerror})", file=sys.stderr)
        return True
    except ValueError:
        return True
    if bits > 28:
        print(f"fuzz.py: vm.mmap_rnd_bits is {bits}, above 28: an AddressSanitizer binary of an old libasan "
              "crashes at start now and then. The owner of the machine sets it (sysctl vm.mmap_rnd_bits=28).",
              file=sys.stderr)
        return False
    return True


def run(cmd, env=None, log=None, tee=True):
    """Run a command; its output goes to the console and the log as it comes. Returns (code, lines, seconds)."""
    lines = []
    start = time.monotonic()
    out = open(log, "a", encoding="utf-8", errors="replace") if log else None
    try:
        proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace")
        assert proc.stdout is not None
        for line in proc.stdout:
            if tee:
                sys.stdout.write(line)
                sys.stdout.flush()
            if out:
                out.write(line)
                out.flush()
            lines.append(line.rstrip("\n"))
        code = proc.wait()
    finally:
        if out:
            out.close()
    return code, lines, time.monotonic() - start


def targets_of_corpus():
    return sorted(p.name for p in (ROOT / "fuzz" / "corpus").iterdir() if p.is_dir())


def files_of(d):
    return sorted(p for p in d.iterdir() if p.is_file()) if d.is_dir() else []


def new_artifacts(d, before):
    return sorted(p.name for p in files_of(d) if p.name.startswith(ARTIFACTS) and p.name not in before)


class Case:
    def __init__(self, name):
        self.name = name
        self.time = 0.0
        self.props = {}
        self.failure = None  # a message: the target failed
        self.error = None    # a message: the target did not run
        self.output = ""


def prepare_deps(env, log, deps):
    """nghttp2 and zlib with the sanitizers (the coverage then reaches into them), and a plain nghttp2 for the seed maker.
    They go to the folder deps (the cache, or deps/ of the checkout); one that is there already is not built again."""
    steps = [(["nimble", "install", "-y", "--depsOnly"], env)]  # the Nim packages of the library (bearssl_tls), the same in every run
    if not (deps / "nghttp2-fuzz" / "lib" / "libnghttp2.a").is_file():
        steps.append((["tools/build-nghttp2.sh", str(deps / "nghttp2-fuzz")], dict(env, FUZZ="1")))
    if not (deps / "zlib-fuzz" / "lib" / "libz.a").is_file():
        steps.append((["tools/build-zlib-fuzz.sh", str(deps / "zlib-fuzz")], env))
    if "nghttp2Prefix" not in env.get("NIMFLAGS", "") and not (deps / "nghttp2" / "lib" / "libnghttp2.a").is_file():
        steps.append((["tools/build-nghttp2.sh", str(deps / "nghttp2")], env))
    for cmd, e in steps:
        code, _, _ = run(cmd, e, log)
        if code != 0:
            return f"{cmd[0]} failed with code {code}"
    return None


def build(target, work, nimcache, deps, clang, nimflags, env, log):
    """The libFuzzer binary of one target (the flags of tools/libfuzz.sh)."""
    flags = list(nimflags)
    zf = deps / "zlib-fuzz" / "lib" / "libz.a"
    ng = deps / "nghttp2-fuzz"
    if zf.is_file():
        flags += ["-d:zlibStatic", f"-d:zlibLib={zf}"]
    if (ng / "lib" / "libnghttp2.a").is_file():
        flags += [f"-d:nghttp2Prefix={ng}"]
    binary = work / f"fuzz-{target}"
    cmd = ["nim", "c", "-d:useMalloc", "--debugger:native", "--hints:off", "--cc:clang", "--noMain:on",
           f"--clang.exe:{clang}", f"--clang.linkerexe:{clang}", f"-d:fuzzTarget={target}",
           f"--passC:-fsanitize={SANITIZERS} -fno-sanitize=function", "--passL:-fsanitize=fuzzer,address,undefined",
           f"--nimcache:{nimcache / target}", *flags, f"-o:{binary}", "tools/libfuzz.nim"]
    code, lines, _ = run(cmd, env, log)
    return (binary, None) if code == 0 else (None, f"the build failed with code {code}: " + " | ".join(lines[-3:]))


def fuzz_target(target, per, command, env, corpus, crashes, work, seeds_maker, log):
    c = Case(target)
    c.props["seconds_requested"] = str(per)
    corp = corpus / target
    crash = crashes / target
    corp.mkdir(parents=True, exist_ok=True)
    crash.mkdir(parents=True, exist_ok=True)
    if not files_of(corp):
        seed = ROOT / "fuzz" / "corpus" / target
        for f in files_of(seed):
            shutil.copy2(f, corp / f.name)
    seeds = work / f"seeds-{target}"
    seeds.mkdir(parents=True, exist_ok=True)
    if seeds_maker:
        code, _, _ = run([str(seeds_maker), "seeds", target, str(seeds)], env, log)
        if code != 0:
            c.error = f"the seed maker failed with code {code}"
            return c
    env = dict(env, FUZZ_TARGET=target)

    saved = files_of(crash)
    if saved:  # what once failed is replayed first
        code, lines, _ = run([*command, *map(str, saved)], env, log)
        if code != 0:
            c.failure = f"a saved input still fails (exit code {code}): " + ", ".join(p.name for p in saved)
            c.output = "\n".join(lines[-TAIL_LINES:])
            c.props.update(seconds_measured="0", execs="0", corpus_files=str(len(files_of(corp))))
            return c

    before = {p.name for p in files_of(crash)}
    args = [*command, str(corp), str(seeds), str(ROOT / "fuzz" / "corpus" / target), f"-max_total_time={per}",
            "-max_len=65536", "-timeout=10", f"-artifact_prefix={crash}/", "-print_final_stats=1"]
    code, lines, wall = run(args, env, log)
    text = "\n".join(lines)
    units, done = UNITS.search(text), DONE.search(text)
    measured = float(done.group(2)) if done else wall
    execs = int(units.group(1)) if units else (int(done.group(1)) if done else 0)
    c.time = measured
    c.output = "\n".join(lines[-TAIL_LINES:])
    problems = []
    if code != 0:
        problems.append(f"the fuzzer exited with code {code}")
    found = new_artifacts(crash, before)
    if found:
        problems.append("it left " + ", ".join(found))
    if code == 0 and execs == 0:
        problems.append("it reported no run (0 executions)")
    if measured < MIN_SHARE * per:
        problems.append(f"it measured {measured:.0f} s of the {per} s asked for (at least {MIN_SHARE:.0%} needed)")
    if problems:
        c.failure = "; ".join(problems)

    if not c.failure:  # a corpus that did not fail is merged, so that it stays small
        merged = work / f"merged-{target}"
        shutil.rmtree(merged, ignore_errors=True)
        merged.mkdir(parents=True)
        mcode, mlines, _ = run([*command, "-merge=1", str(merged), str(corp)], env, log, tee=False)
        kept = files_of(merged)
        if mcode == 0 and kept:
            names = {p.name for p in kept}
            for f in files_of(corp):
                if f.name not in names:
                    f.unlink()
            for f in kept:
                if not (corp / f.name).exists():
                    shutil.copy2(f, corp / f.name)
        else:
            c.error = f"the merge of the corpus failed with code {mcode}: " + " | ".join(mlines[-3:])
    c.props.update(seconds_measured=f"{measured:.0f}", execs=str(execs), corpus_files=str(len(files_of(corp))))
    return c


def write_junit(path, cases):
    root = ET.Element("testsuites")
    suite = ET.SubElement(root, "testsuite", {
        "name": "fuzz", "tests": str(len(cases)),
        "failures": str(sum(1 for c in cases if c.failure)), "errors": str(sum(1 for c in cases if c.error)),
        "skipped": "0", "time": f"{sum(c.time for c in cases):.3f}",
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime())})
    for c in cases:
        el = ET.SubElement(suite, "testcase", {"classname": "libfuzz", "name": c.name, "time": f"{c.time:.3f}"})
        props = ET.SubElement(el, "properties")
        for k, v in c.props.items():
            ET.SubElement(props, "property", {"name": k, "value": v})
        if c.error:
            ET.SubElement(el, "error", {"message": clean(c.error)}).text = clean(c.output)
        elif c.failure:
            ET.SubElement(el, "failure", {"message": clean(c.failure)}).text = clean(c.output)
    tree = ET.ElementTree(root)
    ET.indent(tree)
    path.parent.mkdir(parents=True, exist_ok=True)
    tree.write(path, encoding="utf-8", xml_declaration=True)
    ET.parse(path)  # what was written is read back: a file that does not parse is a failure here


def main():
    argv = sys.argv[1:]
    command = []
    if "--" in argv:  # what follows is the fuzzer to use, not for argparse
        k = argv.index("--")
        argv, command = argv[:k], argv[k + 1:]
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seconds", type=int, required=True, help="seconds for all the targets together")
    ap.add_argument("--corpus", required=True, help="a folder that outlives the run: DIR/TARGET for each target")
    ap.add_argument("--crashes", required=True, help="where the inputs that made a target fail are written: DIR/TARGET")
    ap.add_argument("--junit", required=True, help="the result file")
    ap.add_argument("--cache", default="", help="a folder that outlives the run but may be wiped: the Nim packages, "
                    "nghttp2 and zlib built with the sanitizers, the compiler caches (default: nimble's own, deps/ of the checkout)")
    ap.add_argument("--targets", default="", help="a comma separated list (default: every directory of fuzz/corpus)")
    ap.add_argument("--work", default="", help="a folder for the builds (default: a temporary one that is removed)")
    args = ap.parse_args(argv)

    known = targets_of_corpus()
    targets = [t for t in args.targets.split(",") if t] or known
    for t in targets:
        if t not in known:
            ap.error(f"unknown target {t}")
    if args.seconds < len(targets):
        ap.error(f"at least one second for each of the {len(targets)} targets")
    if not command and not mmap_check():
        return 2
    per = args.seconds // len(targets)
    corpus, crashes, junit = (Path(p).resolve() for p in (args.corpus, args.crashes, args.junit))
    owns_work = not args.work
    work = Path(tempfile.mkdtemp(prefix="nimgrpc-fuzz-")) if owns_work else Path(args.work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    junit.parent.mkdir(parents=True, exist_ok=True)
    log = junit.with_suffix(".log")
    log.write_text("")
    env = dict(os.environ)
    cache = Path(args.cache).resolve() if args.cache else None
    if cache:
        cache.mkdir(parents=True, exist_ok=True)
        env.setdefault("NIMBLE_DIR", str(cache / "nimble"))  # the packages: nim finds them there as nimble does
    deps = cache / "deps" if cache else ROOT / "deps"
    nimcache = cache / "nimcache" if cache else work / "nimcache"
    cases = []
    try:
        print(f"fuzz.py: {len(targets)} targets, {per} s each ({per * len(targets) / 3600:.2f} h of fuzzing)", flush=True)
        seeds_maker = None
        clang = os.environ.get("CLANG") or shutil.which("clang") or shutil.which("clang-18") or "clang"
        nimflags = shlex.split(env.get("NIMFLAGS", ""))
        if not command:
            problem = prepare_deps(env, log, deps)
            if problem is None:
                if "nghttp2Prefix" not in env.get("NIMFLAGS", ""):
                    plain = deps / "nghttp2"
                    if (plain / "lib" / "libnghttp2.a").is_file():
                        nimflags += [f"-d:nghttp2Prefix={plain}"]
                seeds_maker = work / "fuzzseeds"
                code, lines, _ = run(["nim", "c", "-d:release", "--hints:off", f"--nimcache:{nimcache / 'seeds'}",
                                      *nimflags, f"-o:{seeds_maker}", "tools/fuzz.nim"], env, log)
                if code != 0:
                    problem = "the seed maker did not build: " + " | ".join(lines[-3:])
            if problem:
                for t in targets:
                    c = Case(t)
                    c.props.update(seconds_requested=str(per), seconds_measured="0", execs="0", corpus_files="0")
                    c.error = problem
                    cases.append(c)
                write_junit(junit, cases)
                print(f"fuzz.py: nothing was fuzzed: {problem}", file=sys.stderr)
                return 1
        for t in targets:
            cmd = command
            if not cmd:
                binary, problem = build(t, work, nimcache, deps, clang, nimflags, env, log)
                if problem:
                    c = Case(t)
                    c.props.update(seconds_requested=str(per), seconds_measured="0", execs="0", corpus_files="0")
                    c.error = problem
                    cases.append(c)
                    continue
                cmd = [str(binary)]
            cases.append(fuzz_target(t, per, cmd, env, corpus, crashes, work, seeds_maker, log))
        write_junit(junit, cases)
    finally:
        if owns_work:
            shutil.rmtree(work, ignore_errors=True)

    bad = [c for c in cases if c.failure or c.error]
    for c in bad:
        print(f"fuzz.py: {c.name}: {c.failure or c.error}", file=sys.stderr)
    measured = sum(c.time for c in cases)
    print(f"fuzz.py: {len(cases)} target(s), {len(bad)} not passed, {measured / 3600:.2f} h measured by the fuzzers; {junit}", flush=True)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
