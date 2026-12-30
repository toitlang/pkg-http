// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io
import net
import net.tcp

import .chunked
import .client
import .headers
import .request
import .response
import .status-codes

class Connection:
  /**
  The maximum size of the first line and the headers of a message.

  Without a limit, a peer could fill the memory of the device.
  */
  static MAX-HEADER-SIZE ::= 16 * 1024
  /**
  The maximum number of headers of a message.

  A short header needs several times its size in memory.
  */
  static MAX-HEADER-COUNT ::= 100

  socket_/tcp.Socket? := null
  host_/string?
  location_/ParsedUri_? := null
  // These are writers and readers that have been given to API users.
  current-writer_/io.CloseableWriter? := null
  current-reader_/io.Reader? := null
  write-closed_ := false
  // The longest time a read of a message body may take. Null for no limit.
  read-timeout_/Duration? := null

  // For testing.
  call-in-finalizer_/Lambda? := null

  constructor .socket_ --location/ParsedUri_? --host/string?=null:
    host_ = host
    location_ = location
    add-finalizer this:: this.finalize_

  new-request method/string path/string headers/Headers?=null -> RequestOutgoing:
    headers = headers ? headers.copy : Headers
    if current-reader_ or current-writer_: throw "Previous request not completed"
    return RequestOutgoing.private_ this method path headers

  is-open_ -> bool:
    return socket_ != null

  close -> none:
    if not socket_: return
    socket := socket_
    writer := current-writer_
    // Release ownership before closing a transport that may throw.
    socket_ = null
    remove-finalizer this
    write-closed_ = true
    current-reader_ = null
    current-writer_ = null
    try:
      socket.close
    finally:
      if writer: writer.close

  finalize_:
    // TODO: We should somehow warn people that they forgot to close the
    // connection.  It releases the memory earlier than relying on the
    // finalizer, so it can avoid some out-of-memory situations.
    if call-in-finalizer_ and socket_: call-in-finalizer_.call this
    close


  /**
  Deprecated.
  */
  drain -> none:
    drain_

  // Finishes the previous exchange, so that the connection can be reused.
  // Closes the connection if that isn't possible.
  drain_ -> none:
    // If a request body wasn't completed, then the peer would take the next
    // request for the rest of the body. Completing the body would make the peer
    // accept a truncated one.
    // A body of unknown length only ends when the peer closes the connection, so
    // there is nothing to gain from waiting for it.
    if write-closed_ or current-writer_ or current-reader_ is UnknownContentLengthReader_:
      close
      return
    if current-reader_:
      current-reader_.drain
      current-reader_ = null

  /**
  Indicates to the other side that we won't be writing any more on this
    connection.  On TCP this means sending a FIN packet.
  If we are not currently reading from the connection the connection is
    completely closed.  Otherwise the connection will be closed on completing
    the current read.

  Deprecated.
  */
  close-write -> none:
    close-write_

  /**
  Indicates to the other side that we won't be writing any more on this
    connection.  On TCP this means sending a FIN packet.
  If we are not currently reading from the connection the connection is
    completely closed.  Otherwise the connection will be closed on completing
    the current read.
  */
  close-write_ -> none:
    if not current-reader_:
      close
    else if socket_:
      success := false
      try:
        socket_.out.close
        write-closed_ = true
        success = true
      finally:
        if not success:
          catch: close

  /**
  Sends the given $headers.

  If $content-length is not given, it will be extracted from the headers.
  If neither $content-length nor a Content-Length header is given, the body
    will be sent in a chunked way.

  If both $content-length and a Content-Length header is given, they must
    match.

  If $has-body is false, then a Content-Length of 0 is sent, unless this is a
    connection upgrade or $omit-length is true.
  */
  send-headers -> io.CloseableWriter
      status/string headers/Headers
      --is-client-request/bool
      --content-length/int?
      --has-body/bool
      --omit-length/bool=false:
    writer := socket_.out
    if current-writer_: throw "Previous request not completed"
    body-writer/io.CloseableWriter := ?
    needs-to-write-chunked-header := false

    if has-body:
      content-length-header := headers.single "Content-Length"
      if content-length-header:
        header-length := int.parse content-length-header
        if not content-length: content-length = header-length
        if content-length != header-length:
          throw "Content-Length header ($header-length) does not match content length ($content-length)"
      else if content-length:
        headers.set "Content-Length" "$content-length"

      if content-length:
        body-writer = ContentLengthWriter_ this writer content-length
      else:
        needs-to-write-chunked-header = true
        body-writer = ChunkedWriter_ this writer
    else:
      // Return a writer that doesn't accept any data.
      body-writer = ContentLengthWriter_ this writer 0
      if not omit-length and not headers.matches "Connection" "Upgrade":
        headers.set "Content-Length" "0"

    // Set this before doing blocking operations on the socket, so that we
    // don't let another task start another request on the same connection.
    if has-body: current-writer_ = body-writer

    headers-written := false
    no-delay-restored := false
    try:
      set-no-delay_ false
      // Every write to the socket is expensive. With TLS, each of them is encrypted
      // and sent as a record of its own.
      buffer := io.Buffer
      buffer.write status
      headers.write-to buffer
      if is-client-request and host_:
        buffer.write "Host: $host_\r\n"
      if needs-to-write-chunked-header:
        buffer.write "Transfer-Encoding: chunked\r\n"
      buffer.write "\r\n"
      writer.write buffer.backing-array 0 buffer.size
      headers-written = true
    finally:
      // The TCP_NODELAY setter can throw if the peer has gone away. The nested
      // finally ensures that we still close while its exception propagates.
      try:
        if headers-written:
          set-no-delay_ true
          no-delay-restored = true
      finally:
        // A partial header or a failed TCP_NODELAY restoration makes the
        // connection unusable. Closing also resets $current-writer_.
        if not headers-written or
            not no-delay-restored:
          close

    return body-writer

  set-no-delay_ value/bool -> none:
    exception := catch --unwind=(: it != "Invalid argument"):
      socket_.no-delay = value
    // macOS rejects socket options with EINVAL once the peer has reset the
    // connection. Report that as a close, so that clients can retry.
    if exception: throw "Connection closed"

  // Gets the next request from the client. If the client closes the
  // connection, returns null.
  read-request -> RequestIncoming?:
    // In theory HTTP/1.1 can support pipelining, but it causes issues
    // with many servers, so nobody uses it.
    if current-reader_: throw "Previous response not completed"
    if not socket_: return null

    reader := socket_.in

    if not reader.try-ensure-buffered 1:
      if write-closed_: close
      return null
    end := reader.processed + MAX-HEADER-SIZE
    method := read-header-part_ ' ' --end=end
    path := read-header-part_ ' ' --end=end
    version := read-header-part_ '\r' --end=end
    if reader.read-byte != '\n': throw "FORMAT_ERROR"

    headers := read-headers_ --end=end
    content-length := read-content-length_ headers
    current-reader_ = body-reader_ headers --request=true content-length

    body-reader := current-reader_ or ContentLengthReader_ this reader 0
    return RequestIncoming.private_ this body-reader method path version headers

  detach -> tcp.Socket:
    if not socket_: throw "ALREADY_CLOSED"
    socket := socket_
    socket_ = null
    remove-finalizer this
    return socket

  read-response --request-method/string?=null -> Response:
    reader := socket_.in
    if current-reader_: throw "Previous response not completed"
    headers := null
    success := false
    try:
      while true:
        end := reader.processed + MAX-HEADER-SIZE
        version := read-header-part_ ' ' --end=end
        status-code := int.parse (read-header-part_ ' ' --end=end)
        status-message := read-header-part_ '\r' --end=end
        if reader.read-byte != '\n': throw "FORMAT_ERROR"

        headers = read-headers_ --end=end
        if is-information-status-code status-code and status-code != STATUS-SWITCHING-PROTOCOLS:
          continue
        content-length := read-content-length_ headers
        current-reader_ = request-method == "HEAD"
            ? null
            : (body-reader_ headers --request=false --status-code=status-code content-length)

        body-reader := current-reader_ or ContentLengthReader_ this reader 0
        // The server closes the connection after this response, so we can't send
        // another request. Free the resources as soon as the body has been read.
        if status-code != STATUS-SWITCHING-PROTOCOLS and is-last-message_ version headers:
          if current-reader_: write-closed_ = true
          else: close
        success = true
        return Response this version status-code status-message headers body-reader

    finally:
      if not success:
        close

  // Whether the sender of a message with the given $version and $headers wants the
  // connection to be closed after this exchange.
  static is-last-message_ version/string headers/Headers -> bool:
    // Before HTTP/1.1, connections were only kept open on request.
    is-last := version == "HTTP/1.0"
    values := headers.get "Connection"
    if values:
      values.do: | value/string |
        (value.split ",").do: | token/string |
          option := token.trim.to-ascii-lower
          if option == "close": return true
          if option == "keep-alive": is-last = false
    return is-last

  read-content-length_ headers/Headers -> int?:
    values := headers.get "Content-Length"
    if not values: return null
    // Reject ambiguous framing rather than letting a peer or proxy disagree
    // with us about where the next message starts.
    if values.size != 1 or headers.contains "Transfer-Encoding":
      throw "INVALID_CONTENT_LENGTH"
    value := values[0].trim
    if value.is-empty: throw "INVALID_CONTENT_LENGTH"
    value.do:
      if not '0' <= it <= '9': throw "INVALID_CONTENT_LENGTH"
    return int.parse value

  body-reader_ headers/Headers --request/bool --status-code/int?=null content-length/int? -> io.Reader?:
    reader := socket_.in
    if not request and (is-information-status-code status-code
        or status-code == STATUS-NO-CONTENT
        or status-code == 304):
      return null
    if content-length:
      if content-length == 0: return null  // No read is needed to drain this response.
      return ContentLengthReader_ this reader content-length

    // The only transfer encodings we support are 'identity' and 'chunked',
    // which are both required by HTTP/1.1.
    T-E ::= "Transfer-Encoding"
    if headers.single T-E:
      if headers.matches T-E "chunked":
        return ChunkedReader_ this reader
      else if not headers.matches T-E "identity":
        throw "No support for $T-E: $(headers.single T-E)"

    if request:
      // For requests (we are the server) a missing Content-Length means a zero
      // length body. We return a null reader, which means
      // the user does not need to drain the response.
      return null

    // If there is no Content-Length field (and we are not using chunked
    // transfer-encoding) we just don't know the size of the transfer.
    // The server will indicate the end by closing.  TODO: Distinguish
    // between FIN closes and RST closes so we can know whether the
    // transfer succeeded.  Incidentally this also means the connection
    // can't be reused, but that should happen automatically because it
    // is closed.
    return UnknownContentLengthReader_ this reader

  // Optional whitespace is spaces and tabs.
  is-whitespace_ char:
    return char == ' ' or char == '\t'

  // Reads up to the $delimiter, and skips it. Throws if there is no delimiter
  // before the reader has processed $end bytes.
  read-header-part_ delimiter/int --end/int -> string:
    reader := socket_.in
    size := find-delimiter_ reader delimiter --end=end
    result := reader.read-string size
    reader.skip 1
    return result

  static find-delimiter_ reader/io.Reader delimiter/int --end/int -> int:
    max-size := end - reader.processed
    index := reader.index-of delimiter --to=max-size
    if index >= 0: return index
    // Tell a message that is too large from a closed connection.
    if max-size <= 0 or reader.is-buffered max-size: throw "HEADER_TOO_LARGE"
    throw io.Reader.UNEXPECTED-END-OF-READER

  read-headers_ --end/int:
    reader := socket_.in
    headers := Headers
    count := 0

    while (reader.peek-byte 0) != '\r':
      if is-whitespace_ (reader.peek-byte 0):
        // Line folded headers are deprecated in RFC 7230 and we don't support
        // them.
        throw "FOLDED_HEADER"
      if count++ == MAX-HEADER-COUNT: throw "TOO_MANY_HEADERS"
      key := read-header-part_ ':' --end=end

      while is-whitespace_ (reader.peek-byte 0): reader.skip 1

      value := read-header-part_ '\r' --end=end
      if reader.read-byte != '\n': throw "FORMAT_ERROR"

      headers.add key value

    reader.skip 1
    if reader.read-byte != '\n': throw "FORMAT_ERROR"

    return headers

  // Calls the $block, which reads from the socket. Throws if it takes longer than
  // the read-timeout.
  with-read-timeout_ [block] -> any:
    if not read-timeout_: return block.call
    with-timeout read-timeout_: return block.call
    unreachable

  reading-done_ reader/io.Reader:
    if current-reader_:
      if reader != current-reader_: throw "Read from reader that was already done"
      current-reader_ = null
      if write-closed_: close

  writing-done_ writer/io.Writer:
    if current-writer_:
      if writer != current-writer_: throw "Close of a writer that was already done"
      current-writer_ = null

/**
Deprecated for public use. Use the type $io.Reader instead.
This class will be made private in the future.
*/
class ContentLengthReader extends ContentLengthReader_:
  constructor connection/Connection reader/io.Reader size/int:
    super connection reader size

class ContentLengthReader_ extends io.Reader:
  connection_/Connection
  reader_/io.Reader
  read-from-wrapped_/int := 0

  content-size/int

  constructor .connection_ .reader_ .content-size:

  /**
  Deprecated. Use $content-size instead.
  */
  content-length -> int:
    return content-size

  read_ -> ByteArray?:
    if read-from-wrapped_ >= content-size:
      connection_.reading-done_ this
      return null
    data := connection_.with-read-timeout_:
      reader_.read --max-size=(content-size - read-from-wrapped_)
    if not data:
      connection_.close
      throw io.Reader.UNEXPECTED-END-OF-READER
    read-from-wrapped_ += data.size
    return data

/**
Deprecated for public use. Use the type $io.Reader instead.
This class will be made private in the future.
*/
class UnknownContentLengthReader extends UnknownContentLengthReader_:
  constructor connection/Connection reader/io.Reader:
    super connection reader

class UnknownContentLengthReader_ extends io.Reader:
  connection_/Connection
  reader_/io.Reader

  constructor .connection_ .reader_:

  read_ -> ByteArray?:
    data := reader_.read
    if not data:
      connection_.close  // After an unknown content length the connection must close.
      return null
    return data

/**
Deprecated for public use. Use the type $io.CloseableWriter instead.
*/
interface BodyWriter:
  write data -> int
  is-done -> bool
  close -> none

/**
Deprecated for public use. Use the type $io.CloseableWriter instead.
This class will be made private in the future.
*/
class ContentLengthWriter extends ContentLengthWriter_:
  constructor connection/Connection writer/io.Writer content-length/int:
    super connection writer content-length

class ContentLengthWriter_ extends io.CloseableWriter implements BodyWriter:
  connection_/Connection? := null
  writer_/io.Writer
  content-length_/int := ?
  written-to-wrapped_/int := 0

  constructor .connection_ .writer_ .content-length_:

  is-done -> bool:
    return written-to-wrapped_ >= content-length_

  try-write_ data/io.Data from/int to/int -> int:
    if to - from > content-length_ - written-to-wrapped_:
      throw "TOO_MUCH_WRITTEN"
    result := writer_.try-write data from to
    written-to-wrapped_ += result
    return result

  close_ -> none:
    if connection_:
      connection_.writing-done_ this
    connection_ = null

is-close-exception_ exception -> bool:
  return exception == io.Reader.UNEXPECTED-END-OF-READER
      or exception == "Broken pipe"
      or exception == "Connection reset by peer"
      or exception == "NOT_CONNECTED"
      or exception == "Connection closed"
      or (exception is string and exception.contains "connection was aborted")
      or (exception is string and exception.contains "connection was forcibly closed")
