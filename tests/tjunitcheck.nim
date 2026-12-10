## tools/junitcheck.nim: the checker that reads the JUnit XML of the test programs. Each
## case writes a result file as the test programs do and checks the parsed findings.

import std/[unittest, os, xmlparser, xmltree, strutils]
import "../tools/junitcheck"

let dir = getTempDir() / ("junitcheck-" & $getCurrentProcessId())
createDir dir

proc put(name, body: string) = writeFile(dir / (name & ".xml"), body)

const head = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n"

suite "junitcheck":
  test "a closed file of passed cases is clean":
    put "good", head & "<testsuite name=\"s\"><testcase name=\"a\" time=\"0.1\"></testcase>" &
      "<testcase name=\"b\" time=\"0.1\"></testcase></testsuite></testsuites>\n"
    let r = checkFile("good", dir / "good.xml")
    check r.cases == 2
    check r.problems.len == 0

  test "a failed case is a problem and names the case and the message":
    put "failed", head & "<testsuite name=\"s\"><testcase name=\"a\" time=\"0.1\">" &
      "<failure message=\"x == 1\"></failure></testcase></testsuite></testsuites>\n"
    let r = checkFile("failed", dir / "failed.xml")
    check r.problems.len == 1
    check r.problems[0] == "s: a: failed: x == 1"

  test "an errored case is a problem":
    put "errored", head & "<testsuite name=\"s\"><testcase name=\"a\" time=\"0.1\">" &
      "<error message=\"boom\">trace</error></testcase></testsuite></testsuites>\n"
    let r = checkFile("errored", dir / "errored.xml")
    check r.problems.len == 1
    check "errored" notin r.problems[0] and "boom" in r.problems[0]

  test "a skipped case is a problem":
    put "skipped", head & "<testsuite name=\"s\"><testcase name=\"a\" time=\"0.1\">" &
      "<skipped /></testcase></testsuite></testsuites>\n"
    let r = checkFile("skipped", dir / "skipped.xml")
    check r.problems.len == 1
    check "skipped" in r.problems[0]

  test "a missing file is a problem":
    let r = checkFile("none", dir / "none.xml")
    check r.cases == 0
    check r.problems.len == 1
    check "no result file" in r.problems[0]

  test "a file that is not closed is a problem, though every case in it passed":
    put "open", head & "<testsuite name=\"s\"><testcase name=\"a\" time=\"0.1\"></testcase>\n"
    let r = checkFile("open", dir / "open.xml")
    check r.problems.len == 1
    check "closed" in r.problems[0] or "well-formed" in r.problems[0]

  test "a file without a test case is a problem":
    put "empty", head & "</testsuites>\n"
    let r = checkFile("empty", dir / "empty.xml")
    check r.problems == @["no test case in the file"]

  test "an empty file is a problem":
    put "blank", ""
    let r = checkFile("blank", dir / "blank.xml")
    check r.problems.len == 1

  test "the report is JUnit: one case per program, a failure for a program with problems":
    let reports = checkAll(dir, ["good", "failed", "none"])
    let xml = parseXml($toJUnit(reports))
    check xml.tag == "testsuites"
    let suite = xml.child("testsuite")
    check suite.attr("tests") == "3"
    check suite.attr("failures") == "2"
    let cases = suite.findAll("testcase")
    check cases.len == 3
    check cases[0].child("failure") == nil
    check cases[1].child("failure") != nil
    check cases[1].child("failure").attr("message") == "s: a: failed: x == 1"
    check "no result file" in cases[2].child("failure").attr("message")

removeDir dir
