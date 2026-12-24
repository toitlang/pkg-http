// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/TESTS_LICENSE file.

import expect show *
import http
import log
import monitor
import net
import net.tcp

/**
Tests that a server releases its port and wakes tasks that wait in
  $http.Server.close if one of its tasks is canceled.
*/

LOGGER ::= log.default.with-level log.FATAL-LEVEL

main:
  network := net.open
  with-timeout --ms=20_000:
    test-cancel-listen network
    test-timeout-in-close network
    test-close-while-canceled network
  network.close

free-port network/net.Client -> int:
  socket := network.tcp-listen 0
  port := socket.local-address.port
  socket.close
  return port

// Listens on the port. The system might need a moment to release it.
listen-on network/net.Client port/int -> tcp.ServerSocket:
  while true:
    catch: return network.tcp-listen port  // The error depends on the platform.
    sleep --ms=10

expect-free network/net.Client port/int:
  with-timeout --ms=1_000: (listen-on network port).close

// Connects to the server as soon as it listens. Until then the error depends on the
// platform, and on whether the previous socket is already closed.
connect network/net.Client port/int -> tcp.Socket:
  while true:
    catch: return network.tcp-connect "localhost" port
    sleep --ms=10

/**
A network whose $tcp-listen waits until the port is free.
*/
class PatientNetwork implements tcp.Interface:
  network_/net.Client

  constructor .network_:

  tcp-listen port/int -> tcp.ServerSocket: return listen-on network_ port
  tcp-connect host/string port/int -> tcp.Socket: unreachable
  tcp-connect address/net.SocketAddress -> tcp.Socket: unreachable

test-cancel-listen network/net.Client:
  port := free-port network
  server := http.Server --logger=LOGGER
  server-task := task --background:: server.listen (PatientNetwork network) port:: null
  connection := connect network port
  connection.close
  sleep --ms=50
  server-task.cancel
  sleep --ms=50
  expect-free network port

// Starts a request on the server, whose handler doesn't return.
start-request network/net.Client port/int entered/monitor.Latch -> tcp.Socket:
  socket := connect network port
  socket.out.write "GET / HTTP/1.1\r\n\r\n"
  entered.get
  return socket

test-timeout-in-close network/net.Client:
  port := free-port network
  server := http.Server --max-tasks=2 --logger=LOGGER
  entered := monitor.Latch
  leave := monitor.Latch
  task --background::
    server.listen (PatientNetwork network) port::
      entered.set true
      leave.get
  socket := start-request network port entered
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=50: server.close
  sleep --ms=50
  expect-free network port
  leave.set true
  socket.close

test-close-while-canceled network/net.Client:
  port := free-port network
  server := http.Server --logger=LOGGER
  entered := monitor.Latch
  server-task := task --background::
    server.listen (PatientNetwork network) port::
      entered.set true
      sleep --ms=100_000
  socket := start-request network port entered
  task --background::
    sleep --ms=50
    server-task.cancel
  with-timeout --ms=2_000: server.close
  expect-free network port
  socket.close
