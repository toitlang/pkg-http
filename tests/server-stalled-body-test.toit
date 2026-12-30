// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import log
import net
import net.tcp

import .memory-socket

/**
Tests that a client that doesn't send the whole body of its request doesn't
  block the server, and that the server closes the socket.
*/

LOGGER ::= log.default.with-level log.FATAL-LEVEL

main:
  network := net.open
  with-timeout --ms=20_000:
    test-stalled network "Content-Length: 5\r\n\r\n" --no-read
    test-stalled network "Content-Length: 5\r\n\r\nab" --read
    test-stalled network "Transfer-Encoding: chunked\r\n\r\n" --no-read
    test-stalled network "Transfer-Encoding: chunked\r\n\r\n5\r\nab" --read
    test-slow-body network
    test-truncated-body-closes-socket
  network.close

test-stalled network/net.Client request/string --read/bool:
  server-socket := network.tcp-listen 0
  port := server-socket.local-address.port
  // The server can only handle one connection at a time.
  server := http.Server --read-timeout=(Duration --ms=200) --logger=LOGGER
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      if read:
        while request.body.read: null
      writer.write-headers http.STATUS-NOT-FOUND
  stalled := network.tcp-connect "localhost" port
  stalled.out.write "POST / HTTP/1.1\r\n$request"
  client := http.Client network
  with-timeout --ms=3_000:
    response := client.get --host="localhost" --port=port
    expect-equals http.STATUS-NOT-FOUND response.status-code
  client.close
  stalled.close
  server-task.cancel
  server-socket.close

// The read-timeout is for a single read, not for the whole body.
test-slow-body network/net.Client:
  server-socket := network.tcp-listen 0
  server := http.Server --read-timeout=(Duration --ms=300) --logger=LOGGER
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      writer.out.write "read $request.body.read-all.size"
  socket := network.tcp-connect "localhost" server-socket.local-address.port
  socket.out.write "POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n"
  5.repeat:
    sleep --ms=100
    socket.out.write "x"
  expect-equals "HTTP/1.1 200 OK" socket.in.read-line
  socket.close
  server-task.cancel
  server-socket.close

test-truncated-body-closes-socket:
  socket := PeerSocket ["POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab".to-byte-array]
  server := http.Server --logger=LOGGER
  server.listen (OneConnection socket server):: | request/http.RequestIncoming writer/http.ResponseWriter |
    while request.body.read: null
  expect socket.closed

class PeerSocket extends MemorySocket:
  constructor chunks/List:
    super chunks

  peer-address -> net.SocketAddress:
    return net.SocketAddress (net.IpAddress.parse "192.0.2.1") 1234

// Provides one connection and then closes the server.
class OneConnection implements tcp.ServerSocket:
  socket_/tcp.Socket? := ?
  server_/http.Server

  constructor .socket_ .server_:

  accept -> tcp.Socket?:
    result := socket_
    socket_ = null
    if not result: server_.close
    return result

  close -> none:
  local-address -> net.SocketAddress: unreachable
