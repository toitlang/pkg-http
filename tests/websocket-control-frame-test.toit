// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import net
import net.tcp

import .memory-socket

main:
  network := net.open
  with-timeout --ms=20_000:
    test-timeout-in-header network
    test-timeout-in-ping network
    test-ping-after-close-write network
    test-invalid-frames
    test-many-pings
    test-ping-size
  network.close

/**
Calls the $block with a websocket and the socket of its peer.
*/
with-websocket network/net.Client [block]:
  server-socket := network.tcp-listen 0
  peer := network.tcp-connect "localhost" server-socket.local-address.port
  websocket := http.WebSocket server-socket.accept --no-client
  try:
    block.call websocket peer
  finally:
    websocket.close
    peer.close
    server-socket.close

// Sends the $frame byte by byte. The receiver times out after each of them.
receive-with-timeouts websocket/http.WebSocket peer/tcp.Socket frame/ByteArray:
  peer.no-delay = true
  (frame.size - 1).repeat:
    peer.out.write frame[it .. it + 1]
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=20: websocket.receive
  peer.out.write frame[frame.size - 1..]

// A receiver that polls with a timeout must not lose its place in the stream.
test-timeout-in-header network/net.Client:
  with-websocket network: | websocket/http.WebSocket peer/tcp.Socket |
    // Empty messages, so that all bytes are part of the header.
    [
      #[0x81, 0],
      #[0x81, 0x80, 1, 2, 3, 4],
      #[0x81, 126, 0, 0],
      #[0x81, 127, 0, 0, 0, 0, 0, 0, 0, 0],
    ].do: | frame/ByteArray |
      receive-with-timeouts websocket peer frame
      with-timeout --ms=1_000: expect-equals "" websocket.receive
      peer.out.write #[0x81, 1, 'a']
      with-timeout --ms=1_000: expect-equals "a" websocket.receive

test-timeout-in-ping network/net.Client:
  with-websocket network: | websocket/http.WebSocket peer/tcp.Socket |
    receive-with-timeouts websocket peer #[0x89, 3, 'x', 'y', 'z']
    peer.out.write #[0x81, 1, 'a']
    with-timeout --ms=1_000: expect-equals "a" websocket.receive
    expect-equals #[0x8a, 3, 'x', 'y', 'z'] (peer.in.read-bytes 5)

test-ping-after-close-write network/net.Client:
  with-websocket network: | websocket/http.WebSocket peer/tcp.Socket |
    websocket.close-write
    peer.out.write #[0x89, 0, 0x81, 1, 'a']
    with-timeout --ms=1_000: expect-equals "a" websocket.receive

test-invalid-frames:
  [
    #[0x09, 0],                    // A fragmented ping.
    #[0x89, 126, 0, 126],          // Control frames with more than 125 bytes.
    #[0x8a, 127, 0, 0, 0, 0, 0, 1, 0, 0],
    #[0x88, 126, 0, 126],
    #[0x82, 127, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],  // A negative size.
  ].do: | header/ByteArray |
    socket := MemorySocket [header, ByteArray 1_000]
    websocket := http.WebSocket socket --no-client
    expect-throw "PROTOCOL_ERROR": websocket.receive
    expect socket.closed

test-many-pings:
  pings := List 100: #[0x89, 1, it]
  socket := MemorySocket pings + [#[0x81, 1, 'a']]
  websocket := http.WebSocket socket --no-client
  writer := websocket.start-sending --size=1 --opcode=2
  websocket.ping #[1]
  websocket.ping #[2]
  expect-equals "a" websocket.receive
  writer.write #[42]
  writer.close
  // The own pings are still there, but only the last one of the peer is answered.
  expect-equals
      #[0x82, 1, 42, 0x89, 1, 1, 0x89, 1, 2, 0x8a, 1, 99]
      socket.out.buffer.bytes

test-ping-size:
  socket := MemorySocket
  websocket := http.WebSocket socket --no-client
  websocket.ping (ByteArray 125)
  expect-throw "INVALID_ARGUMENT": websocket.ping (ByteArray 126)
  expect-equals 127 socket.out.buffer.size
