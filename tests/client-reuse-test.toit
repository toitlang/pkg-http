// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import io
import net
import net.tcp

/**
Tests that a client doesn't reuse a connection if the previous exchange on it
  wasn't completed.
*/

main:
  network := net.open
  with-timeout --ms=20_000:
    test-failing-body network
    test-failing-body network --content-size=6
    test-short-body network
    test-abandoned-request network
    test-truncated-response network
    test-stalled-response network "Content-Length: 10\r\n"
    test-stalled-response network "Transfer-Encoding: chunked\r\n"
    test-stalled-response network ""
    test-small-rest-is-drained network
  network.close

class FailingReader extends io.Reader:
  content-size/int?
  fail/bool
  is-first_ := true

  constructor --.content-size=null --.fail=true:

  read_ -> ByteArray?:
    if is-first_:
      is-first_ = false
      return "abc".to-byte-array
    if fail: throw "SOURCE_FAILED"
    return null

/**
Starts a server and calls the $handler with each connection and its index.
Returns the port.
*/
start-server network/net.Client handler/Lambda -> int:
  server-socket := network.tcp-listen 0
  task --background::
    index := 0
    while true:
      socket := server-socket.accept
      if not socket: continue  // Released SDKs return null now and then.
      i := index++
      task --background:: catch: handler.call socket i
  return server-socket.local-address.port

read-head socket/tcp.Socket -> string:
  lines := []
  while true:
    line := socket.in.read-line
    if line == "": return lines.join "\n"
    lines.add line

respond socket/tcp.Socket body/string:
  socket.out.write "HTTP/1.1 200 OK\r\nContent-Length: $body.size\r\n\r\n$body"

// The first connection never gets a response to its incomplete request.
start-upload-server network/net.Client -> int:
  return start-server network:: | socket/tcp.Socket index/int |
    while true:
      head := read-head socket
      if index == 0: socket.in.drain
      respond socket "$index"

check-next client/http.Client port/int:
  with-timeout --ms=4_000:
    response := client.get --host="localhost" --port=port --path="/next"
    expect-equals "1" response.body.read-all.to-string
  client.close

test-failing-body network/net.Client --content-size/int?=null:
  port := start-upload-server network
  client := http.Client network
  request := client.new-request http.POST --host="localhost" --port=port --path="/upload"
  request.body = FailingReader --content-size=content-size
  expect-throw "SOURCE_FAILED": request.send
  expect-not client.connection_.is-open_
  check-next client port

test-short-body network/net.Client:
  port := start-upload-server network
  client := http.Client network
  request := client.new-request http.POST --host="localhost" --port=port --path="/upload"
  request.body = FailingReader --content-size=6 --no-fail
  expect-throw "TOO_LITTLE_WRITTEN":
    with-timeout --ms=4_000: request.send
  check-next client port

test-abandoned-request network/net.Client:
  port := start-upload-server network
  client := http.Client network
  request := client.new-request http.POST --host="localhost" --port=port --path="/upload"
  writer := client.connection_.send-headers "POST /upload HTTP/1.1\r\n" http.Headers
      --is-client-request
      --content-length=6
      --has-body
  writer.write "abc"
  check-next client port

// The server closes the connection in the middle of a response.
test-truncated-response network/net.Client:
  port := start-server network:: | socket/tcp.Socket index/int |
    read-head socket
    if index == 0:
      socket.out.write "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"
      // On Windows, released SDKs lose data that was written right before 'close'.
      socket.out.close
      socket.in.drain
      socket.close
    else:
      respond socket "$index"
  client := http.Client network
  response := client.get --host="localhost" --port=port
  expect-equals "abc" response.body.read.to-string
  check-next client port

// The server stops sending in the middle of a response.
test-stalled-response network/net.Client header/string:
  port := start-server network:: | socket/tcp.Socket index/int |
    read-head socket
    if index == 0:
      socket.out.write "HTTP/1.1 200 OK\r\n$header\r\n3\r\nabc\r\n"
      socket.in.drain
    else:
      respond socket "$index"
  client := http.Client network
  client.get --host="localhost" --port=port
  check-next client port

// Draining the rest of a response is better than a new connection.
test-small-rest-is-drained network/net.Client:
  port := start-server network:: | socket/tcp.Socket index/int |
    2.repeat:
      read-head socket
      respond socket "$index$it"
  client := http.Client network
  client.get --host="localhost" --port=port
  response := client.get --host="localhost" --port=port
  expect-equals "01" response.body.read-all.to-string
  client.close
