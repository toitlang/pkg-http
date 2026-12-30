// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import http.connection show Connection
import log

import .memory-socket

/**
Tests that the server doesn't send body framing for responses that don't have a
  body. A client would take it for the start of the next response.
*/

main:
  expect-equals "HTTP/1.1 304 Not Modified\r\nEtag: 1\r\n\r\n"
      respond:: | writer/http.ResponseWriter |
        writer.headers.set "ETag" "1"
        writer.write-headers 304 --message="Not Modified"

  // The length of the resource, not the one of this response.
  expect-equals "HTTP/1.1 304 Not Modified\r\nContent-Length: 12\r\n\r\n"
      respond:: | writer/http.ResponseWriter |
        writer.headers.set "Content-Length" "12"
        writer.write-headers 304 --message="Not Modified"

  expect-equals "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n"
      respond:: | writer/http.ResponseWriter |
        writer.write-headers http.STATUS-NO-CONTENT --message="No Content"

  headers := "Upgrade: websocket\r\nConnection: Upgrade\r\n"
      + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
  response := respond --headers=headers:: | writer request |
    (http.Server).web-socket request writer
  expect (response.starts-with "HTTP/1.1 101 ")
  expect-not (response.contains "Transfer-Encoding")
  expect-not (response.contains "Content-Length")

respond --headers/string="" handler/Lambda -> string:
  socket := MemorySocket ["GET / HTTP/1.1\r\n$headers\r\n".to-byte-array]
  connection := Connection socket --location=null
  request := connection.read-request
  writer := http.ResponseWriter connection request log.default
  handler.call writer request
  writer.close
  expect-not (socket.closed and not writer.detached_)
  return socket.out.buffer.to-string
