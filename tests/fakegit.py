#!/usr/bin/env python3
"""A stand-in for git in tests/tanalyzerdeps.nim. It keeps the url and the commit of a folder in the
file `.git` of that folder, makes the files of a package at `checkout`, and records every call in
FAKE_GIT_LOG. FAKE_GIT_FAIL=fetch makes fetch fail; FAKE_GIT_WRONG=1 makes rev-parse say another commit."""
import json
import os
import pathlib
import sys

args = sys.argv[1:]
with pathlib.Path(os.environ["FAKE_GIT_LOG"]).open("a") as f:
    f.write(" ".join(args) + "\n")
if args[0] == "init":
    folder = pathlib.Path(args[-1])
    folder.mkdir(parents=True)
    (folder / ".git").write_text("{}")
    sys.exit(0)
assert args[0] == "-C", args
folder = pathlib.Path(args[1])
state_file = folder / ".git"
state = json.loads(state_file.read_text())
cmd = args[2]
if cmd == "remote":
    state["url"] = args[-1]
elif cmd == "fetch":
    if os.environ.get("FAKE_GIT_FAIL") == "fetch":
        print("fatal: could not read from remote", file=sys.stderr)
        sys.exit(128)
    state["commit"] = args[-1]
elif cmd == "checkout":
    name = state["url"].rsplit("/", 1)[1]
    if name == "nim-bearssl":
        (folder / "bearssl" / "csources").mkdir(parents=True)
        (folder / "bearssl.nimble").write_text('version = "0.3.1.4"\n')
        (folder / "bearssl.nim").write_text("")
        (folder / "bearssl" / "csources" / "x.c").write_text("")
    else:
        (folder / "src").mkdir()
        (folder / "tests").mkdir()
        (folder / "bearssl_tls.nimble").write_text('srcDir        = "src"\n')
        (folder / "src" / "bearssl_tls.nim").write_text("")
        (folder / "tests" / "t.nim").write_text("")
elif cmd == "rev-parse":
    print("0" * 40 if os.environ.get("FAKE_GIT_WRONG") == "1" else state["commit"])
state_file.write_text(json.dumps(state))
