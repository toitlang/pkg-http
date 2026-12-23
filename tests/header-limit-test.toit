// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http.chunked show ChunkedReader_
import http.connection show Connection
import io

import .memory-socket

/**
Tests that a peer can't fill the memory with a message that never gets to the
  end of its headers.
*/

// The limits of the package.
MAX-HEADER-SIZE ::= 16 * 1024
MAX-HEADER-COUNT ::= 100

main:
  test-endless-request
  test-endless-response
  test-endless-chunk-line
  test-limits
  test-truncated-header

class EndlessSocket extends MemorySocket:
  endless_/EndlessReader

  constructor start/string rest/string:
    endless_ = EndlessReader start rest
    super

  in -> io.CloseableReader: return endless_

class EndlessReader extends io.CloseableReader:
  start_/string? := ?
  rest_/string
  produced/int := 0

  constructor .start_ .rest_:

  read_ -> ByteArray?:
    if produced > 200_000: throw "NO_LIMIT"
    data := start_ or rest_
    start_ = null
    produced += data.size
    return data.to-byte-array

  close_ -> none:

expect-limited error/string start/string rest/string [block]:
  socket := EndlessSocket start rest
  expect-throw error: block.call (Connection socket --location=null)
  expect socket.in.processed <= MAX-HEADER-SIZE
  expect (socket.in as EndlessReader).produced <= MAX-HEADER-SIZE + 1500

test-endless-request:
  x := "x" * 1000
  ["", "GET ", "GET / ", "GET / HTTP/1.1\r\n", "GET / HTTP/1.1\r\nA: "].do: | start/string |
    expect-limited "HEADER_TOO_LARGE" (start + x) x: | connection/Connection |
      connection.read-request
  expect-limited "HEADER_TOO_LARGE" "GET / HTTP/1.1\r\n" "A: $x\r\n": | connection/Connection |
    connection.read-request
  expect-limited "TOO_MANY_HEADERS" "GET / HTTP/1.1\r\n" "A:\r\n": | connection/Connection |
    connection.read-request

test-endless-response:
  x := "x" * 1000
  ["", "HTTP/1.1 ", "HTTP/1.1 200 ", "HTTP/1.1 200 OK\r\n"].do: | start/string |
    expect-limited "HEADER_TOO_LARGE" (start + x) x: | connection/Connection |
      connection.read-response

test-endless-chunk-line:
  x := "x" * 1000
  ["1;", "0\r\n", "0\r\nA: "].do: | start/string |
    expect-limited "HEADER_TOO_LARGE" (start + x) x: | connection/Connection |
      (ChunkedReader_ connection connection.socket_.in).read

// Headers up to the limits still work.
test-limits:
  value := "x" * (MAX-HEADER-SIZE - 100)
  headers := (List MAX-HEADER-COUNT: "H$it: $it\r\n").join ""
  ["Long: $value\r\n", headers].do: | headers/string |
    socket := MemorySocket ["GET / HTTP/1.1\r\n$headers\r\n".to-byte-array]
    connection := Connection socket --location=null
    request := connection.read-request
    expect-equals headers.size (request.headers.stringify.size)
    connection.close

// A connection that is closed in a header is reported as closed.
test-truncated-header:
  ["GET / HTTP/1.1\r\nA", "GET / HTTP/1.1\r\nA: b"].do: | request/string |
    connection := Connection (MemorySocket [request.to-byte-array]) --location=null
    expect-throw io.Reader.UNEXPECTED-END-OF-READER: connection.read-request
    connection.close
