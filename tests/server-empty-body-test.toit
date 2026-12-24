// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import io
import net

/**
Tests responses with an empty body, like the ones for empty files.
*/

main:
  with-timeout --ms=30_000: test

// Path, expected status code, expected body.
CASES ::= [
  ["/write-from", 200, ""],
  ["/write-from-with-length", 200, ""],
  ["/write-from-flush", 200, ""],
  ["/write-from-twice", 200, "foo"],
  ["/write-empty-string", 200, ""],
  ["/only-length", 200, ""],
  ["/status-and-write-from", 404, ""],
  // The handler announced data, but didn't send any.
  ["/only-length-too-short", 500, null],
  // An error while reading the file must not lead to a successful empty response.
  ["/write-from-throws", 500, null],
  // The handler didn't say what it wants to send.
  ["/nothing", 500, null],
  ["/only-type", 500, null],
]

// Like the reader of an empty file.
class EmptyReader extends io.Reader:
  read_ -> ByteArray?: return null

class FailingReader extends io.Reader:
  read_ -> ByteArray?: throw "** Expect a stack trace here caused by testing"

test:
  network := net.open
  socket := network.tcp-listen 0
  server := http.Server
  server-task := task::
    server.listen socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      path := request.path
      writer.headers.set "X-Test" "yes"
      if path.starts-with "/write-from":
        if path.ends-with "-with-length": writer.headers.set "Content-Length" "0"
        reader/io.Reader := path.ends-with "-throws" ? FailingReader : EmptyReader
        writer.out.write-from reader --flush=(path.ends-with "-flush")
        if path.ends-with "-twice": writer.out.write-from (io.Reader "foo".to-byte-array)
      else if path == "/write-empty-string":
        writer.out.write ""
      else if path == "/only-length":
        writer.headers.set "Content-Length" "0"
      else if path == "/only-length-too-short":
        writer.headers.set "Content-Length" "3"
      else if path == "/status-and-write-from":
        writer.write-headers 404
        writer.out.write-from EmptyReader
      else if path == "/only-type":
        writer.headers.set "Content-Type" "text/plain"
      writer.close

  client := http.Client network
  failures := []
  // The second round makes sure that the connection is still usable.
  2.repeat:
    CASES.do: | entry/List |
      path := entry[0]
      error := catch:
        with-timeout --ms=2_000:
          response := client.get --host="localhost" --port=socket.local-address.port --path=path
          if response.status-code != entry[1]: failures.add "$path: status $response.status-code"
          if entry[2]:
            body := response.body.read-all.to-string
            if body != entry[2]: failures.add "$path: body '$body'"
          else:
            // The server closes the connection after some errors. On Windows, older SDKs
            // then lose the end of the response.
            catch: response.body.drain
          if entry[1] != 500: expect-equals "yes" (response.headers.single "X-Test")
      if error: failures.add "$path: $error"
  expect failures.is-empty --message="$failures"

  client.close
  server-task.cancel
  socket.close
  network.close
