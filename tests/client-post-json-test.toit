// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import encoding.json
import expect show *
import http
import io
import net
import net.tcp

import .memory-socket

OK-RESPONSE ::= "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

main:
  test-sizes
  test-no-large-block
  test-invalid-object
  test-redirect
  test-modified-while-sending

/// A document with about 14 KB, and values of all types.
create-document -> Map:
  list := List 200:
    {
      "id": it,
      "name": "sensor \"$it\"\n",
      "value": it * 0.25,
      "on": it % 2 == 0,
      "note": null,
    }
  return {"list": list, "text": "æøå€😀" * 30}

test-sizes:
  // The sizes around multiples of 1000 are interesting, since that's the size of the
  // pieces.
  sizes := [2, 3, 100, 998, 999, 1000, 1001, 1002, 1999, 2000, 2001, 5000]
  objects := sizes.map: "x" * (it - 2)
  objects.add-all [null, {:}, [], 42, create-document]

  // All requests use the same connection.
  socket := RecordingSocket (List objects.size: OK-RESPONSE.to-byte-array)
  client := http.Client (ScriptedNetwork [socket])
  objects.do: | object |
    socket.written.clear
    expect-equals 200 (client.post-json object --host="test" --path="/").status-code
    expect-request socket.written.bytes (json.encode object)
  client.close

test-no-large-block:
  socket := RecordingSocket [OK-RESPONSE.to-byte-array]
  client := http.Client (ScriptedNetwork [socket])
  document := create-document
  client.post-json document --uri="http://test/"
  expect-request socket.written.bytes (json.encode document)
  expect socket.largest-write <= 1024
  client.close

test-invalid-object:
  socket := RecordingSocket [OK-RESPONSE.to-byte-array, OK-RESPONSE.to-byte-array]
  client := http.Client (ScriptedNetwork [socket])
  client.post-json 1 --host="test" --path="/"
  socket.written.clear

  // The error is far away from the start of the document.
  invalid := create-document
  invalid["invalid"] = client
  expect-throw "INVALID_JSON_OBJECT": client.post-json invalid --host="test" --path="/"
  // The server doesn't get a part of the request.
  expect-equals 0 socket.written.size

  // The connection can still be used.
  client.post-json 2 --host="test" --path="/"
  expect-request socket.written.bytes #['2']
  client.close

test-redirect:
  redirect := "HTTP/1.1 307 Temporary Redirect\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n"
  socket := RecordingSocket [redirect.to-byte-array, OK-RESPONSE.to-byte-array]
  client := http.Client (ScriptedNetwork [socket])
  document := create-document
  expect-equals 200 (client.post-json document --host="test" --path="/first").status-code

  written := socket.written.bytes
  expected := json.encode document
  second := written.to-string.index-of "POST /next"
  expect second > 0
  expect-request written[..second] expected
  expect-request written[second..] expected
  client.close

// Other tasks run while the request is sent.
test-modified-while-sending:
  socket := RecordingSocket [OK-RESPONSE.to-byte-array]
  client := http.Client (ScriptedNetwork [socket])
  document := create-document
  expected := json.encode document
  socket.when-writing = ::
    document["list"][199]["name"] = "a different name"
    document["new"] = "entry"
  client.post-json document --host="test" --path="/"
  expect-request socket.written.bytes expected
  client.close

/// Checks a complete request with the given $body.
expect-request request/ByteArray body/ByteArray:
  end := request.to-string.index-of "\r\n\r\n"
  headers := request[..end].to-string.to-ascii-lower
  expect (headers.contains "\r\ncontent-type: application/json")
  // Not all servers support requests without a length.
  expect (headers.contains "\r\ncontent-length: $body.size\r\n" or headers.ends-with "\r\ncontent-length: $body.size")
  expect-not (headers.contains "transfer-encoding")
  expect-bytes-equal body request[end + 4..]

/// A socket that keeps track of what is written.
class RecordingSocket implements tcp.Socket:
  in/MemoryReader
  out/RecordingWriter ::= RecordingWriter
  no-delay/bool := true

  constructor responses/List:
    in = MemoryReader responses

  written -> io.Buffer: return out.buffer
  largest-write -> int: return out.largest-write
  when-writing= lambda/Lambda -> none: out.when-writing = lambda

  local-address -> net.SocketAddress: unreachable
  peer-address -> net.SocketAddress: unreachable
  mtu -> int: return 1500
  read -> ByteArray?: return in.read
  write data/io.Data from/int=0 to/int=data.byte-size -> int: return out.write data from to
  close-write -> none: out.close
  close -> none:
    in.close
    out.close

class RecordingWriter extends io.CloseableWriter:
  buffer/io.Buffer ::= io.Buffer
  largest-write/int := 0
  when-writing/Lambda? := null

  try-write_ data/io.Data from/int to/int -> int:
    if when-writing: when-writing.call
    largest-write = max largest-write (to - from)
    return buffer.write data from to

  close_ -> none:
