// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import http.connection show Connection
import io

import .memory-socket

/**
Tests that small pieces of data are combined to few writes to the socket.

With TLS, every write is a record of its own.
*/

class CountingSocket extends MemorySocket:
  writer_/CountingWriter ::= CountingWriter

  constructor chunks/List=[]:
    super chunks

  out -> MemoryWriter: return writer_
  writes -> int: return writer_.writes

class CountingWriter extends MemoryWriter:
  writes/int := 0

  try-write_ data/io.Data from/int to/int -> int:
    writes++
    return super data from to

class Chunks extends io.Reader:
  chunks_/List := ?

  constructor .chunks_:

  read_ -> ByteArray?:
    if chunks_.is-empty: return null
    chunk := chunks_.first
    chunks_ = chunks_[1..]
    return chunk

main:
  test-request
  test-chunked
  test-websocket --client
  test-websocket --no-client
  test-websocket-streaming

send body/io.Reader -> CountingSocket:
  socket := CountingSocket ["HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to-byte-array]
  connection := Connection socket --location=null --host="localhost"
  request := connection.new-request "POST" "/" (http.Headers.from-map {"Foo": "bar"})
  request.body = body
  request.send
  connection.close
  return socket

test-request:
  socket := send (io.Reader "hello".to-byte-array)
  expect-equals
      "POST / HTTP/1.1\r\nFoo: bar\r\nContent-Length: 5\r\nHost: localhost\r\n\r\nhello"
      socket.out.buffer.to-string
  expect-equals 2 socket.writes  // The headers and the body.

test-chunked:
  big := "x" * 2000
  socket := send (Chunks ["hello".to-byte-array, "world, hello".to-byte-array, big.to-byte-array])
  expect-equals
      "POST / HTTP/1.1\r\nFoo: bar\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
          + "5\r\nhello\r\nc\r\nworld, hello\r\n7d0\r\n$big\r\n0\r\n\r\n"
      socket.out.buffer.to-string
  // The headers, one for each small chunk, three for the big one, and the end.
  expect-equals 7 socket.writes

test-websocket --client/bool:
  [0, 1, 125, 126, 1023, 1024, 1025, 4082, 4083, 4090, 4096, 10_000, 70_000].do: | size/int |
    data := ByteArray size: it & 0xff
    socket := CountingSocket
    websocket := http.WebSocket socket --client=client
    websocket.send data
    writes := client ? (max 1 (size + 14 + 4095) / 4096) : (size <= 1024 ? 1 : 2)
    expect socket.writes <= writes
    websocket.ping #[1, 2, 3]
    websocket.ping #[]
    expect socket.writes <= writes + 2
    websocket.send "done"

    peer := http.WebSocket (MemorySocket [socket.out.buffer.bytes]) --client=(not client)
    expect-equals data peer.receive
    expect-equals "done" peer.receive

test-websocket-streaming:
  socket := CountingSocket
  websocket := http.WebSocket socket --no-client
  writer := websocket.start-sending
  writer.write "hello"
  writer.write "world"
  writer.close
  expect-equals 3 socket.writes  // Two fragments and the final one.
  empty := websocket.start-sending --size=0 --opcode=1
  empty.close
  expect-equals 4 socket.writes
  peer := http.WebSocket (MemorySocket [socket.out.buffer.bytes]) --client
  expect-equals "helloworld" peer.receive
  expect-equals "" peer.receive
