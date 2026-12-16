## The corpus in fuzz/corpus/ (the seeds of every fuzz target and the inputs that once made one
## fail) runs through its target on every test run, so a finding of the fuzzers stays mended.
## Adding an input: put it in fuzz/corpus/TARGET/ (see docs/fuzzing.md).

import std/[unittest, os, algorithm]
import ../tools/fuzztargets

const corpus = currentSourcePath().parentDir.parentDir / "fuzz" / "corpus"

suite "fuzz corpus":
  test "every target has a directory with inputs":
    for t in allTargets:
      check dirExists(corpus / t)
      var n = 0
      for f in walkDir(corpus / t):
        if f.kind == pcFile: inc n
      check n > 0
  test "no directory is left without a target":
    for d in walkDir(corpus):
      check d.kind == pcDir
      check lastPathPart(d.path) in allTargets
  test "each input runs through its target":
    for t in allTargets:
      var files: seq[string]
      for f in walkDir(corpus / t):
        if f.kind == pcFile: files.add f.path
      files.sort
      for f in files:
        let data = readFile(f)
        runTarget(t, cast[seq[byte]](data))   # an escaping exception fails this test
