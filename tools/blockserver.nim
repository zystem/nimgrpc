## The echo server of the load probe on the blocking adapter, for `tools/soak.sh --blocking`.
## The clients are those of tools/asyncload.nim (`hold`, `churn`).
##
##   blockserver server PORT [tls]
##
## BLOCK_WORKERS is `maxWorkers` (default 1100): a streaming call keeps its worker for as long
## as it is open, so it must be above the number of connections that `hold` keeps.

import std/[os, strutils]
import nimgrpc

const certs = currentSourcePath.parentDir.parentDir / "tests" / "certs"
proc pem(name: string): string = readFile(certs / name)

proc echoStream(ctx: var ServerContext; call: var ServerCall)
    {.nimcall, gcsafe, raises: [CatchableError].} =
  var msg: seq[byte]
  while call.recv(msg):
    call.send(msg)

when isMainModule:
  if paramCount() < 2 or paramStr(1) != "server":
    quit "usage: see the top of tools/blockserver.nim"
  let tls = paramStr(paramCount()) == "tls"
  let t = if tls: tlsServerConfig(pem"server.pem", pem"server.key") else: nil
  let s = newGrpcServer(parseInt(paramStr(2)), tls = t,
                        maxWorkers = parseInt(getEnv("BLOCK_WORKERS", "1100")))
  s.addStreaming("/load.L/Echo", echoStream)
  s.start()
  echo "listening on ", s.port
  while true: sleep(60_000)
