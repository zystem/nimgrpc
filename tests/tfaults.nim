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
