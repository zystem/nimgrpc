## Writes the results of a test program as JUnit XML, next to the text on the console.
## The runner (`nimble test`, `asan`, `tsan`) compiles every test with `--import:tests/junit`,
## so no test file changes. The directory comes from NIMGRPC_JUNIT_DIR; when it is not set
## (a test run by hand) nothing is written. One file per program: <dir>/<program>.xml.
## The file is closed when the program ends; a program that dies before that leaves an
## open file, which `tools/junitcheck.nim` reports as a failure.

{.used.}

import std/[unittest, os, streams, exitprocs]

let dir = getEnv("NIMGRPC_JUNIT_DIR")
if dir.len > 0:
  createDir dir
  let name = splitFile(getAppFilename()).name
  let formatter = newJUnitOutputFormatter(newFileStream(dir / (name & ".xml"), fmWrite))
  addOutputFormatter defaultConsoleFormatter()   # the console stays what a person reads
  addOutputFormatter formatter
  addExitProc(proc() {.noconv.} = formatter.close())
