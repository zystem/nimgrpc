"""The nimble packages for the nim-analyzer step of CI (.github/workflows/nim-analyzer.yml).

The shared workflow of zystem/ci runs this file with `python3 -I` from the root of the repository
and gives the folder in the environment variable NIM_ANALYZER_DEPS. Each package has to be a folder
of its own there, with its modules at the top of the folder (the analyser gets `--path:<folder>` for
each one).

The packages are the ones the `requires` lines of nimgrpc.nimble pin to a commit
(`https://github.com/OWNER/NAME#<40 hex>`), nothing else: a package that is taken by a version range
(chronos) is not needed by the two programs that are analysed, src/nimgrpc.nim and
src/protoc_gen_nim.nim. Each one is fetched with git at exactly that commit, with its submodules (the
C sources of BearSSL: the compiler looks for the files of its `{.compile.}` lines even when it only
checks), and the fetched commit is compared with the pin. The `srcDir` of the package's own .nimble
file is honoured; `.git` is not copied.

`--list` prints the pins as lines `NAME URL COMMIT` and fetches nothing. NIM_ANALYZER_GIT names the
git program (default `git`); the tests give a stand-in for it.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PIN = re.compile(r'"(https://github\.com/[A-Za-z0-9_.-]+/([A-Za-z0-9_.-]+))#([0-9a-f]{40})"')
SRC_DIR = re.compile(r'^\s*srcDir\s*=\s*"([^"\\]*)"', re.M)


def pins(nimble_text):
    """[(url, repo, commit)] of the requires lines that pin a commit, in file order."""
    return [m.groups() for m in PIN.finditer(nimble_text)]


def git(prog, *args):
    """Runs git with an argument list (no shell). Returns its standard output, stops on a failure."""
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    r = subprocess.run([prog, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    if r.returncode != 0:
        raise SystemExit("analyzer_deps: git %s failed (%d): %s" % (" ".join(args), r.returncode, r.stderr.strip()))
    return r.stdout


def fetch(prog, url, commit, folder):
    """Checks out `commit` of `url` into the empty `folder`, submodules too; the commit must be the one asked for."""
    git(prog, "init", "-q", "--", str(folder))
    git(prog, "-C", str(folder), "remote", "add", "origin", url)
    git(prog, "-C", str(folder), "fetch", "-q", "--depth", "1", "origin", commit)
    git(prog, "-C", str(folder), "checkout", "-q", "--detach", "FETCH_HEAD")
    got = git(prog, "-C", str(folder), "rev-parse", "HEAD").strip()
    if got != commit:
        raise SystemExit("analyzer_deps: %s gave commit %s, not %s" % (url, got, commit))
    git(prog, "-C", str(folder), "submodule", "update", "-q", "--init", "--recursive", "--depth", "1")


def package(top):
    """(name, folder with the modules) of a fetched package: the .nimble file names it, srcDir moves it."""
    nimbles = sorted(top.glob("*.nimble"))
    if len(nimbles) != 1:
        raise SystemExit("analyzer_deps: %d .nimble files in %s, not 1" % (len(nimbles), top.name))
    m = SRC_DIR.search(nimbles[0].read_text(encoding="utf-8"))
    folder = (top / m.group(1)).resolve() if m else top.resolve()
    if top.resolve() != folder and top.resolve() not in folder.parents:
        raise SystemExit("analyzer_deps: srcDir leaves the package: %r" % m.group(1))
    if not folder.is_dir():
        raise SystemExit("analyzer_deps: srcDir %r is not a folder" % m.group(1))
    return nimbles[0].stem, folder


def main(argv):
    found = pins((ROOT / "nimgrpc.nimble").read_text(encoding="utf-8"))
    prog = os.environ.get("NIM_ANALYZER_GIT", "git")
    if argv == ["--list"]:
        for url, repo, commit in found:
            print(repo, url, commit)
        return 0
    if argv:
        raise SystemExit("usage: analyzer_deps.py [--list]")
    dest = os.environ.get("NIM_ANALYZER_DEPS", "")
    if not dest:
        raise SystemExit("analyzer_deps: NIM_ANALYZER_DEPS is not set")
    dest = Path(dest)
    if not found:
        raise SystemExit("analyzer_deps: no pinned package in nimgrpc.nimble")
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="analyzer-deps-") as work:
        for url, repo, commit in found:
            top = Path(work) / repo
            fetch(prog, url, commit, top)
            name, folder = package(top)
            target = dest / name
            if target.exists():
                raise SystemExit("analyzer_deps: two packages are called %r" % name)
            shutil.copytree(folder, target, ignore=shutil.ignore_patterns(".git"))
            print("analyzer_deps: %s (%s at %s) -> %s" % (name, url, commit[:12], target))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
