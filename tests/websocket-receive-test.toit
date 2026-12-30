// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http

import .memory-socket

/**
Tests that $http.WebSocket.receive gets complete messages, and that the reader
  knows the size of messages that aren't fragmented.
*/

main:
  [0, 1, 125, 126, 5000, 20_000].do: | size/int |
    [1, 496, 100_000].do: | chunk-size/int |
      test-unfragmented size chunk-size
      test-fragmented size chunk-size
  test-content-size

payload size/int -> ByteArray:
  return ByteArray size: 'a' + it % 26

frame control-bits/int payload/ByteArray -> ByteArray:
  size := payload.size
  if size <= 125: return #[control-bits, size] + payload
  return #[control-bits, 126, size >> 8, size & 0xff] + payload

open frames/ByteArray chunk-size/int -> http.WebSocket:
  chunks := []
  List.chunk-up 0 frames.size chunk-size: | from to |
    chunks.add (frames.copy from to)
  return http.WebSocket (MemorySocket chunks) --client

test-unfragmented size/int chunk-size/int -> none:
  data := payload size
  // A text message, the same again, a binary message, and an empty message.
  text := frame 0x81 data
  socket := open (text + text + (frame 0x82 data) + #[0x81, 0]) chunk-size
  expect-equals data.to-string socket.receive
  expect-equals data (socket.receive --force-byte-array)
  expect-equals data socket.receive
  expect-equals "" socket.receive
  expect-null socket.receive

test-fragmented size/int chunk-size/int -> none:
  data := payload size
  half := size / 2
  frames := (frame 0x01 data[..half]) + (frame 0x80 data[half..])
  socket := open (frames + (frame 0x82 data)) chunk-size
  expect-equals data.to-string socket.receive
  expect-equals data socket.receive

test-content-size -> none:
  socket := open (frame 0x82 (payload 5000)) 496
  reader := socket.start-receiving
  expect-equals 5000 reader.content-size
  reader.drain

  socket = open ((frame 0x02 (payload 5000)) + (frame 0x80 #[])) 496
  reader = socket.start-receiving
  expect-null reader.content-size
  reader.drain
