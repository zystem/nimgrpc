#!/usr/bin/env python3
"""Install Nim from the owner's mirror image, not from nim-lang.org.

    python3 -I tools/install_nim.py VERSION [--dest DIR]

VERSION must have a line in tools/nim-images.txt (version and image digest). The image
ghcr.io/zystem/nim-upstream:VERSION@DIGEST is created (docker pulls it), /opt/nim is copied out
of it into DIR/nim-VERSION, the container is removed, and the compiler there must report VERSION.
When GITHUB_PATH is set, DIR/nim-VERSION/bin (nim, nimble) is appended to it for the next steps.
Exit 0 installed; 1 the install failed or the compiler is another version; 2 usage or pin error.
The programs run with argument lists, never through a shell.
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys
import tempfile

IMAGE = "ghcr.io/zystem/nim-upstream"
VERSION_RE = re.compile(r"\d+\.\d+\.\d+")
DIGEST_RE = re.compile(r"sha256:[0-9a-f]{64}")


def read_pins(path: pathlib.Path) -> dict:
    pins = {}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2 or not VERSION_RE.fullmatch(parts[0]) or not DIGEST_RE.fullmatch(parts[1]):
            raise ValueError(f"{path}:{number}: expected 'X.Y.Z sha256:<64 hex>', got {line!r}")
        if parts[0] in pins:
            raise ValueError(f"{path}:{number}: {parts[0]} is pinned twice")
        pins[parts[0]] = parts[1]
    return pins


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("version")
    ap.add_argument("--dest", type=pathlib.Path)
    ap.add_argument("--pins", type=pathlib.Path, default=pathlib.Path(__file__).with_name("nim-images.txt"))
    ap.add_argument("--docker", default="docker", help="the docker program (the tests give a stand-in)")
    args = ap.parse_args()

    if not VERSION_RE.fullmatch(args.version):
        print(f"install_nim: {args.version!r} is not a version X.Y.Z", file=sys.stderr)
        return 2
    try:
        pins = read_pins(args.pins)
    except (OSError, ValueError) as e:
        print(f"install_nim: {e}", file=sys.stderr)
        return 2
    if args.version not in pins:
        print(f"install_nim: no pin for Nim {args.version} in {args.pins}; add its line (version and digest)", file=sys.stderr)
        return 2

    dest = args.dest or pathlib.Path(os.environ.get("RUNNER_TEMP") or tempfile.gettempdir())
    dest.mkdir(parents=True, exist_ok=True)
    target = dest / f"nim-{args.version}"
    if target.exists():
        print(f"install_nim: {target} exists already", file=sys.stderr)
        return 1
    ref = f"{IMAGE}:{args.version}@{pins[args.version]}"

    made = subprocess.run([args.docker, "create", ref], capture_output=True, text=True)
    cid = made.stdout.strip()
    if made.returncode != 0 or not cid:
        print(f"install_nim: docker create {ref} failed: {made.stderr.strip()}", file=sys.stderr)
        return 1
    try:
        copied = subprocess.run([args.docker, "cp", f"{cid}:/opt/nim", str(target)], capture_output=True, text=True)
        if copied.returncode != 0:
            print(f"install_nim: docker cp failed: {copied.stderr.strip()}", file=sys.stderr)
            return 1
    finally:
        subprocess.run([args.docker, "rm", cid], capture_output=True, text=True)

    nim = target / "bin" / "nim"
    got = subprocess.run([str(nim), "--version"], capture_output=True, text=True)
    found = re.search(r"Nim Compiler Version (\d+\.\d+\.\d+)", got.stdout)
    if got.returncode != 0 or not found or found.group(1) != args.version:
        print(f"install_nim: {nim} reports {found.group(1) if found else 'no version'}, wanted {args.version}", file=sys.stderr)
        return 1
    print(f"install_nim: Nim {args.version} in {target} from {ref}")
    path_file = os.environ.get("GITHUB_PATH")
    if path_file:
        with open(path_file, "a") as f:
            f.write(f"{target / 'bin'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
