// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import bytes
import io
import log
import monitor
import net
import net.tcp
import tls

import .chunked
import .connection
import .headers
import .request
import .status-codes
import .web-socket

/**
HTTP server.

# Examples
```
import encoding.json
import http
import net

main:
  network := net.open
  // Listen on a free port.
  tcp-socket := network.tcp-listen 0
  print "Server on http://$network.address:$tcp-socket.local-address.port/"
  server := http.Server --max-tasks=5
  server.listen tcp-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
    resource := request.query.resource
    if resource == "/empty":
    else if resource == "/":
      writer.headers.set "Content-Type" "text/html"
      writer.out.write """
        <html>
          <body>
            <p>Hello world</p>
          </body>
        </html>
        """
    else if resource == "/json" and request.method == http.POST:
      decoded := json.decode-stream request.body
      print "Received JSON: $decoded"
    else:
      // When serving other resources based on the path, have a
      // look at `content-type --path=resource` to get the correct
      // content type.
      // Here we just return a 404.
      writer.headers.set "Content-Type" "text/plain"
      writer.write-headers 404
      writer.out.write "Not found\n"
    writer.close
```
*/

/**
An HTTP server.
*/
class Server:
  static DEFAULT-READ-TIMEOUT/Duration ::= Duration --s=30

  /**
  The longest time the server waits for a request.

  Also limits every read from the body of a request. If the client doesn't send
    any data for this time, then the read throws $DEADLINE-EXCEEDED-ERROR.
  */
  read-timeout/Duration

  logger_/log.Logger
  use-tls_/bool ::= false
  certificate_/tls.Certificate? ::= null
  root-certificates_/List ::= []
  signal_/monitor.Signal ::= monitor.Signal
  max-tasks_/int
  task-count_/int := 0
  handling-tasks_/List ::= []  // The tasks that handle a request.
  is-closed_/bool := false
  closing-task_/Task? := null  // The task of the handler that closes the server.

  // The server socket if it was created by the server and needs
  // be closed when the server is closed.
  server-socket_/tcp.ServerSocket? := null

  // For testing.
  call-in-finalizer_/Lambda? := null

  /**
  Constructs an HTTP server with the given $read-timeout and $max-tasks.

  The $max-tasks argument must be tuned to the expected load. More tasks consume
    more memory, but can handle more requests concurrently. If the value is not
    big enough, then browsers will time out when they try to connect to the server.
  */
  constructor --.read-timeout=DEFAULT-READ-TIMEOUT --max-tasks/int=1 --logger=log.default:
    logger_ = logger
    max-tasks_ = max-tasks

  /**
  Variant of $constructor.

  This variant sets up the server to use TLS with the given $certificate.
  */
  constructor.tls
      --.read-timeout=DEFAULT-READ-TIMEOUT
      --max-tasks/int=1
      --logger=log.default
      --certificate/tls.Certificate
      --root-certificates/List=[]:
    logger_ = logger
    use-tls_ = true
    certificate_ = certificate
    root-certificates_ = root-certificates
    max-tasks_ = max-tasks

  /**
  Closes the server.

  If the server is in the process of handling requests, it will
    finish the requests before returning from this method. If this method is
    called by a handler, it only waits for the other requests. In that case
    $(listen network port handler) returns when that handler is done.
  */
  close -> none:
    if is-closed_: return
    // Mark this server as closed. We won't accept any new connections anymore, but
    // still handle existing connections.
    is-closed_ = true
    signal_.raise
    is-handler := handling-tasks_.contains Task.current
    if is-handler: closing-task_ = Task.current
    try:
      // Wait until all tasks are done, except for the current one.
      signal_.wait: handling-tasks_.size == (is-handler ? 1 : 0)
    finally:
      close-server-socket_

  close-server-socket_ -> none:
    socket := server-socket_
    server-socket_ = null
    if socket: socket.close

  /** Whether this server has been closed. */
  is-closed -> bool:
    return is-closed_

  /**
  Sets up an HTTP server on the given $network and port.
  Use $(listen server-socket handler) if you want to let the system
    pick a free port.
  The handler is called for each incoming request with two arguments:
    The $Request and a $ResponseWriter.
  */
  listen network/tcp.Interface port/int handler/Lambda -> none:
    server-socket_ = network.tcp-listen port
    try:
      listen server-socket_ handler
    finally:
      // Without this, the port would stay in use after an error or a cancelation.
      close-server-socket_

  /**
  Sets up an HTTP server on the given TCP server socket.
  This variant of server_socket gives you more control over the socket,
    eg. to let the system pick a free port.  See examples/server.toit.
  The handler is called for each incoming request with two arguments:
    The $Request and a $ResponseWriter.

  # Examples
  ```
  import http
  import net
  main:
    network := net.open
    // Listen on a free port.
    tcp_socket := network.tcp_listen 0
    print "Server on http://localhost:$tcp_socket.local_address.port/"
    server := http.Server --max-tasks=5
    server.listen tcp_socket:: | request/http.Request writer/http.ResponseWriter |
      if request.path == "/":
        writer.headers.set "Content-Type" "text/html"
        writer.out.write "<html><body>hello world</body></html>"
      writer.close
  ```
  */
  listen server-socket/tcp.ServerSocket handler/Lambda -> none:
    failures := 0
    while not is-closed_:
      // The clients decide how many connections there are, so there might not be enough
      // memory for all of them. A temporary lack of memory must not end the server.
      exception := catch --unwind=(: not is-out-of-memory_ it or (not is-closed_ and ++failures > MAX-MEMORY-FAILURES_)):
        accept-connection_ server-socket handler
      if exception:
        if not is-closed_: wait-for-memory_
      else:
        failures = 0
    // If a handler closed the server, let it finish its response. The program might
    // end when this method returns.
    signal_.wait: not closing-task_

  // How often in a row the server may run out of memory while it accepts a connection. If
  // there is still not enough memory then, trying again would only keep other tasks from
  // releasing some.
  static MAX-MEMORY-FAILURES_ ::= 100

  // Waits until a connection has ended, or for a short time.
  wait-for-memory_ -> none:
    count := task-count_
    timeout := catch: with-timeout --ms=500: signal_.wait: task-count_ < count or is-closed_
    // Without memory for the timeout wait for a connection. There is nothing to wait
    // for if there isn't any; yield so other tasks get a chance to free memory.
    if is-out-of-memory_ timeout:
      if count > 0:
        catch: signal_.wait: task-count_ < count or is-closed_
      else:
        yield

  static is-out-of-memory_ exception -> bool:
    return exception == "OUT_OF_MEMORY"
        or exception == "MALLOC_FAILED"
        or exception == "ALLOCATION_FAILED"

  // Waits for a connection and runs it, in a new task if that is allowed.
  accept-connection_ server-socket/tcp.ServerSocket handler/Lambda -> none:
    // Reserve the task we might start.
    signal_.wait: task-count_ < max-tasks_
    task-count_++
    // Keep track of who needs to release the reserved task and close the socket.
    must-release-reserved-task := true
    accepted/tcp.Socket? := null
    socket/tcp.Socket? := null
    connection/Connection? := null
    try:  // A try to ensure that we release the reserved task if necessary.
      if is-closed_: return
      catch --unwind=(: not is-closed_):
        accepted = server-socket.accept
      if not accepted: return

      socket = accepted
      address/net.SocketAddress? := null
      // The peer may reset the connection between the accept and the first
      // read (connect scans, aborted clients, ...), in which case
      // `peer-address` throws on host.
      peer-address-error := catch:
        address = socket.peer-address
      if peer-address-error:
        logger_.debug "client connection setup failed" --tags={"reason": peer-address-error}
        return

      if use-tls_:
        socket = tls.Socket.server socket
          --certificate=certificate_
          --root-certificates=root-certificates_

      connection = Connection --location=null socket
      logger := logger_.with-tag "peer" address
      logger.debug "client connected"

      // This code can be run in the current task or in a child task.
      active-connection ::= connection
      handle-connection-closure := ::
        try:  // A try to ensure the semaphore is upped in the child task.
          detached := false
          e := catch --trace=(: not is-close-exception_ it and it != DEADLINE-EXCEEDED-ERROR):
            detached = run-connection_ active-connection handler logger
          // Nobody reads from the connection anymore, even if the request
          // wasn't fully read. Does nothing if the socket was detached.
          // Closing may fail if the peer reset the connection.
          critical-do --no-respect-deadline: catch: active-connection.close
          // If there isn't enough memory for the log message, then an exception
          // would end the process.
          catch --unwind=(: not is-out-of-memory_ it):
            close-logger := e ? logger.with-tag "reason" e : logger
            if detached:
              close-logger.debug "client socket detached"
            else:
              close-logger.debug "connection ended"
        finally:
          if closing-task_ == Task.current: closing-task_ = null
          task-count_--
          raise-signal_
      // End of code that can be run in the current task or in a child task.

      // The closure releases the reserved task, so we must not do it here.
      // Only clear the flag once we know the closure will run.
      if max-tasks_ > 1:
        task --background handle-connection-closure
        must-release-reserved-task = false
      else:
        // For the single-task case, just run the connection in the current task.
        must-release-reserved-task = false
        handle-connection-closure.call
    finally:
      // Clean up if the code returned or threw before we entered the
      // `handle-connection-closure` function.
      if must-release-reserved-task:
        task-count_--
        critical-do --no-respect-deadline:
          if connection:
            catch: connection.close
          else if socket:
            catch: socket.close
          // On older SDKs `tls.Socket.close` can throw before closing the
          // underlying TCP socket; ensure the accepted socket is always closed.
          if accepted and accepted != socket:
            catch: accepted.close
        raise-signal_

  // Wakes the tasks that wait for a change of the counts, even if the current task
  // is canceled.
  raise-signal_ -> none:
    critical-do --no-respect-deadline: signal_.raise

  web-socket request/RequestIncoming response-writer/ResponseWriter -> WebSocket?:
    nonce := WebSocket.check-server-upgrade-request_ request response-writer
    if nonce == null: return null
    response-writer.write-headers STATUS-SWITCHING-PROTOCOLS
    return WebSocket response-writer.detach --no-client

  // Returns true if the connection was detached, false if it was closed.
  run-connection_ connection/Connection handler/Lambda logger/log.Logger -> bool:
    try:
      return handle-requests_ connection handler logger
    finally:
      handling-tasks_.remove Task.current
      raise-signal_

  handle-requests_ connection/Connection handler/Lambda logger/log.Logger -> bool:
    if call-in-finalizer_: connection.call-in-finalizer_ = call-in-finalizer_
    connection.read-timeout_ = read-timeout
    while not is-closed_:
      request/RequestIncoming? := null
      with-timeout read-timeout:
        request = connection.read-request
      if is-closed_: return false
      if not request: return false  // Client closed connection.
      // From here on 'close' waits for this request. If the connection ends or
      // the task unwinds, then the caller removes the task again.
      handling-tasks_.add Task.current
      request-logger := logger
      if request.method != "GET":
        request-logger = request-logger.with-tag "method" request.method
      request-logger = request-logger.with-tag "path" request.path
      request-logger.debug "incoming request"
      writer ::= ResponseWriter connection request request-logger
      // The client might wait for us to close the connection. Don't keep the task
      // busy until the read-timeout.
      is-last := Connection.is-last-message_ request.version request.headers
      if is-last: writer.headers.set "Connection" "close"
      unwind-block := : | exception |
        // If there's an error we can either send a 500 error message or close
        // the connection.  This depends on whether we had already sent the
        // headers - can't send a 500 if we already sent a success header.
        closed := writer.close-on-exception_ "Internal Server error - $exception"
        closed   // Unwind if the connection is dead.
      if request.method == "HEAD":
        writer.write-headers STATUS-METHOD-NOT-ALLOWED --message="HEAD not implemented"
      else:
        catch --trace --unwind=unwind-block:
          handler.call request writer  // Calls the block passed to listen.
      if writer.detached_: return true
      writer.close
      if not connection.is-open_: return false
      // Skip what the handler didn't read of the request. If we just closed the
      // connection, then a client that is still sending would get a connection
      // reset instead of the response. The timeout makes sure that 'close' doesn't
      // wait for it forever.
      with-timeout read-timeout: request.body.drain
      if is-last: return false
      handling-tasks_.remove Task.current
      raise-signal_
    return false

class ResponseWriter extends Object with io.OutMixin:
  static VERSION ::= "HTTP/1.1"

  connection_/Connection? := null
  request_/RequestIncoming
  logger_/log.Logger
  headers_/Headers
  body-writer_/io.CloseableWriter? := null
  content-length_/int? := null
  detached_/bool := false
  out_/ResponseOut_? := null

  constructor .connection_ .request_ .logger_:
    headers_ = Headers

  out -> io.Writer:
    result := out_
    if not result:
      result = ResponseOut_ this
      out_ = result
    return result

  mark-writer-closed_ -> none:
    if out_: out_.mark-closed_

  headers -> Headers:
    if body-writer_: throw "headers already written"
    return headers_

  write-headers status-code/int --message/string?=null:
    if body-writer_: throw "headers already written"
    // These responses end after the headers. The client would take a body for
    // the start of the next response.
    has-body := status-code != STATUS-NO-CONTENT
        and status-code != 304
        and not is-information-status-code status-code
        and request_.method != "HEAD"
    write-headers_
        status-code
        --message=message
        --content-length=null
        --has-body=has-body

  /**
  Deprecated. Use $(out).write instead.
  */
  write data/io.Data:
    out.write data

  try-write_ data/io.Data from/int to/int -> int:
    write-headers_ STATUS-OK --message=null --content-length=null --has-body=true
    return body-writer_.try-write data from to

  write-headers_ status-code/int --message/string? --content-length/int? --has-body/bool:
    if body-writer_: return
    // Keep track of the content length, so we can report an error if not enough
    // data is written.
    if not has-body:
      content-length_ = null
    else if content-length:
      content-length_ = content-length
    else if headers.contains "Content-Length":
      content-length_ = int.parse (headers.single "Content-Length")
    body-writer_ = connection_.send-headers
        "$VERSION $status-code $(message or (status-message status-code))\r\n"
        headers
        --is-client-request=false
        --content-length=content-length
        --has-body=has-body
        // The length in a 304 response is the one of the resource.
        --omit-length=(status-code == 304)

  /**
  Redirects the request to the given $location.

  Neither $write-headers_ nor any write to $out must have happened.
  */
  redirect status-code/int location/string --message/string?=null --body/string?=null -> none:
    headers.set "Location" location
    if body and body.size > 0:
      write-headers_ status-code --message=message --content-length=body.size --has-body=true
      body-writer_.write body
    else:
      write-headers_ status-code --message=message --content-length=null --has-body=false

  // Returns true if the connection was closed due to an error.
  close-on-exception_ message/string -> bool:
    logger_.info message
    if not connection_ or not connection_.is-open_:
      // The connection already died (typically the peer went away while
      // we were writing the headers). Nothing more we can do.
      return true
    if body-writer_:
      // We already sent a good response code, but then something went
      // wrong.  Hard close (RST) the connection to signal to the other end
      // that we failed.
      connection_.close
      connection_ = null
      return true
    else:
      // We don't have a body writer, so perhaps we didn't send a response
      // yet.  Send a 500 to indicate an internal server error.
      write-headers_ STATUS-INTERNAL-SERVER-ERROR
          --message=message
          --content-length=null
          --has-body=false
      return false

  /**
  Closes the response.

  This method is automatically called after the block if the
    user's router did not call it.

  If nothing was written, and neither $write-headers nor $redirect was called, then
    the client gets an internal server error (500). To send an empty response, write
    empty data, or set the "Content-Length" header to 0.
  */
  close -> none:
    mark-writer-closed_
    if not connection_ or not connection_.is-open_:
      // The connection already died (typically the peer went away while
      // we were writing the headers). Nothing more we can do.
      return
    if body-writer_:
      too-little := content-length_ ? (body-writer_.processed < content-length_) : false
      body-writer_.close
      if too-little:
        // This is typically the case if the user's code set a Content-Length
        // header, but then didn't write enough data.
        // Will hard close the connection.
        close-on-exception_ "Not enough data produced by server"
        return
    else if (headers_.single "Content-Length") == "0":
      // The empty body is intended, for example because the server sends an empty file.
      write-headers_ STATUS-OK --message=null --content-length=null --has-body=false
    else:
      // Nothing was written, yet we are already closing.  This indicates
      // We return a 500 error code and log the issue.  We don't need to close
      // the connection.
      write-headers_ STATUS-INTERNAL-SERVER-ERROR
          --message=null
          --content-length=null
          --has-body=false
      logger_.info "Returned from router without any data for the client"

  detach -> tcp.Socket:
    if not connection_: throw "ALREADY_CLOSED"
    socket := connection_.detach
    detached_ = true
    connection_ = null
    mark-writer-closed_
    return socket

class ResponseOut_ extends io.Writer:
  response-writer_/ResponseWriter

  constructor .response-writer_:

  try-write_ data/io.Data from/int to/int -> int:
    return response-writer_.try-write_ data from to

  write-from reader/io.Reader --flush/bool=false -> none:
    super reader --flush=flush
    // The reader might not have had any data, for example for an empty file. Make sure
    // that the headers are sent, so that the empty response isn't taken for a mistake
    // of the handler.
    if processed == 0: write #[]
