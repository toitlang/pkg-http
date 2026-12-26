// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import io
import log
import monitor
import net
import net.tcp

/**
Tests that $http.Server.close waits until the responses are complete, also if
  the handler leaves it to the server to finish them.
*/
main:
  with-timeout --ms=20_000:
    test-slow-socket
    test-close-before-handler

/** The last chunk of the response must wait for space in the send buffer. */
test-slow-socket:
  socket := FakeSocket --write-delay=(Duration --ms=50)
  server := http.Server --max-tasks=2
  handler-started := monitor.Latch
  start server socket:: | request writer/http.ResponseWriter |
    handler-started.set true
    writer.out.write "hello"
  handler-started.get
  server.close
  // The program can end now, so the response must be complete.
  expect (socket.out.written.ends-with "5\r\nhello\r\n0\r\n\r\n")

/** The server is closed while it logs the request, before it calls the handler. */
test-close-before-handler:
  socket := FakeSocket
  target := BlockingTarget
  server := http.Server --max-tasks=2 --logger=(log.Logger log.DEBUG-LEVEL target)
  handler-done := false
  start server socket:: | request writer/http.ResponseWriter |
    writer.out.write "hello"
    handler-done = true
  target.blocked.get
  task::
    sleep --ms=50
    target.go-on.set true
  server.close
  // No handler may run after 'close' has returned.
  expect handler-done
  expect (socket.out.written.ends-with "5\r\nhello\r\n0\r\n\r\n")

start server/http.Server socket/FakeSocket handler/Lambda:
  task --background::
    server.listen (FakeServerSocket socket) handler

/** A log target that waits when it gets the message for a request. */
class BlockingTarget implements log.Target:
  blocked ::= monitor.Latch
  go-on ::= monitor.Latch

  log level/int message/string names/List? keys/List? values/List? -> none:
    if message != "incoming request": return
    blocked.set true
    go-on.get

class FakeServerSocket implements tcp.ServerSocket:
  socket_/FakeSocket? := ?
  constructor .socket_:
  local-address -> net.SocketAddress: unreachable
  close -> none:
  accept -> tcp.Socket?:
    result := socket_
    socket_ = null
    // There is only one client.
    if not result: (monitor.Latch).get
    return result

class FakeSocket implements tcp.Socket:
  in/FakeReader ::= FakeReader
  out/FakeWriter
  no-delay/bool := true

  constructor --write-delay/Duration=Duration.ZERO:
    out = FakeWriter write-delay

  local-address -> net.SocketAddress: return peer-address
  peer-address -> net.SocketAddress: return net.SocketAddress (net.IpAddress.parse "127.0.0.1") 1234
  mtu -> int: return 1500
  read -> ByteArray?: return in.read
  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    return out.write data from to
  close-write -> none: out.close
  close -> none:
    in.close
    out.close

class FakeReader extends io.CloseableReader:
  request_/ByteArray? := "GET / HTTP/1.1\r\nHost: x\r\n\r\n".to-byte-array
  read_ -> ByteArray?:
    result := request_
    request_ = null
    return result
  close_ -> none:

class FakeWriter extends io.CloseableWriter:
  delay_/Duration
  written/string := ""
  constructor .delay_:
  try-write_ data/io.Data from/int to/int -> int:
    sleep delay_
    bytes := ByteArray to - from
    data.write-to-byte-array bytes --at=0 from to
    written += bytes.to-string
    return to - from
  close_ -> none:
