## tools/analyzer_deps.py: the packages for the nim-analyzer step. Each case runs it with the
## stand-in tests/fakegit.py and checks the exit code, the folders it makes and the calls recorded.

import std/[unittest, os, osproc, strutils, sequtils, streams]

const root = currentSourcePath().parentDir.parentDir
let work = getTempDir() / ("analyzerdeps-" & $getCurrentProcessId())
createDir work
var counter = 0

type Run = object
  code: int
  dest, log, output: string

proc run(args: seq[string] = @[]; fail = ""; wrong = false; noDest = false): Run =
  inc counter
  let dir = work / ("run" & $counter)
  createDir dir
  result.dest = dir / "deps"
  result.log = dir / "git.log"
  writeFile(result.log, "")
  putEnv("FAKE_GIT_LOG", result.log)
  putEnv("NIM_ANALYZER_GIT", root / "tests" / "fakegit.py")
  if noDest: delEnv("NIM_ANALYZER_DEPS") else: putEnv("NIM_ANALYZER_DEPS", result.dest)
  if fail.len > 0: putEnv("FAKE_GIT_FAIL", fail) else: delEnv("FAKE_GIT_FAIL")
  if wrong: putEnv("FAKE_GIT_WRONG", "1") else: delEnv("FAKE_GIT_WRONG")
  let p = startProcess("python3", args = @["-I", root / "tools" / "analyzer_deps.py"] & args,
    options = {poUsePath, poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()

suite "tools/analyzer_deps.py":
  test "--list names the commits that nimgrpc.nimble pins and fetches nothing":
    let r = run(@["--list"])
    check r.code == 0
    check readFile(r.log).len == 0
    let wanted = readFile(root / "nimgrpc.nimble").splitLines().filterIt("github.com/zystem/" in it and '#' in it)
    check wanted.len == 2
    let lines = r.output.splitLines().filterIt(it.len > 0)
    check lines.len == 2
    for line in lines:
      let commit = line.split(' ')[2]
      check commit.len == 40
      check wanted.anyIt(commit in it)

  test "each package is a folder of its own, srcDir is honoured, .git and the other folders stay out":
    let r = run()
    check r.code == 0
    check fileExists(r.dest / "bearssl" / "bearssl.nim")
    check fileExists(r.dest / "bearssl" / "bearssl" / "csources" / "x.c")   # the submodule is there
    check fileExists(r.dest / "bearssl_tls" / "bearssl_tls.nim")            # srcDir = "src"
    check not dirExists(r.dest / "bearssl_tls" / "tests")
    check not fileExists(r.dest / "bearssl" / ".git")
    let calls = readFile(r.log).splitLines().filterIt(it.len > 0)
    check calls.anyIt(it.startsWith("-C ") and " fetch -q --depth 1 origin " in it)
    check calls.anyIt(" submodule update -q --init --recursive --depth 1" in it)

  test "a commit that git does not give is refused":
    let r = run(wrong = true)
    check r.code != 0
    check "gave commit" in r.output
    check not dirExists(r.dest / "bearssl")

  test "a failed fetch fails and leaves no package":
    let r = run(fail = "fetch")
    check r.code != 0
    check "could not read from remote" in r.output
    check not dirExists(r.dest / "bearssl_tls")

  test "without NIM_ANALYZER_DEPS it stops":
    let r = run(noDest = true)
    check r.code != 0
    check "NIM_ANALYZER_DEPS is not set" in r.output
