// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import io
import monitor
import net
import net.tcp

/**
Tests that $http.Client.close ends the request of another task, no matter what
  that request is waiting for.
*/
main:
  with-timeout --ms=20_000:
    test-connecting
    test-connecting --new-request
    test-securing
    test-securing --new-request
    test-reused-connection

/** The client is closed while a request waits for its connection. */
test-connecting --new-request/bool=false:
  network := FakeNetwork
  client := http.Client network
  request := start-request client
  network.connecting.down
  client.close
  first := network.connect
  if new-request:
    // The client can be used again. The old request must not disturb the new one.
    second-request := start-request client
    network.connecting.down
    second := network.connect
    expect-equals "Connection closed" request.get
    second.in.add "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"
    expect-equals "hi" second-request.get
    client.close
    expect second.closed
  else:
    expect-equals "Connection closed" request.get
  expect first.closed
  expect-equals "" first.out.written

/** The client is closed while a request waits for its response on an old connection. */
test-reused-connection:
  network := FakeNetwork
  client := http.Client network
  request := start-request client
  network.connecting.down
  socket := network.connect
  socket.in.add "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"
  expect-equals "hi" request.get

  request = start-request client
  sleep --ms=20  // The request is sent and waits for the response.
  client.close
  expect-equals "NOT_CONNECTED" request.get
  expect socket.closed
  // The request isn't sent again on a new connection.
  expect-equals 1 network.connect-count

/** Starts a request. The returned latch receives the body or the exception. */
start-request client/http.Client --use-tls/bool=false -> monitor.Latch:
  result := monitor.Latch
  task::
    body := null
    e := catch:
      body = (client.get --host="localhost" --path="/" --use-tls=use-tls).body.read-all.to-string
    result.set (e or body)
  return result

class FakeNetwork implements tcp.Interface:
  connecting ::= monitor.Semaphore
  connect-count/int := 0
  sockets_ ::= monitor.Channel 1

  /** Lets the oldest waiting connection attempt succeed. */
  connect -> FakeSocket:
    socket := FakeSocket
    sockets_.send socket
    return socket

  tcp-connect host/string port/int -> tcp.Socket:
    connect-count++
    connecting.up
    return sockets_.receive

  tcp-connect address/net.SocketAddress -> tcp.Socket: unreachable
  tcp-listen port/int -> tcp.ServerSocket: unreachable

class FakeSocket implements tcp.Socket:
  in/FakeReader ::= FakeReader
  out/FakeWriter ::= FakeWriter
  no-delay/bool := true
  closed/bool := false

  local-address -> net.SocketAddress: unreachable
  peer-address -> net.SocketAddress: unreachable
  mtu -> int: return 1500
  read -> ByteArray?: return in.read
  write data/io.Data from/int=0 to/int=data.byte-size -> int:
    return out.write data from to
  close-write -> none: out.close
  close -> none:
    closed = true
    in.disconnect
    out.close

class FakeReader extends io.CloseableReader:
  signal_ ::= monitor.Signal
  data_/Deque ::= Deque
  disconnected_/bool := false

  add data/string -> none:
    data_.add data.to-byte-array
    signal_.raise

  disconnect -> none:
    disconnected_ = true
    signal_.raise

  read_ -> ByteArray?:
    signal_.wait: disconnected_ or not data_.is-empty
    if disconnected_: throw "NOT_CONNECTED"
    return data_.remove-first

  close_ -> none:

class FakeWriter extends io.CloseableWriter:
  written/string := ""

  try-write_ data/io.Data from/int to/int -> int:
    bytes := ByteArray to - from
    data.write-to-byte-array bytes --at=0 from to
    written += bytes.to-string
    return to - from

  close_ -> none:

/** The client is closed while a request waits for the TLS handshake. */
test-securing --new-request/bool=false:
  network := FakeNetwork
  tls := SlowTls
  client := http.Client network --tls=tls
  request := start-request client --use-tls
  network.connecting.down
  first := network.connect
  tls.started.get
  client.close
  if new-request:
    // The client can be used again. The old request must not disturb the new one.
    second-request := start-request client
    network.connecting.down
    second := network.connect
    sleep --ms=20  // The second request is sent and waits for the response.
    tls.can-finish.set true
    expect-equals "Connection closed" request.get
    second.in.add "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi"
    expect-equals "hi" second-request.get
    client.close
    expect second.closed
  else:
    tls.can-finish.set true
    expect-equals "Connection closed" request.get
  expect first.closed
  expect-equals "" first.out.written

/** A TLS implementation that waits for the handshake when it wraps the socket. */
class SlowTls implements http.TlsWrapper:
  started ::= monitor.Latch
  can-finish ::= monitor.Latch

  wrap socket/tcp.Socket --server-name/string -> tcp.Socket:
    started.set true
    can-finish.get
    return socket
