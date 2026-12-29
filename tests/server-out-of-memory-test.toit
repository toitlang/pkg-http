// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

/**
A server that runs out of memory while it accepts a connection drops that
  connection, but continues to accept others.
*/

import expect show *
import http
import log
import monitor
import net
import net.tcp

/** A server socket for which every other connection fails. */
class FailingServerSocket implements tcp.ServerSocket:
  socket_/tcp.ServerSocket
  count := 0
  constructor .socket_:
  local-address -> net.SocketAddress: return socket_.local-address
  close: socket_.close
  accept -> tcp.Socket:
    // On SDKs <= v2.0.0, ServerSocket.accept can return null spuriously when
    // the sticky READ state is set on an empty backlog.
    socket/tcp.Socket? := null
    while not socket:
      socket = socket_.accept
    count++
    if count % 2 == 0: return socket
    // The socket library closes a connection for which there isn't enough memory.
    socket.close
    throw "MALLOC_FAILED"

main:
  [1, 4].do: test --max-tasks=it

test --max-tasks/int:
  network := net.open
  server-socket := FailingServerSocket (network.tcp-listen 0)
  port := server-socket.local-address.port
  server := http.Server --max-tasks=max-tasks --logger=(log.default.with-level log.FATAL-LEVEL)
  ended := monitor.Latch
  listener := task::
    exception := catch:
      server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
        writer.out.write "ok"
        writer.close
    critical-do: ended.set exception

  // The connection that fails is closed, so the client notices it.
  6.repeat:
    dropped := network.tcp-connect "127.0.0.1" port
    with-timeout --ms=5_000: expect-null dropped.in.read
    dropped.close
    client := http.Client network
    with-timeout --ms=5_000:
      response := client.get --host="127.0.0.1" --port=port --path="/"
      expect-equals "ok" response.body.read-all.to-string
    client.close
  expect-not ended.has-value

  server.close
  server-socket.close
  expect-null (with-timeout --ms=5_000: ended.get)
  network.close
