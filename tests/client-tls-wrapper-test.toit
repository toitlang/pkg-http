// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import net.tcp

import .memory-socket

OK ::= "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

/**
A TLS implementation that records how it is used and doesn't encrypt.
*/
class RecordingTls implements http.TlsWrapper:
  server-names/List ::= []

  wrap socket/tcp.Socket --server-name/string -> tcp.Socket:
    server-names.add server-name
    return socket

main:
  test-https
  test-http
  test-server-name
  test-reuse
  test-invalid-arguments

written socket/MemorySocket -> string:
  return socket.out.buffer.bytes.to-string

test-https:
  socket := MemorySocket [OK.to-byte-array]
  tls := RecordingTls
  client := http.Client (ScriptedNetwork [socket]) --tls=tls
  response := client.get --uri="https://secure.example/path"
  expect-equals 200 response.status-code
  expect-equals ["secure.example"] tls.server-names
  expect ((written socket).starts-with "GET /path HTTP/1.1\r\n")
  expect ((written socket).contains "Host: secure.example\r\n")
  client.close

test-http:
  socket := MemorySocket [OK.to-byte-array]
  tls := RecordingTls
  client := http.Client (ScriptedNetwork [socket]) --tls=tls
  response := client.get --uri="http://plain.example/"
  expect-equals 200 response.status-code
  expect tls.server-names.is-empty
  client.close

test-server-name:
  socket := MemorySocket [OK.to-byte-array]
  tls := RecordingTls
  client := http.Client.tls (ScriptedNetwork [socket])
      --server-name="other.example"
      --tls=tls
  response := client.get "secure.example" "/"
  expect-equals 200 response.status-code
  expect-equals ["other.example"] tls.server-names
  client.close

test-reuse:
  socket := MemorySocket [OK.to-byte-array, OK.to-byte-array]
  tls := RecordingTls
  client := http.Client (ScriptedNetwork [socket]) --tls=tls
  2.repeat:
    response := client.get --uri="https://secure.example/"
    expect-equals 200 response.status-code
  // The second request reuses the connection, so there is only one handshake.
  expect-equals ["secure.example"] tls.server-names
  client.close

test-invalid-arguments:
  network := ScriptedNetwork []
  expect-throw "INVALID_ARGUMENT":
    http.Client network --tls=RecordingTls --root-certificates=["root"]
  expect-throw "INVALID_ARGUMENT":
    http.Client.tls network --tls=RecordingTls --root-certificates=["root"]
