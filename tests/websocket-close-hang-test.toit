// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import io
import net
import net.tcp

import .memory-socket

main:
  network := net.open
  with-timeout --ms=20_000:
    test-close-with-blocked-ping network
    test-close-with-blocked-shutdown
    test-canceled-writer network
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

// If the peer doesn't read anymore, then a ping blocks once the buffers are full.
// That must not keep us from closing the websocket.
test-close-with-blocked-ping network/net.Client:
  with-websocket network: | websocket/http.WebSocket peer/tcp.Socket |
    last-ping := Time.monotonic-us
    is-done := false
    task --background::
      catch:
        while true:
          websocket.ping (ByteArray 125)
          last-ping = Time.monotonic-us
      is-done = true
    while Time.monotonic-us - last-ping < 300_000: sleep --ms=50
    with-timeout --ms=5_000: websocket.close
    // The blocked task is released, too.
    with-timeout --ms=1_000: while not is-done: sleep --ms=10

// Like a TLS socket whose peer doesn't read: sending the alert blocks.
class BlockedShutdownSocket extends MemorySocket:
  blocked_/BlockedShutdownWriter ::= BlockedShutdownWriter
  out -> MemoryWriter: return blocked_

class BlockedShutdownWriter extends MemoryWriter:
  close_: sleep --ms=100_000

test-close-with-blocked-shutdown:
  socket := BlockedShutdownSocket
  websocket := http.WebSocket socket --no-client
  task --background:: catch: websocket.close
  with-timeout --ms=5_000:
    while not websocket.closed_: sleep --ms=10

// A canceled task that completes its message must let other tasks send.
test-canceled-writer network/net.Client:
  with-websocket network: | websocket/http.WebSocket peer/tcp.Socket |
    writer-task := task --background::
      writer := websocket.start-sending --size=1 --opcode=2
      writer.write #[42]
      try:
        sleep --ms=100_000
      finally:
        writer.close
    sleep --ms=50
    task --background::
      sleep --ms=50
      writer-task.cancel
    with-timeout --ms=2_000: websocket.send #[43]
    expect-equals #[0x82, 1, 42, 0x82, 1, 43] (peer.in.read-bytes 6)
