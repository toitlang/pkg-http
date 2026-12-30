// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import monitor
import net
import system

/** Tests that a handler can close its server. */
main:
  // On Windows, SDKs before v2.0.0-alpha.199 can discard data that wasn't sent yet when
  // a connection is closed. The client then doesn't get the complete response.
  if system.platform == system.PLATFORM-WINDOWS and
      system.vm-sdk-version.starts-with "v2.0.0-alpha.1":
    return

  with-timeout --ms=20_000:
    test --max-tasks=1
    test --max-tasks=3

test --max-tasks/int:
  network := net.open
  server := http.Server --max-tasks=max-tasks
  tcp-socket := network.tcp-listen 0
  port := tcp-socket.local-address.port
  listen-done := monitor.Latch
  slow-started := monitor.Latch
  slow-done := false
  close-done := false
  task::
    server.listen tcp-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      if request.path == "/slow":
        slow-started.set true
        sleep --ms=200
        slow-done = true
      else:
        server.close
        tcp-socket.close  // On the host, 'accept' only returns when the socket is closed.
        // The other requests are finished.
        if max-tasks > 1: expect slow-done
        // Give 'listen' the chance to return too early.
        sleep --ms=100
        close-done = true
      writer.out.write "done"
      writer.close
    // The program can end now, so the response must be complete.
    expect close-done
    listen-done.set true

  if max-tasks > 1:
    task::
      client := http.Client network
      expect-equals "done" (client.get --uri="http://localhost:$port/slow").body.read-all.to-string
      client.close
    slow-started.get

  client := http.Client network
  expect-equals "done" (client.get --uri="http://localhost:$port/close").body.read-all.to-string
  client.close
  expect server.is-closed
  listen-done.get
  network.close
