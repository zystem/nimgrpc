## tools/fuzz.py, the one entry point of the long fuzzing: each case runs it with a stand-in for
## the libFuzzer binary (tests/fakelibfuzzer.py) that does what one does in one situation, and
## checks the folders it leaves and the parsed elements and values of the JUnit XML, not the text.

import std/[unittest, os, osproc, xmlparser, xmltree, strutils, sequtils]

const root = currentSourcePath().parentDir.parentDir
let work = getTempDir() / ("fuzzpy-" & $getCurrentProcessId())
createDir work
var counter = 0

type Run = object
  code: int
  xml: XmlNode
  corpus, crashes: string

proc fuzz(mode: string; seconds: int; targets = "frames,gzip"; before: proc (corpus, crashes: string) = nil;
          cache = ""): Run =
  inc counter
  let dir = work / ("run" & $counter)
  result.corpus = dir / "corpus"
  result.crashes = dir / "crashes"
  createDir dir
  createDir result.corpus
  createDir result.crashes
  if before != nil: before(result.corpus, result.crashes)
  let junit = dir / "result.xml"
  var args = @[root / "tools" / "fuzz.py", "--seconds", $seconds, "--corpus", result.corpus,
               "--crashes", result.crashes, "--junit", junit, "--targets", targets, "--work", dir / "work"]
  if cache.len > 0: args.add @["--cache", cache]
  args.add @["--", "python3", root / "tests" / "fakelibfuzzer.py", mode]
  let p = startProcess("python3", args = @["-I"] & args, options = {poUsePath, poStdErrToStdOut})
  result.code = p.waitForExit()
  p.close()
  if fileExists(junit): result.xml = loadXml(junit)

proc cases(x: XmlNode): seq[XmlNode] = x.findAll("testcase")
proc prop(c: XmlNode; name: string): string =
  for p in c.findAll("property"):
    if p.attr("name") == name: return p.attr("value")
proc caseOf(r: Run; name: string): XmlNode =
  for c in r.xml.cases:
    if c.attr("name") == name: return c
  raise newException(ValueError, "no case " & name)

suite "fuzz.py":
  test "a clean run is one passed case for each target, with the properties of the contract":
    let r = fuzz("pass", 20)
    check r.code == 0
    check r.xml.cases.len == 2
    for t in ["frames", "gzip"]:
      let c = r.caseOf t
      check c.prop("seconds_requested") == "10"
      check c.prop("seconds_measured") == "10"
      check c.prop("execs") == "540000"
      check c.attr("time") == "10.000"
      check c.findAll("failure").len == 0 and c.findAll("error").len == 0
    check r.xml.findAll("testsuite")[0].attr("failures") == "0"
    check r.xml.findAll("testsuite")[0].attr("errors") == "0"

  test "an empty corpus gets the seed corpus of the repository, and what the run found is kept":
    let r = fuzz("pass", 20)
    let seeds = toSeq(walkFiles(root / "fuzz" / "corpus" / "frames" / "*")).len
    check seeds > 0
    check fileExists(r.corpus / "frames" / "found-by-the-run")
    check toSeq(walkFiles(r.corpus / "frames" / "*")).len == seeds + 1
    check r.caseOf("frames").prop("corpus_files") == $(seeds + 1)

  test "the corpus is merged after the run, so that it does not grow without end":
    let r = fuzz("merge-shrink", 20, "frames", proc (corpus, crashes: string) =
      createDir corpus / "frames"
      for n in ["a", "b", "c"]: writeFile(corpus / "frames" / n, n))
    check r.code == 0
    check toSeq(walkFiles(r.corpus / "frames" / "*")).len == 1
    check r.caseOf("frames").prop("corpus_files") == "1"

  test "a corpus that exists is not seeded again":
    let r = fuzz("pass", 10, "frames", proc (corpus, crashes: string) =
      createDir corpus / "frames"
      writeFile(corpus / "frames" / "mine", "mine"))
    check r.code == 0
    check toSeq(walkFiles(r.corpus / "frames" / "*")).len == 2   # mine and found-by-the-run

  test "a crash is a failed case, and the input is written to the folder of crashes":
    let r = fuzz("crash", 20, "frames")
    check r.code == 1
    let f = r.caseOf("frames").findAll("failure")
    check f.len == 1
    check "code 77" in f[0].attr("message")
    check "crash-abc" in f[0].attr("message")
    check "heap-buffer-overflow" in f[0].innerText
    check fileExists(r.crashes / "frames" / "crash-abc")

  test "an input left behind is a failure although the exit code was 0":
    let r = fuzz("hidden-crash", 20, "frames")
    check r.code == 1
    check "oom-abc" in r.caseOf("frames").findAll("failure")[0].attr("message")

  test "a saved input that still fails fails the target before the run":
    let r = fuzz("replay-fail", 20, "frames", proc (corpus, crashes: string) =
      createDir crashes / "frames"
      writeFile(crashes / "frames" / "crash-old", "x"))
    check r.code == 1
    let c = r.caseOf "frames"
    check "still fails" in c.findAll("failure")[0].attr("message")
    check "crash-old" in c.findAll("failure")[0].attr("message")
    check c.prop("execs") == "0"

  test "a saved input that no longer fails is replayed and the run goes on":
    let r = fuzz("pass", 20, "frames", proc (corpus, crashes: string) =
      createDir crashes / "frames"
      writeFile(crashes / "frames" / "crash-fixed", "x"))
    check r.code == 0
    check fileExists(r.crashes / "frames" / "crash-fixed")

  test "less than 90 percent of the time asked for is a failure, and the time is the fuzzer's own":
    let r = fuzz("short", 40, "frames")
    check r.code == 1
    let c = r.caseOf "frames"
    check c.prop("seconds_measured") == "10"
    check "measured 10 s of the 40 s" in c.findAll("failure")[0].attr("message")

  test "a run of no executions is a failure":
    let r = fuzz("none", 20, "frames")
    check r.code == 1
    check "no run" in r.caseOf("frames").findAll("failure")[0].attr("message")

  test "output with no statistics is a failure":
    let r = fuzz("silent", 20, "frames")
    check r.code == 1
    check r.caseOf("frames").findAll("failure").len == 1

  test "a merge that fails is an error of the target (it did not finish), not a pass":
    let r = fuzz("merge-fail", 20, "frames")
    check r.code == 1
    check r.caseOf("frames").findAll("error").len == 1
    check r.xml.findAll("testsuite")[0].attr("errors") == "1"

  test "the cache folder is made, and the corpus is not written into it":
    let cache = work / "the-cache"
    let r = fuzz("pass", 20, "frames", nil, cache)
    check r.code == 0
    check dirExists(cache)
    check toSeq(walkDirRec(cache)).len == 0          # the stand-in builds nothing, so nothing is cached
    check fileExists(r.corpus / "frames" / "found-by-the-run")

  test "an unknown target and too few seconds are refused before anything runs":
    check fuzz("pass", 20, "nosuchtarget").code == 2
    check fuzz("pass", 1, "frames,gzip").code == 2

removeDir work
