## tools/install_nim.py: each case runs it with the stand-in tests/fakedocker.py and checks the
## exit code, the folders it leaves, the calls the stand-in recorded and the GITHUB_PATH file.

import std/[unittest, os, osproc, strutils, sequtils, streams]

const root = currentSourcePath().parentDir.parentDir
let work = getTempDir() / ("installnim-" & $getCurrentProcessId())
createDir work
var counter = 0

type Run = object
  code: int
  dest, log, ghPath, err: string

proc install(version: string; nimReports: string; pins = ""; failCreate = false): Run =
  inc counter
  let dir = work / ("run" & $counter)
  createDir dir
  result.dest = dir / "dest"
  result.log = dir / "docker.log"
  result.ghPath = dir / "github_path"
  writeFile(result.log, "")
  let pinFile = dir / "pins.txt"
  writeFile(pinFile, if pins.len > 0: pins else:
    "# a comment\n2.2.12 sha256:" & repeat('a', 64) & "\n")
  putEnv("FAKE_DOCKER_LOG", result.log)
  putEnv("FAKE_NIM_VERSION", nimReports)
  putEnv("GITHUB_PATH", result.ghPath)
  if failCreate: putEnv("FAKE_DOCKER_FAIL", "create") else: delEnv("FAKE_DOCKER_FAIL")
  let p = startProcess("python3", args = @["-I", root / "tools" / "install_nim.py", version,
    "--dest", result.dest, "--pins", pinFile, "--docker", root / "tests" / "fakedocker.py"],
    options = {poUsePath, poStdErrToStdOut})
  result.err = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()

suite "tools/install_nim.py":
  test "installs the pinned version, removes the container and gives the bin folder to GITHUB_PATH":
    let r = install("2.2.12", "2.2.12")
    check r.code == 0
    check fileExists(r.dest / "nim-2.2.12" / "bin" / "nim")
    let calls = readFile(r.log).splitLines().filterIt(it.len > 0)
    check calls.len == 3
    check calls[0] == "create ghcr.io/zystem/nim-upstream:2.2.12@sha256:" & repeat('a', 64)
    check calls[1].startsWith("cp fakecid:/opt/nim ")
    check calls[2] == "rm fakecid"
    check readFile(r.ghPath).strip() == r.dest / "nim-2.2.12" / "bin"

  test "a version with no pin is a usage error and docker is not called":
    let r = install("2.9.9", "2.9.9")
    check r.code == 2
    check readFile(r.log).len == 0
    check "no pin for Nim 2.9.9" in r.err

  test "a bad line in the pin file is refused":
    let r = install("2.2.12", "2.2.12", pins = "2.2.12 sha256:abc\n")
    check r.code == 2
    check readFile(r.log).len == 0

  test "a compiler of another version fails, and the container is still removed":
    let r = install("2.2.12", "2.4.0")
    check r.code == 1
    check "reports 2.4.0, wanted 2.2.12" in r.err
    check "rm fakecid" in readFile(r.log)
    check not fileExists(r.ghPath)

  test "a failed docker create fails and copies nothing":
    let r = install("2.2.12", "2.2.12", failCreate = true)
    check r.code == 1
    check not dirExists(r.dest / "nim-2.2.12")
