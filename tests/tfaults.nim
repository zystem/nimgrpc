## The counter of faults that are dropped on purpose (src/nimgrpc/faults.nim): a binary metadata
## value that cannot be decoded is left out and counted; a good one is kept and not counted.

import std/unittest
import ../src/nimgrpc/[wire, faults]

suite "ignored faults":
  test "an undecodable -bin value is dropped and counted":
    let before = ignoredFaults()
    let md = fromWire([("x-trace-bin", "!!!not base64!!!"), ("x-plain", "v")])
    check md.len == 1
    check md[0] == ("x-plain", "v")
    check ignoredFaults() == before + 1

  test "a decodable -bin value is kept and not counted":
    let before = ignoredFaults()
    let md = fromWire([("x-trace-bin", "AQID")])    # bytes 1, 2, 3
    check md.len == 1
    check md[0][1] == "\x01\x02\x03"
    check ignoredFaults() == before

  test "noteIgnoredFault adds one":
    let before = ignoredFaults()
    noteIgnoredFault()
    check ignoredFaults() == before + 1

  test "every kind of bad -bin text is dropped and counted, a good one is kept":
    # Each of these used to reach `decode`, which raises on them (and on Nim 2.2 leaks its buffer).
    for bad in ["!!!!", "AB=D", "AB D", "AB\nD", "A\x00BC", "\xffAAA", "====x"]:
      let before = ignoredFaults()
      check fromWire([("x-bin", bad)]).len == 0
      check ignoredFaults() == before + 1
    check fromWire([("x-bin", "")]).len == 1          # an empty value is an empty value
    check fromWire([("x-bin", "-_-_")]).len == 1      # the URL-safe alphabet is read too
    check fromWire([("x-bin", "AQ")])[0][1] == "\x01"  # without the padding
