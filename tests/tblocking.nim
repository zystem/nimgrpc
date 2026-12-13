## Blocking client and server over loopback TCP.

import std/[unittest, strutils, typedthreads, os, times, monotimes, net, posix]
import nimgrpc/h2/blocking

proc toBytes(s: string): seq[byte] = @(s.toOpenArrayByte(0, s.high))
proc toStr(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0: copyMem(result[0].addr, b[0].unsafeAddr, b.len)

proc header(hs: seq[Header]; name: string): string =
  for (k, v) in hs:
    if k == name: return v

proc echoHandler(req: Request; ud: pointer): Reply {.nimcall, gcsafe, raises: [].} =
  ## Echoes the body back, upper-cased, with the path in a trailer.
  var path = ""
  for (k, v) in req.headers:
    if k == ":path": path = v
  if path == "/slow": sleep(300)
  result.headers = @[(":status", "200"), ("content-type", "application/grpc")]
  result.body = req.body
  for b in result.body.mitems:
    if b >= 'a'.byte and b <= 'z'.byte: b -= 32
  result.trailers = @[("grpc-status", "0"), ("x-path", path)]

proc reqHeaders(port: Port; path: string): seq[Header] =
  @[(":method", "POST"), (":scheme", "http"),
    (":authority", "127.0.0.1:" & $port.int), (":path", path),
    ("content-type", "application/grpc"), ("te", "trailers")]

suite "blocking h2 over tcp":
  var srv: Server
  setup:
    srv = newServer(echoHandler)
    srv.start()
  teardown:
    srv.stop()

  test "one request":
    let c = dial("127.0.0.1", srv.port)
    let r = c.request(reqHeaders(srv.port, "/a.B/C"), "ping".toBytes)
    check r.headers.header(":status") == "200"
    check r.body.toStr == "PING"
    check r.trailers.header("grpc-status") == "0"
    check r.trailers.header("x-path") == "/a.B/C"
    c.close()

  test "bodies far larger than the windows, both ways":
    let c = dial("127.0.0.1", srv.port)
    let big = 'q'.repeat(3_000_000)
    let r = c.request(reqHeaders(srv.port, "/big"), big.toBytes)
    check r.body.len == big.len
    check r.body.toStr == 'Q'.repeat(3_000_000)
    c.close()

  test "many requests from several threads share one connection":
    let c = dial("127.0.0.1", srv.port)
    type Arg = tuple[c: ptr Conn; port: Port; id: int; ok: ptr int]
    proc worker(a: Arg) {.thread.} =
      for i in 0 ..< 50:
        let msg = "t" & $a.id & "m" & $i
        let r = a.c[].request(reqHeaders(a.port, "/w"), msg.toBytes)
        if r.body.toStr == msg.toUpperAscii: inc a.ok[]
    var ths: array[8, Thread[Arg]]
    var oks: array[8, int]
    for i in 0 ..< ths.len:
      createThread(ths[i], worker, (c.addr, srv.port, i, oks[i].addr))
    joinThreads(ths)
    var total = 0
    for k in oks: total += k
    check total == 8 * 50
    c.close()

  test "many connections open and close":
    for i in 0 ..< 200:
      let c = dial("127.0.0.1", srv.port)
      let r = c.request(reqHeaders(srv.port, "/x"), "a".toBytes)
      check r.body.toStr == "A"
      c.close()

  test "request after the server is gone fails cleanly":
    let c = dial("127.0.0.1", srv.port)
    discard c.request(reqHeaders(srv.port, "/x"), "a".toBytes)
    srv.stop()
    srv = newServer(echoHandler)   # teardown stops this one
    srv.start()
    expect H2Error:
      discard c.request(reqHeaders(srv.port, "/x"), "a".toBytes)
    c.close()

  test "a deadline is waited for in full: timed waits and deadlines count on the same clock":
    let c = dial("127.0.0.1", srv.port)
    let t0 = getMonoTime()
    expect H2Timeout:
      discard c.request(reqHeaders(srv.port, "/slow"), "a".toBytes, timeoutMs = 120)
    let ms = (getMonoTime() - t0).inMilliseconds
    check ms >= 100          # a wait on another clock than the deadline returns at once
    check ms < 280           # and it does not run on until the reply (the handler takes 300 ms)
    c.close()

  test "deadline resets the stream and the connection stays usable":
    let c = dial("127.0.0.1", srv.port)
    let t0 = epochTime()
    expect H2Timeout:
      discard c.request(reqHeaders(srv.port, "/slow"), "a".toBytes, timeoutMs = 50)
    check epochTime() - t0 < 0.25
    let r = c.request(reqHeaders(srv.port, "/x"), "b".toBytes, timeoutMs = 2000)
    check r.body.toStr == "B"
    c.close()

  test "a slow handler does not block other streams on the connection":
    let c = dial("127.0.0.1", srv.port)
    type Arg = tuple[c: ptr Conn; port: Port]
    proc slow(a: Arg) {.thread.} =
      discard a.c[].request(reqHeaders(a.port, "/slow"), "s".toBytes)
    var th: Thread[Arg]
    createThread(th, slow, (c.addr, srv.port))
    sleep(20)
    let t0 = epochTime()
    let r = c.request(reqHeaders(srv.port, "/fast"), "f".toBytes)
    check r.body.toStr == "F"
    check epochTime() - t0 < 0.2
    joinThread(th)
    c.close()

proc deafOrEcho(st: var ServerStream; ud: pointer) {.nimcall, gcsafe, raises: [].} =
  ## "/deaf" never reads its body; anything else is echoed.
  try:
    if st.headers.header(":path") == "/deaf":
      discard st.waitClosed(5000)
      return
    let req = st.readRequest()
    st.respond(Reply(headers: @[(":status", "200")], body: req.body,
                     trailers: @[("grpc-status", "0")]))
  except CatchableError: discard

suite "flow control of the blocking adapter":
  test "a stream nobody reads holds one window; the other streams of the connection go on":
    let s = newStreamServer(deafOrEcho, nil)
    s.start()
    let c = dial("127.0.0.1", s.port)
    type Arg = tuple[c: ptr Conn; port: Port; timedOut: ptr bool]
    proc flood(a: Arg) {.thread.} =
      var st = a.c[].openStream(reqHeaders(a.port, "/deaf"), timeoutMs = 1500)
      try: st.send(newSeq[byte](8_000_000))      # eight windows: must stop after one
      except H2Timeout: a.timedOut[] = true
      except CatchableError: discard
      st.release()
    var timedOut = false
    var th: Thread[Arg]
    createThread(th, flood, (c.addr, s.port, timedOut.addr))
    sleep(300)                                   # the deaf stream is full by now
    let t0 = epochTime()
    let r = c.request(reqHeaders(s.port, "/echo"), newSeq[byte](3_000_000), timeoutMs = 5000)
    check r.body.len == 3_000_000
    check epochTime() - t0 < 1.0
    joinThread(th)
    check timedOut
    c.close()
    s.stop()

suite "a peer that resets the connection":
  test "is reported as the peer closing it, not as a read error":
    # The server reads the client's first bytes and closes with a reset (not a FIN), so the
    # client, which is waiting for the server's settings, gets ECONNRESET from `recv`.
    var listener = newSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(0), "127.0.0.1")
    listener.listen()
    let port = listener.getLocalAddr()[1]
    proc resetter(l: ptr Socket) {.thread.} =
      try:
        var peer: Socket
        l[].accept(peer)
        var buf: array[64, byte]
        discard peer.recv(buf[0].addr, buf.len)
        var lg = TLinger(l_onoff: 1, l_linger: 0)
        discard setsockopt(peer.getFd, SOL_SOCKET, SO_LINGER, lg.addr, SockLen(sizeof lg))
        peer.close()
      except CatchableError: discard
    var th: Thread[ptr Socket]
    createThread(th, resetter, listener.addr)
    let c = dial("127.0.0.1", port)
    var msg = "no error"
    try:
      discard c.request(reqHeaders(port, "/a.B/C"), "ping".toBytes, timeoutMs = 5000)
    except CatchableError as e:
      msg = e.msg
    joinThread(th)
    checkpoint msg
    check "connection closed by peer" in msg
    c.close()
    listener.close()

  test "a client that writes into the reset says the same, however the race goes":
    # The reader and the writer can each meet the reset first; a write that fails with
    # ECONNRESET or EPIPE must say what a read does. A body of 60 KB makes the client write for
    # a while after the server has gone.
    for round in 0 ..< 100:
      var listener = newSocket()
      listener.setSockOpt(OptReuseAddr, true)
      listener.bindAddr(Port(0), "127.0.0.1")
      listener.listen()
      let port = listener.getLocalAddr()[1]
      proc resetter(l: ptr Socket) {.thread.} =
        try:
          var peer: Socket
          l[].accept(peer)
          var buf: array[64, byte]
          discard peer.recv(buf[0].addr, buf.len)
          var lg = TLinger(l_onoff: 1, l_linger: 0)
          discard setsockopt(peer.getFd, SOL_SOCKET, SO_LINGER, lg.addr, SockLen(sizeof lg))
          peer.close()
        except CatchableError: discard
      var th: Thread[ptr Socket]
      createThread(th, resetter, listener.addr)
      let c = dial("127.0.0.1", port)
      var msg = "no error"
      try:
        discard c.request(reqHeaders(port, "/a.B/C"), newSeq[byte](60_000), timeoutMs = 5000)
      except CatchableError as e:
        msg = e.msg
      joinThread(th)
      checkpoint msg
      check "connection closed by peer" in msg
      c.close()
      listener.close()
