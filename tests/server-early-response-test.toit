// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import log
import net
import system

/**
Tests that a client gets the response of a handler that didn't read the whole
  request, even if the client is still sending.
*/

LOGGER ::= log.default.with-level log.FATAL-LEVEL

// More than the operating system buffers for a connection.
BODY-SIZE ::= 20_000_000

main:
  network := net.open
  with-timeout --ms=60_000:
    test-early-response network
    test-endless-request network
    test-invalid-chunk network "XX".to-byte-array --error="PROTOCOL_ERROR"
    // Not valid UTF-8.
    test-invalid-chunk network #[0xff] --error="ILLEGAL_UTF_8"
  network.close

test-early-response network/net.Client:
  server-socket := network.tcp-listen 0
  server := http.Server --logger=LOGGER
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      if request.path == "/refuse":
        writer.write-headers http.STATUS-FORBIDDEN --message="Too big"
      else if request.path == "/throw":
        request.body.read
        throw "No space"
      else if request.path == "/answer":
        writer.out.write "answer"
      else:
        writer.out.write "read $request.body.read-all.size"

  client := http.Client network
  post := : | path/string size/int |
    client.post (ByteArray size) --host="localhost" --port=server-socket.local-address.port --path=path

  [10, BODY-SIZE].do: | size/int |
    response/http.Response := post.call "/refuse" size
    expect-equals http.STATUS-FORBIDDEN response.status-code
    expect-equals "Too big" response.status-message
    response.drain

    response = post.call "/throw" size
    expect-equals http.STATUS-INTERNAL-SERVER-ERROR response.status-code
    expect-equals "Internal Server error - No space" response.status-message
    response.drain

    response = post.call "/answer" size
    expect-equals http.STATUS-OK response.status-code
    expect-equals "answer" response.body.read-all.to-string

  // The rest of the previous requests must not be mistaken for a new one.
  response/http.Response := post.call "/read" 5
  expect-equals "read 5" response.body.read-all.to-string
  client.close
  server.close  // Otherwise the server could report that its socket is closed.
  server-task.cancel
  server-socket.close

// The server doesn't wait forever for the end of the request.
test-endless-request network/net.Client:
  server-socket := network.tcp-listen 0
  server := http.Server --read-timeout=(Duration --ms=300) --logger=LOGGER
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      writer.write-headers http.STATUS-FORBIDDEN

  endless := network.tcp-connect "localhost" server-socket.local-address.port
  endless.out.write "POST / HTTP/1.1\r\nContent-Length: 1000000000\r\n\r\n"
  sender := task --background::
    catch:
      while true:
        endless.out.write "x"
        sleep --ms=50

  client := http.Client network
  with-timeout --ms=5_000:
    response := client.get --host="localhost" --port=server-socket.local-address.port
    expect-equals http.STATUS-FORBIDDEN response.status-code
  client.close
  sender.cancel
  endless.close
  server.close  // Otherwise the server could report that its socket is closed.
  server-task.cancel
  server-socket.close

// After an invalid chunk, the rest of the body must not be mistaken for a new
// request.
test-invalid-chunk network/net.Client size-line/ByteArray --error/string:
  server-socket := network.tcp-listen 0
  server := http.Server --logger=LOGGER
  handled := 0
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      handled++
      writer.out.write "read $request.body.read-all.size"

  socket := network.tcp-connect "localhost" server-socket.local-address.port
  // In one piece, so that the server doesn't close the connection with unread data. That
  // could reset the connection before we have read the response.
  socket.out.write
      "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".to-byte-array
          + size-line
          + "\r\n0\r\n\r\nGET / HTTP/1.1\r\n\r\n".to-byte-array
  // On Windows, SDKs before v2.0.0-alpha.199 can discard data that wasn't sent yet
  // when the server closes the connection right after writing the 500 response.
  is-old-windows := system.platform == system.PLATFORM-WINDOWS and
      system.vm-sdk-version.starts-with "v2.0.0-alpha.1"
  line := socket.in.read-line
  if line or not is-old-windows:
    expect-equals "HTTP/1.1 500 Internal Server error - $error" line
  // The server closes the connection.
  socket.in.drain
  expect-equals 1 handled
  socket.close
  server.close  // Otherwise the server could report that its socket is closed.
  server-task.cancel
  server-socket.close
