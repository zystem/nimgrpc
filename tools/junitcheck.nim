## Reads the JUnit XML files that the test programs wrote (tests/junit.nim) and decides.
## The exit code of a test program says whether it failed; this reads the files as well,
## because a program that leaves early ends with 0 and leaves a file that is not closed.
## Findings, per test program: no file, a file that is not well-formed XML or not closed,
## a file with no test case, a failed or errored case, a skipped case (a test is never
## switched off). The findings go to the console and, with --junit FILE, to a JUnit file
## of their own: one test case per program.
##   junitcheck [--junit FILE] DIR PROGRAM...      (PROGRAM = name of a test program)

import std/[os, xmlparser, xmltree, strutils]

type Report* = object
  program*: string
  cases*: int          ## test cases found in the file
  problems*: seq[string]

proc checkFile*(program, path: string): Report =
  result = Report(program: program)
  if not fileExists(path):
    result.problems.add "no result file " & path & " (the program ended before it wrote one)"
    return
  var errors: seq[string]
  var root: XmlNode
  try:
    root = loadXml(path, errors)
  except CatchableError as e:
    result.problems.add "not well-formed XML: " & e.msg
    return
  if errors.len > 0 or root == nil:
    result.problems.add "not well-formed or not closed: " &
      (if errors.len > 0: errors[0] else: "empty file")
    return
  if root.tag != "testsuites":
    result.problems.add "the root element is <" & root.tag & ">, not <testsuites>"
    return
  for suite in root.findAll("testsuite"):
    for tc in suite.findAll("testcase"):
      inc result.cases
      let name = suite.attr("name") & ": " & tc.attr("name")
      for child in tc:
        if child.kind != xnElement: continue
        case child.tag
        of "failure", "error":
          result.problems.add name & ": failed: " & child.attr("message")
        of "skipped":
          result.problems.add name & ": skipped (a test is never switched off)"
        else: discard
  # a test case outside a suite (the formatter writes suites only when the program has them)
  for tc in root:
    if tc.kind == xnElement and tc.tag == "testcase": inc result.cases
  if result.cases == 0 and result.problems.len == 0:
    result.problems.add "no test case in the file"

proc checkAll*(dir: string, programs: openArray[string]): seq[Report] =
  for p in programs:
    result.add checkFile(p, dir / (p & ".xml"))

proc toJUnit*(reports: seq[Report]): XmlNode =
  ## One test case per test program; a program with problems has a <failure>.
  let suite = newElement("testsuite")
  var failures = 0
  for r in reports:
    let tc = newElement("testcase")
    tc.attrs = {"name": r.program & " has a closed result file and no failed or skipped case",
                "classname": "junitcheck"}.toXmlAttributes
    if r.problems.len > 0:
      inc failures
      let f = newElement("failure")
      f.attrs = {"message": r.problems[0]}.toXmlAttributes
      f.add newText(r.problems.join("\n"))
      tc.add f
    suite.add tc
  suite.attrs = {"name": "junitcheck", "tests": $reports.len, "failures": $failures}.toXmlAttributes
  result = newElement("testsuites")
  result.add suite

proc main() =
  var args = commandLineParams()
  var junitFile = ""
  if args.len >= 2 and args[0] == "--junit":
    junitFile = args[1]
    args = args[2 .. ^1]
  if args.len < 2:
    quit "usage: junitcheck [--junit FILE] DIR PROGRAM...", 2
  let reports = checkAll(args[0], args[1 .. ^1])
  var bad = 0
  var total = 0
  for r in reports:
    total += r.cases
    for p in r.problems:
      echo "junitcheck: ", r.program, ": ", p
      inc bad
  if junitFile.len > 0:
    writeFile(junitFile, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" & $toJUnit(reports) & "\n")
  if bad > 0:
    quit "junitcheck: " & $bad & " problem(s) in " & $reports.len & " program(s)", 1
  echo "junitcheck: ", reports.len, " programs, ", total, " test cases, all in closed files, none failed or skipped"

when isMainModule:
  main()
