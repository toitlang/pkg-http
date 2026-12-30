// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io

import .connection

/**
This is an adapter that converts a chunked stream (RFC 2616) to a stream of
  just the payload bytes. It takes an $io.Reader as a constructor argument,
  and acts like an $io.Reader.

Deprecated for public use. Use the type $io.Reader instead.
This class will be made private in the future.
*/
class ChunkedReader extends ChunkedReader_:
  constructor connection/Connection reader/io.Reader:
    super connection reader

/**
This is an adapter that converts a chunked stream (RFC 2616) to a stream of
  just the payload bytes. It takes an $io.Reader as a constructor argument,
  and acts like an $io.Reader.
*/
class ChunkedReader_ extends io.Reader:
  // The maximum size of the line with the length of a chunk.
  static MAX-CHUNK-LINE-SIZE_ ::= 1024

  connection_/Connection? := null
  reader_/io.Reader? := ?
  // How much more raw data we are waiting for before the next size line.
  // Negative if the format was invalid. We then don't know where the body ends.
  left-in-chunk_ := 0

  constructor .connection_ .reader_:

  /**
  Returns the underlying reader, which may have buffered up data.

  The ChunkedReader is unusable after a called to $detach-reader.

  Deprecated.
  */
  // TODO(florian): remove already now?
  detach-reader -> io.Reader:
    r := reader_
    reader_ = null
    return r

  read_ -> ByteArray?:
    if not connection_: return null
    return connection_.with-read-timeout_: read-chunk_

  read-chunk_ -> ByteArray?:
    while true:
      if not connection_:
        return null
      if left-in-chunk_ < 0: protocol-error_
      if left-in-chunk_ > 0:
        result := reader_.read --max-size=left-in-chunk_
        if not result: throw io.Reader.UNEXPECTED-END-OF-READER
        left-in-chunk_ -= result.size
        if left-in-chunk_ == 0:
          expect_ '\r'
          expect_ '\n'
        return result

      raw-length := read-line_ --end=(reader_.processed + MAX-CHUNK-LINE-SIZE_)
      // Invalid until the size (and the end of the body) is parsed. Everything below can
      // throw, for example the conversion to a string.
      left-in-chunk_ = -1
      expect_ '\n'

      length := raw-length.to-string
      extension := length.index-of ";"
      if extension >= 0: length = length[..extension].trim
      if length.is-empty: protocol-error_
      length.do:
        if not '0' <= it <= '9' and not 'a' <= it <= 'f' and not 'A' <= it <= 'F':
          protocol-error_
      size := int.parse length --radix=16 --if-error=: protocol-error_

      // End is indicated by a zero hex length.
      if size == 0:
        // Consume optional trailers through the empty line. Trailers don't
        // change the framing or the headers already exposed to the caller.
        end := reader_.processed + Connection.MAX-HEADER-SIZE
        while true:
          trailer := read-line_ --end=end
          expect_ '\n'
          if trailer.is-empty: break
        connection_.reading-done_ this
        connection_ = null
      left-in-chunk_ = size

  // Reads up to the next '\r', and skips it.
  read-line_ --end/int -> ByteArray:
    line := reader_.read-bytes (Connection.find-delimiter_ reader_ '\r' --end=end)
    reader_.skip 1
    return line

  expect_ byte/int:
    b := reader_.peek-byte 0
    if b != byte: protocol-error_
    reader_.skip 1

  // Makes sure that all following reads throw as well. Otherwise, the rest of
  // the body could be mistaken for the next request.
  protocol-error_ -> none:
    left-in-chunk_ = -1
    throw "PROTOCOL_ERROR"

/**
Deprecated for public use. Use the type $io.CloseableWriter instead.
This class will be made private in the future.
*/
class ChunkedWriter extends ChunkedWriter_:
  constructor connection/Connection writer/io.Writer:
      super connection writer

class ChunkedWriter_ extends io.CloseableWriter:
  static CRLF_ ::= "\r\n"
  // Chunks of up to this size are copied, so that they can be sent with a single
  // write. Every write leads to a packet, and with TLS to a record, of its own.
  static MAX-COPY-SIZE_ ::= 1024

  connection_/Connection? := null
  writer_/io.Writer

  constructor .connection_ .writer_:

  // We don't know the amount of data ahead of time, so it may already be done.
  is-done_ -> bool:
    return true

  try-write_ data/io.Data from/int to/int -> int:
    size := to - from
    if size == 0: return 0
    header := "$(%x size)\r\n"
    if size <= MAX-COPY-SIZE_:
      chunk := ByteArray header.size + size + 2
      chunk.replace 0 header
      data.write-to-byte-array chunk --at=header.size from to
      chunk.replace (header.size + size) CRLF_
      writer_.write chunk
      return size
    writer_.write header
    writer_.write data from to  // Always writes all data.
    // Once we've sent the data, the other side might conclude that
    // they have gotten everything they need, so we don't want to throw
    // an exception on writing the final CRLF.
    catch: writer_.write CRLF_
    return size

  close_ -> none:
    if not connection_: return
    // Once we've sent the last chunk, the remaining transmitted information
    // is redundant, so we don't want to throw exceptions if the other side
    // closes the connection at this point.
    catch:
      writer_.write "0\r\n\r\n"
    connection_.writing-done_ this
    connection_ = null
