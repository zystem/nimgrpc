## The parsers the fuzzers feed and the seeds they start from, shared by tools/fuzz.nim (a
## mutation fuzzer) and tools/libfuzz.nim (a coverage-guided one, libFuzzer).

import std/[algorithm, os, strutils]
import nimgrpc/[wire, status, protobuf]
import nimgrpc/compress/gzip
import nimgrpc/h2/session
import nimgrpc/tls/tls
import ../tests/gen/[codec_pb, legacy_pb, wkt_use_pb]

const protoDir = currentSourcePath.parentDir.parentDir / "tests" / "proto"
const certDir = currentSourcePath.parentDir.parentDir / "tests" / "certs"

proc bytesOf(s: string): seq[byte] = @(s.toOpenArrayByte(0, s.high))

# ------------------------------------------------------------------ targets

proc tFrames*(d: seq[byte]) =
  ## Frames fed in chunks of varying size, as they arrive.
  var m: MsgBuf
  var payload: seq[byte]
  var compressed: bool
  var i = 0
  try:
    while i < d.len:
      let k = min(d.len - i, 1 + int(d[i]) mod 64 * 7)
      var chunk = d[i ..< i + k]
      i += k
      m.feed(chunk)
      while m.take(4096, payload, compressed): discard
  except GrpcError: discard

proc tGzip*(d: seq[byte]) =
  try: discard gzipDecompress(d, 1 shl 20)
  except GrpcError: discard

proc cycle[T](d: seq[byte]) =
  ## Decode, encode, decode again, encode again: what the library wrote it can read, and it
  ## writes the same bytes the second time. Bytes that do not decode are only an error to skip.
  ## A map is a Table and protobuf does not fix the order of its entries, so they may come in
  ## another order the second time: then the two encodings must still be the same length and
  ## hold the same bytes (an entry only moves). Values are not compared with `==`: NaN is
  ## not equal to itself.
  var m: T
  try: m = T.decode(d)
  except ProtobufError: return
  let first = m.encode
  let second = T.decode(first).encode      # a ProtobufError here is a finding
  if first != second:
    doAssert first.len == second.len, $T & ": encode, decode, encode gave another length"
    doAssert sorted(first) == sorted(second), $T & ": encode, decode, encode gave other bytes"

proc tEverything*(d: seq[byte]) = cycle[Everything](d)

proc tLegacy*(d: seq[byte]) = cycle[Legacy](d)

proc tWkt*(d: seq[byte]) = cycle[Event](d)

proc tTimeout*(d: seq[byte]) =
  ## The grpc-timeout header value: the parser never raises, and a value it accepts survives
  ## encodeTimeout (at most 8 digits and a unit, never shorter, rounded up by less than a minute, and cut to the longest the header holds).
  var v = newString(d.len)
  if d.len > 0: copyMem(v[0].addr, d[0].unsafeAddr, d.len)
  let ms = parseTimeout(v)
  doAssert ms >= -1
  if ms >= 0:
    let e = encodeTimeout(ms)
    doAssert e.len >= 2 and e.len <= 9, "encodeTimeout is longer than 8 digits and a unit"
    let back = parseTimeout(e)
    # 99999999M, about 190 years, is the most the header can hold: a longer time is cut to it
    const longest = 99_999_999 * 60_000
    doAssert back >= min(ms, longest) and (ms > longest or back - ms < 60_000),
      "encodeTimeout changed the time"

proc tStatusMsg*(d: seq[byte]) =
  ## The grpc-message value: decoding is lenient and never raises, and what encodeStatusMessage
  ## wrote decodeStatusMessage gives back, whatever the bytes were.
  var v = newString(d.len)
  if d.len > 0: copyMem(v[0].addr, d[0].unsafeAddr, d.len)
  discard decodeStatusMessage(v)
  doAssert decodeStatusMessage(encodeStatusMessage(v)) == v

var splitAt* = 0   ## set by the driver: where the h2 input is cut into two reads

proc tH2Server*(d: seq[byte]) =
  let s = newServerSession()
  try:
    let cut = if d.len == 0: 0 else: splitAt mod (d.len + 1)
    s.recv(d[0 ..< cut])
    discard s.takeEvents()
    discard s.takeOutput()
    s.recv(d[cut .. ^1])
    for ev in s.takeEvents():
      if ev.kind == evHeaders:
        discard s.takeOutput()
    discard s.takeOutput()
  except H2Error: discard

proc tH2Client*(d: seq[byte]) =
  ## What a server may send to a client with one call open: the bytes arrive in two reads, the
  ## client credits what it reads (manual flow control) and answers what it must.
  let s = newClientSession(manualFlow = true, maxHeaderListBytes = 2048)
  try:
    let id = s.submitRequest(@[(":method", "POST"), (":scheme", "http"),
                               (":authority", "fuzz"), (":path", "/f.F/Call"),
                               ("content-type", "application/grpc"), ("te", "trailers")])
    s.sendData(id, @[0'u8, 0, 0, 0, 1, 7], endStream = false)
    discard s.takeOutput()
    let cut = if d.len == 0: 0 else: splitAt mod (d.len + 1)
    for part in [d[0 ..< cut], d[cut .. ^1]]:
      s.recv(part)
      for ev in s.takeEvents():
        if ev.kind == evData and ev.data.len > 0:
          s.consume(ev.streamId, ev.data.len)
          s.consumeConnection(ev.data.len)
      discard s.takeOutput()
  except H2Error: discard

# ---- TLS records: the first byte of an input picks the configuration (odd: mutual TLS)

proc pem(name: string): string = readFile(certDir / name)

var tlsConfs: array[4, TlsConfig]   ## server, mutual server, client, mutual client

proc tlsConf(i: int): TlsConfig =
  if tlsConfs[i].isNil:
    tlsConfs[i] =
      case i
      of 0: tlsServerConfig(pem"server.pem", pem"server.key")
      of 1: tlsServerConfig(pem"server.pem", pem"server.key", clientCaPem = pem"ca.pem")
      of 2: tlsClientConfig(pem"ca.pem")
      else: tlsClientConfig(pem"ca.pem", pem"client.pem", pem"client.key")
  tlsConfs[i]

proc feedAll(t: TlsConn; data: openArray[byte]) =
  var off = 0
  while off < data.len:
    let n = t.pushRecords(data.toOpenArray(off, data.high))
    if n == 0: break
    off += n

proc tlsRun(t: TlsConn; d: seq[byte]) =
  ## Bytes from the peer in two reads; what the connection would send back is taken each time,
  ## and, once the handshake is through, a message goes out and the peer is checked.
  let body = if d.len > 1: d[1 .. ^1] else: @[]
  let cut = if body.len == 0: 0 else: splitAt mod (body.len + 1)
  var plain: seq[byte]
  try:
    discard t.pullRecords()
    for part in [body[0 ..< cut], body[cut .. ^1]]:
      t.feedAll(part)
      t.pullApp(plain)
      discard t.pullRecords()
    if t.handshakeDone:
      t.checkPeer()
      discard t.pushApp(@[1'u8, 2, 3])
      t.flush()
      discard t.pullRecords()
    discard t.errorMessage()
  except TlsError: discard
  t.close()

proc tTlsServer*(d: seq[byte]) =
  ## What a client may send to a server of this library.
  if d.len == 0: return
  tlsRun(newServerTls(tlsConf(int(d[0] and 1)), grpcAlpn), d)

proc tTlsClient*(d: seq[byte]) =
  ## What a server may send to a client of this library.
  if d.len == 0: return
  tlsRun(newClientTls(tlsConf(2 + int(d[0] and 1)), "localhost", grpcAlpn), d)

const allTargets* = ["frames", "gzip", "everything", "legacy", "wkt", "timeout", "statusmsg",
                      "h2server", "h2client", "tlsserver", "tlsclient"]

proc runTarget*(target: string; d: seq[byte]) =
  ## One input of the corpus (fuzz/corpus/TARGET/) through its target, the way tools/libfuzz.nim
  ## feeds it: the h2 and tls targets read the first two bytes as the place where their input is
  ## cut into two reads. A finding is an exception that escapes, or a failed assertion.
  case target
  of "frames": tFrames(d)
  of "gzip": tGzip(d)
  of "everything": tEverything(d)
  of "legacy": tLegacy(d)
  of "wkt": tWkt(d)
  of "timeout": tTimeout(d)
  of "statusmsg": tStatusMsg(d)
  of "h2server", "h2client", "tlsserver", "tlsclient":
    let need = if target.startsWith("tls"): 3 else: 2
    if d.len >= need:
      splitAt = d[0].int shl 8 or d[1].int
      case target
      of "h2server": tH2Server(d[2 .. ^1])
      of "h2client": tH2Client(d[2 .. ^1])
      of "tlsserver": tTlsServer(d[2 .. ^1])
      else: tTlsClient(d[2 .. ^1])
  else: quit "unknown target " & target

# ------------------------------------------------------------------- seeds

proc framed(msg: seq[byte]; flag = 0'u8): seq[byte] =
  result = @[flag, byte(msg.len shr 24), byte(msg.len shr 16), byte(msg.len shr 8), byte(msg.len)]
  result.add msg

proc h2ClientBytes(): seq[seq[byte]] =
  ## What real clients send: preface, SETTINGS, a request, a body, a reset.
  let c = newClientSession()
  let id = c.submitRequest(@[(":method", "POST"), (":scheme", "http"),
                             (":authority", "fuzz"), (":path", "/f.F/Call"),
                             ("content-type", "application/grpc"), ("te", "trailers")])
  c.sendData(id, framed(@[1'u8, 2, 3, 4]), endStream = false)
  var first = c.takeOutput()
  result.add first
  c.sendData(id, framed(bytesOf("more")), endStream = true)
  var second = c.takeOutput()
  result.add first & second
  c.resetStream(id)
  result.add first & second & c.takeOutput()
  result.add c.takeOutput()

proc h2ServerBytes(): seq[seq[byte]] =
  ## What real servers send: SETTINGS, response headers, a message, trailers, a reset, a GOAWAY.
  let c = newClientSession()
  let cid = c.submitRequest(@[(":method", "POST"), (":scheme", "http"),
                              (":authority", "fuzz"), (":path", "/f.F/Call"),
                              ("content-type", "application/grpc"), ("te", "trailers")])
  c.sendData(cid, framed(@[1'u8, 2, 3, 4]), endStream = true)
  let srv = newServerSession()
  srv.recv(c.takeOutput())
  var id = 0'i32
  for ev in srv.takeEvents():
    if ev.kind == evHeaders: id = ev.streamId
  var all = srv.takeOutput()              # SETTINGS and its ACK
  result.add all
  srv.submitResponse(id, @[(":status", "200"), ("content-type", "application/grpc")])
  srv.sendData(id, framed(bytesOf("reply")))
  all.add srv.takeOutput()
  result.add all
  srv.sendTrailers(id, @[("grpc-status", "0"), ("grpc-message", "ok")])
  all.add srv.takeOutput()
  result.add all
  srv.goAway()
  result.add all & srv.takeOutput()
  let r = newServerSession()               # a trailers-only answer, then a reset
  r.recv(c.takeOutput())
  r.ping()
  result.add r.takeOutput()

proc tlsFlights(mutual: bool): tuple[toServer, toClient: seq[byte]] =
  ## The two directions of a real handshake and one message, as the bytes cross the network.
  let c = newClientTls(tlsConf(2 + int(mutual)), "localhost", grpcAlpn)
  let s = newServerTls(tlsConf(int(mutual)), grpcAlpn)
  for _ in 0 ..< 50:
    let b = c.pullRecords()
    result.toServer.add b
    s.feedAll b
    let a = s.pullRecords()
    result.toClient.add a
    c.feedAll a
    if c.handshakeDone and s.handshakeDone: break
  discard c.pushApp(bytesOf("hello"))
  c.flush()
  let m = c.pullRecords()
  result.toServer.add m
  s.feedAll m
  discard s.pushApp(bytesOf("world"))
  s.flush()
  result.toClient.add s.pullRecords()

proc nestedGroups(n: int): seq[byte] =
  ## n nested unknown groups (field 1000), closed: the shape of a stack-depth attack.
  for i in 0 ..< n: result.add [0xC3'u8, 0x3E]
  for i in 0 ..< n: result.add [0xC4'u8, 0x3E]

proc seedsFor*(target: string): seq[seq[byte]] =
  let every = bytesOf(readFile(protoDir / "everything.bin"))
  case target
  of "frames":
    result = @[framed(every), framed(every, 1) & framed(@[]), framed(@[1'u8]) & framed(@[2'u8, 3])]
  of "gzip":
    result = @[gzipCompress(every), gzipCompress(newSeq[byte](5000)), gzipCompress(@[])]
  of "everything": result = @[every, @[], nestedGroups(99), nestedGroups(101)]
  of "legacy": result = @[bytesOf(readFile(protoDir / "legacy.bin")), @[]]
  of "wkt": result = @[bytesOf(readFile(protoDir / "wkt.bin")), @[]]
  of "timeout":
    for v in ["10S", "1500m", "99999999H", "99999999M", "0n", "1u", "7M", "12345678S", "1", "S", "1x", "12345678901"]:
      result.add bytesOf(v)
  of "statusmsg":
    for v in ["", "plain", "50%25 done", "%E2%9C%93 caf%C3%A9", "%", "%4", "%zz", "a%0Ab",
              encodeStatusMessage("tab\there, 100% \xff\x00 \"q\"")]:
      result.add bytesOf(v)
  of "h2server": result = h2ClientBytes()
  of "h2client": result = h2ServerBytes()
  of "tlsserver", "tlsclient":
    for mutual in [false, true]:
      let f = tlsFlights(mutual)
      let one = if target == "tlsserver": f.toServer else: f.toClient
      result.add @[byte(mutual)] & one
      result.add @[byte(mutual)] & one[0 ..< one.len div 2]
  else: quit "unknown target " & target

