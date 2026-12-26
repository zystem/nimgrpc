#!/usr/bin/env python3
"""A stand-in for docker in tests/tinstallnim.nim: create prints an id, cp writes /opt/nim with a
nim that reports the version in FAKE_NIM_VERSION, rm records the removal in FAKE_DOCKER_LOG."""
import os
import pathlib
import sys

log = pathlib.Path(os.environ["FAKE_DOCKER_LOG"])
with log.open("a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "create":
    if os.environ.get("FAKE_DOCKER_FAIL") == "create":
        print("no such image", file=sys.stderr)
        sys.exit(1)
    print("fakecid")
elif sys.argv[1] == "cp":
    target = pathlib.Path(sys.argv[3])
    (target / "bin").mkdir(parents=True)
    nim = target / "bin" / "nim"
    nim.write_text("#!/bin/sh\necho 'Nim Compiler Version %s [Linux: amd64]'\n" % os.environ["FAKE_NIM_VERSION"])
    nim.chmod(0o755)
