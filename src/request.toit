// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import encoding.url
import io

import .headers
import .chunked
import .response
import .connection

/**
Legacy interface for older code.
*/
abstract class Request:
  abstract method -> string
  abstract path -> string
  abstract headers -> Headers
  abstract body -> io.Reader?
  body= value/io.Reader: throw "NOT_IMPLEMENTED"
  send -> Response: throw "NOT_IMPLEMENTED"
  content-length -> int?: throw "NOT_IMPLEMENTED"
  abstract drain -> none

/// Outgoing request to an HTTP server, we are acting like a client.
class RequestOutgoing extends Request:
  connection_/Connection := ?

  method/string
  path/string
  headers/Headers

  /**
  The body of the outgoing request.
  Assign to this to give the outgoing request a body to write something to the
    server.
  This is especially useful for POST requests, which often contain
    uploaded data.  The body should be set before calling the $send
    method.
  */
  body/io.Reader? := null

  constructor.private_ .connection_ .method .path .headers:

  send -> Response:
    has-body := body != null
    content-length := has-body ? body.content-size : null
    slash := (path.starts-with "/") ? "" : "/"
    body-writer := connection_.send-headers
        "$method $slash$path HTTP/1.1\r\n"
        headers
        --is-client-request=true
        --content-length=content-length
        --has-body=has-body
    success := false
    try:
      if body:
        while data := body.read:
          body-writer.write data
        if body-writer is ContentLengthWriter_ and not (body-writer as ContentLengthWriter_).is-done:
          throw "TOO_LITTLE_WRITTEN"
      body-writer.close
      success = true
    finally:
      // The peer still waits for the rest of the body, so the connection can't be
      // used for anything else.
      if not success: connection_.close
    return connection_.read-response --request-method=method

  drain: body.drain

/// Incoming request from an HTTP client like a browser, we are the server.
class RequestIncoming extends Request:
  connection_/Connection := ?

  /// The HTTP method, usually "GET" or "POST".
  method/string
  /// The full path of the request, eg. "/page?id=123".
  path/string
  /// The parsed version of the path.  For routing purposes use query.resource.
  query_/url.QueryString? := null
  headers/Headers
  /// The HTTP version.
  version/string

  /**
  Read from this to get any data from the client, eg from a POST
    request.
  */
  body/io.Reader

  constructor.private_ .connection_ .body .method .path .version .headers:

  query -> url.QueryString:
    if not query_:
      query_ = url.QueryString.parse path
    return query_

  /**
  The length of the body, if known.
  */
  content-length -> int?:
    return body.content-size

  drain:
    body.drain
