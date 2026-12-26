// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import log
import monitor
import net

/**
Tests that $http.Server.close doesn't wait forever for a client that never sends
  the rest of its request.
*/
main:
  network := net.open
  server-socket := network.tcp-listen 0
  port := server-socket.local-address.port
  server := http.Server --max-tasks=2 --read-timeout=(Duration --ms=200) --logger=(log.default.with-level log.FATAL-LEVEL)
  handler-done := monitor.Latch
  task --background::
    server.listen server-socket:: | request writer/http.ResponseWriter |
      // The handler isn't interested in the body.
      writer.out.write "hello"
      handler-done.set true

  client := network.tcp-connect "localhost" port
  client.out.write "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n"
  handler-done.get
  duration := Duration.of:
    with-timeout --ms=5_000: server.close
  expect duration < (Duration --s=3)
  client.close
  server-socket.close
  network.close
