## tools/fuzzrun.py, which runs a fuzzer and writes JUnit XML: each case runs it with a stand-in
## (tests/fakefuzz.py) that prints what a fuzzer prints in one situation, and checks the parsed
## elements and values of the XML, not the text.

import std/[unittest, os, osproc, xmlparser, xmltree, strutils, sequtils]

const root = currentSourcePath().parentDir.parentDir
let work = getTempDir() / ("fuzzrun-" & $getCurrentProcessId())
createDir work

proc runner(kind, target: string; seconds: int; fakeArgs: seq[string]): tuple[code: int, xml: XmlNode] =
  ## Returns the exit code of the runner and the parsed result file.
  let outDir = work / (kind & "-" & fakeArgs[0] & "-" & target)
  removeDir outDir
  createDir outDir
  let junit = outDir / "result.xml"
  var args = @[root / "tools" / "fuzzrun.py", kind, target, $seconds, "--out", outDir,
               "--junit", junit, "--", "python3", root / "tests" / "fakefuzz.py"] & fakeArgs
  let p = startProcess("python3", args = args, options = {poUsePath, poStdErrToStdOut})
  result.code = p.waitForExit()
  p.close()
  result.xml = loadXml(junit)

proc cases(x: XmlNode): seq[XmlNode] = x.findAll("testcase")
proc prop(c: XmlNode; name: string): string =
  for p in c.findAll("property"):
    if p.attr("name") == name: return p.attr("value")

suite "fuzzrun":
  test "a clean libFuzzer run is one passed case with the time the fuzzer ran":
    let r = runner("libfuzz", "t", 60, @["lib-pass"])
    check r.code == 0
    let cs = r.xml.cases
    check cs.len == 1
    check cs[0].attr("name") == "t"
    check cs[0].attr("time") == "60.000"
    check cs[0].prop("executions") == "540000"
    check cs[0].prop("executions_per_second") == "9000"
    check cs[0].prop("corpus_files") == "1"
    check cs[0].findAll("failure").len == 0
    check r.xml.findAll("testsuite")[0].attr("failures") == "0"

  test "a crash is a failed case that names the exit code and the input":
    let r = runner("libfuzz", "t", 60, @["lib-crash"])
    check r.code == 1
    let f = r.xml.cases[0].findAll("failure")
    check f.len == 1
    check "code 77" in f[0].attr("message")
    check "crash-abc" in f[0].attr("message")
    check "heap-buffer-overflow" in f[0].innerText

  test "an input left behind is a failure although the exit code was 0":
    let r = runner("libfuzz", "t", 60, @["lib-hidden-crash"])
    check r.code == 1
    check "oom-abc" in r.xml.cases[0].findAll("failure")[0].attr("message")

  test "a run of no executions is a failure":
    let r = runner("libfuzz", "t", 60, @["lib-none"])
    check r.code == 1
    check "no run" in r.xml.cases[0].findAll("failure")[0].attr("message")

  test "a run shorter than the time asked for is a failure and says how long it ran":
    let r = runner("libfuzz", "t", 60, @["lib-short"])
    check r.code == 1
    check "5 s of the 60 s" in r.xml.cases[0].findAll("failure")[0].attr("message")
    check r.xml.cases[0].attr("time") == "5.000"

  test "output with no statistics is a failure":
    let r = runner("libfuzz", "t", 60, @["lib-silent"])
    check r.code == 1
    check r.xml.cases[0].findAll("failure").len == 1

  test "a mutation run of one target passes with its inputs and seed":
    let r = runner("mutation", "frames", 60, @["mut-pass", "frames"])
    check r.code == 0
    let cs = r.xml.cases
    check cs.len == 1
    check cs[0].attr("name") == "frames"
    check cs[0].prop("executions") == "120000"
    check cs[0].prop("seed") == "7"
    check cs[0].attr("time") == "60.0" or cs[0].attr("time") == "60.000"

  test "a mutation run that stops in one target: that one fails, the ones after it are skipped":
    let r = runner("mutation", "all", 60, @["mut-crash", "frames", "gzip"])
    check r.code == 1
    var byName: seq[(string, XmlNode)]
    for c in r.xml.cases: byName.add (c.attr("name"), c)
    let names = byName.mapIt(it[0])
    check "frames" in names and "gzip" in names
    for (n, c) in byName:
      case n
      of "frames": check c.findAll("failure").len == 0 and c.findAll("skipped").len == 0
      of "gzip":
        check c.findAll("failure").len == 1
        check "current-gzip.bin" in c.findAll("failure")[0].attr("message")
      else: check c.findAll("skipped").len == 1   # the other targets of the corpus did not run

removeDir work
