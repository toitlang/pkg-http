// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http

import .memory-socket

/**
Tests that every request of a redirected WebSocket upgrade has a single set of
  upgrade headers.
*/

main:
  redirect := "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n"
  end := "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n"
  socket := MemorySocket [redirect.to-byte-array, redirect.to-byte-array, end.to-byte-array]
  client := http.Client (ScriptedNetwork [socket])
  exception := catch: client.web-socket --uri="ws://localhost/"
  expect (exception.starts-with "WebSocket upgrade failed with 400")
  client.close

  requests := (socket.out.buffer.to-string.split "\r\n\r\n").filter: it != ""
  expect-equals 3 requests.size
  keys := {}
  requests.do: | request/string |
    lines := request.split "\r\n"
    ["Upgrade: ", "Connection: ", "Sec-Websocket-Key: ", "Sec-Websocket-Version: "].do: | prefix/string |
      matching := lines.filter: it.starts-with prefix
      expect-equals 1 matching.size
      if prefix == "Sec-Websocket-Key: ": keys.add matching.first
  // Every request has its own key.
  expect-equals 3 keys.size
