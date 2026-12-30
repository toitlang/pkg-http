// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import net
import net.tcp
import system

/**
Tests that the client and the server close the connection after an exchange if
  the peer asked for it.
*/

main:
  network := net.open
  with-timeout --ms=20_000:
    test-client network
    test-server network
  network.close

test-client network/net.Client:
  [
    ["HTTP/1.1", "Connection: close\r\n", false],
    ["HTTP/1.1", "Connection: foo, Close\r\n", false],
    ["HTTP/1.0", "", false],
    ["HTTP/1.0", "Connection: keep-alive\r\n", true],
    ["HTTP/1.1", "Connection: keep-alive\r\n", true],
    ["HTTP/1.1", "", true],
  ].do: | entry/List |
    ["", "x"].do: | body/string |
      check-client network entry[0] entry[1] body --reuses=entry[2]

check-client network/net.Client version/string header/string body/string --reuses/bool:
  server-socket := network.tcp-listen 0
  connections := 0
  server := task --background::
    while true:
      accepted := server-socket.accept
      if not accepted: continue  // Released SDKs return null now and then.
      socket := accepted as tcp.Socket
      connections++
      task --background::
        catch:
          while true:
            while socket.in.read-line != "": null
            socket.out.write "$version 200 OK\r\nContent-Length: $body.size\r\n$header\r\n$body"
            if not reuses:
              socket.out.close
              socket.in.drain
              socket.close
              break
  client := http.Client network
  2.repeat:
    // POST requests aren't retried if a reused connection was closed.
    response := client.post #[] --host="localhost" --port=server-socket.local-address.port
    expect-equals body (response.body.read-all.to-string)
    expect-equals reuses client.connection_.is-open_
    sleep --ms=10
  expect-equals (reuses ? 1 : 2) connections
  client.close
  server.cancel
  server-socket.close

test-server network/net.Client:
  server-socket := network.tcp-listen 0
  server := http.Server
  server-task := task --background::
    server.listen server-socket:: | request/http.RequestIncoming writer/http.ResponseWriter |
      request.body.read-all
      writer.out.write "hello"
  [
    ["HTTP/1.1", "Connection: close\r\n", true],
    ["HTTP/1.0", "", true],
    ["HTTP/1.0", "Connection: keep-alive\r\n", false],
    ["HTTP/1.1", "", false],
  ].do: | entry/List |
    socket := network.tcp-connect "localhost" server-socket.local-address.port
    socket.out.write "GET / $entry[0]\r\n$entry[1]\r\n"
    closes := false
    data := #[]
    catch:
      with-timeout --ms=500:
        while chunk := socket.in.read: data += chunk
        closes = true
    expect-equals entry[2] closes
    // On Windows, SDKs before v2.0.0-alpha.199 can discard data that wasn't sent yet
    // when the server closes the connection right after writing the response.
    is-old-windows := system.platform == system.PLATFORM-WINDOWS and
        system.vm-sdk-version.starts-with "v2.0.0-alpha.1"
    if not (entry[2] and is-old-windows):
      expect (data.to-string.contains "hello")
      expect-equals entry[2] (data.to-string.contains "Connection: close\r\n")
    socket.close
  server-task.cancel
  server-socket.close
