## Faults that are dropped on purpose.
##
## Some work is allowed to fail: a RST_STREAM or a GOAWAY for a connection that is already going
## away, a window credit for a stream that has closed, a header value that cannot be decoded and is
## left out. The fault is not handled and not raised, but it is not lost silently either: the
## place that drops it calls `noteIgnoredFault`, and `ignoredFaults` (also `ServerStats.ignoredFaults`)
## says how many there have been. A count that grows without a cause is a lead to follow.
import std/atomics

var ignoredFaultCount: Atomic[int]

proc noteIgnoredFault*() =
  ## Counts one dropped fault. Safe to call from any thread.
  discard ignoredFaultCount.fetchAdd(1)

proc ignoredFaults*(): int =
  ## How many faults have been dropped on purpose since the process started (one counter for the
  ## whole process, not for one server or one client).
  ignoredFaultCount.load
