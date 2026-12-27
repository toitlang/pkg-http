// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io

/**
A buffer that consists of several small byte arrays.

An $io.Buffer needs a contiguous block of memory for all its data, and a second one
  while it grows. On embedded devices there is often enough memory for the data, but
  not in one block.
*/
class PiecesBuffer_ extends io.Writer:
  // Four byte arrays of this size fit into a page of the Toit heap.
  static PIECE-SIZE ::= 1000

  // All pieces are full, except for the last one.
  pieces_/List ::= []
  size/int := 0

  /** Returns a new reader for the data. It must not be used while data is added. */
  reader -> io.Reader:
    return PiecesReader_ this

  // Much faster than the inherited method. The JSON encoder writes many single bytes.
  write-byte value/int --flush/bool=false -> none:
    used := size % PIECE-SIZE
    if used == 0: pieces_.add (ByteArray PIECE-SIZE)
    pieces_.last[used] = value
    size++

  try-write_ data/io.Data from/int to/int -> int:
    // Always writes everything. Otherwise the caller would yield before writing the
    // rest, and other tasks could change the object that is being encoded.
    pos := from
    while pos < to:
      used := size % PIECE-SIZE
      if used == 0: pieces_.add (ByteArray PIECE-SIZE)
      count := min (to - pos) (PIECE-SIZE - used)
      data.write-to-byte-array pieces_.last --at=used pos (pos + count)
      size += count
      pos += count
    return to - from

class PiecesReader_ extends io.Reader:
  buffer_/PiecesBuffer_
  index_/int := 0

  constructor .buffer_:

  content-size -> int:
    return buffer_.size

  read_ -> ByteArray?:
    start := index_ * PiecesBuffer_.PIECE-SIZE
    if start >= buffer_.size: return null
    piece/ByteArray := buffer_.pieces_[index_++]
    return piece[..min piece.size (buffer_.size - start)]
