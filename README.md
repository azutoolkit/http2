# http2

[![CI](https://github.com/azutoolkit/http2/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/azutoolkit/http2/actions/workflows/ci.yml)

An HTTP/2 server (RFC 9113) and HPACK (RFC 7541) for Crystal, written on the standard library alone.

## Requirements

* Crystal 1.22.1 or newer.

## Usage

```yaml
dependencies:
  http2:
    github: azutoolkit/http2
```

`require "http2/server"` teaches the standard library's `HTTP::Server` to speak HTTP/2. Over TLS, clients that ask for
it (ALPN `h2`) get HTTP/2 and the others HTTP/1.1, on the same port and through the same handlers:

```crystal
require "http2/server"

server = HTTP::Server.new do |context|
  context.response.content_type = "text/plain"
  context.response.print "Hello over #{context.request.version}"
end

context = OpenSSL::SSL::Context::Server.new
context.certificate_chain = "cert.pem"
context.private_key = "key.pem"

server.http2.max_concurrent_streams = 50
server.bind_tls("0.0.0.0", 8443, context)
server.listen
```

Behind a proxy that speaks HTTP/2 without TLS, set `server.http2_cleartext = true`: clients that start with the HTTP/2
preface ("prior knowledge") get HTTP/2.

`server.close` tells HTTP/2 clients to open no more requests and serves those in flight. To wait for them before the
program exits, call `server.http2_server.shutdown` after it.

### Several cores

```crystal
server.threads = 2
```

Each connection, over HTTP/1.1 too, is then served by one of as many threads: the one with the fewest. Set it before the
server listens. Handlers of different connections run at the same time, so what they share needs a lock. Those of one
connection do not: one connection uses one core at most, and a handler that computes for long keeps the others of its
thread waiting.

Resizing the default execution context instead hardly helps, for HTTP/1.1 no more than here: as of Crystal 1.22, its
threads mostly take turns.

All threads get their memory from one garbage collector, which Crystal lets work on every core at once. That suits programs
with much memory in use. Threads that answer small requests need little else than small pieces of it, and wait for each
other there: two serve 1.3 times as many as one, but four serve fewer than one. This line helps a server with more threads
than two:

```crystal
require "http2/busy_server"
```

Measured on four cores, half of which the load generator needed, four threads served 1.7 times as many small responses with
it, 2.4 times as many with 100 requests at once, and 1.1 times as many of 100 KB. It is for the whole program, and has a
price: the program starts with up to 64 MB more, and as only one thread collects, everything stands still for longer
each time. That took 1.7 ms instead of 0.9 with 6 MB in use, 16 instead of 5 with 50 MB, and 136 instead of 40 with 400 MB.
The environment variables `GC_MARKERS` (threads that collect) and `GC_INITIAL_HEAP_SIZE` count for more than the line.

Measure your own program with and without it. Where the threads wait for something else, for example one log that all of
them write to, it brings nothing, or makes things slower.

To use all cores for small responses, start several processes that share a port
(`server.bind_tls(host, port, context, reuse_port: true)`). They share nothing: four with one thread each served 1.5 times
as many as four threads with the line, and 1.9 times as many with 100 requests at once.

### The order of responses

Clients say what they need first with the `Priority` header and PRIORITY_UPDATE frames
([RFC 9218](https://www.rfc-editor.org/rfc/rfc9218)), as browsers do: the most urgent responses are sent first. Of those
as urgent, the ones the client can use in parts share half of the connection, and the others get the other half, one after
the other. The priority of a request with `Via`, `Forwarded` or `X-Forwarded-For` does not count: a proxy may carry several
clients on one connection, and none may push the others back.

A handler that knows better sets the same header in its response, for example for a style sheet that a browser did not
call urgent. What it leaves out stays as the client wants it:

```crystal
context.response.headers["Priority"] = "u=1"
```

A handler can tell the client what to load before the response is ready, with 103 Early Hints:

```crystal
if (response = context.response).is_a?(HTTP2::Server::Response)
  response.early_hints(HTTP::Headers{"Link" => "</app.css>; rel=preload; as=style"})
end
```

`HTTP2::Server#serve(io)` serves one connection on any `IO`, without `HTTP::Server`.

## Limits

`HTTP2::Server::Config` bounds what a client can make the server hold or do. The defaults are meant for a server exposed
to the Internet.

| Option | Default | |
|---|---|---|
| `max_concurrent_streams` | 100 | requests at once on a connection; also how many handlers run for it |
| `max_header_list_size` | 16 KiB | a larger header section is answered with 431 |
| `stream_window_size`, `connection_window_size` | 256 KiB, 1 MiB | request bodies received ahead of the handlers; one whose handler keeps up may use three quarters of the connection's |
| `max_connection_window_size` | 4 MiB | what the connection's window may grow to for an upload from so far away that it would wait otherwise |
| `send_buffer_size` | 64 KiB | response written ahead of the client, in writes below 16 KiB; writes wait above it |
| `connection_send_buffer_size` | 512 KiB | memory for that of all responses of a connection; above it, each still gets one frame (16 KiB) |
| `handshake_timeout` | 10 s | the TLS handshake (in an `HTTP::Server`, for HTTP/1.1 clients too); then the preface and the first SETTINGS |
| `read_timeout` | 30 s | the rest of a frame, or of a header section |
| `write_timeout` | 30 s | one write to the socket, a large one longer if the client keeps to `min_transfer_rate`; also all that is left to send once a connection has ended |
| `stall_timeout` | 30 s | a handler waiting for the client; a silent client with requests in flight is sent a PING |
| `min_transfer_rate` | 1024 B/s | request bodies and responses slower than this end once their waits add up to `stall_timeout`; 0 turns it off |
| `idle_timeout` | 60 s | a connection without requests, whatever else it sends |
| `drain_timeout` | 30 s | requests in flight at shutdown |
| `linger_timeout` | 1 s | reading on after an error, so that the client gets to see the reason |
| `reset_burst`, `reset_rate` | 200, 10/s | requests that end in a reset, by the client or because of it; a request served gives one back |
| `control_burst`, `control_rate` | 1000, 33/s | PING, SETTINGS, PRIORITY, empty and unknown frames, needless WINDOW_UPDATEs; PRIORITY_UPDATE has a count of its own |
| `max_queued_replies` | 1000 | answers waiting for a client that does not read |
| `require_adequate_tls?` | true | refuse what RFC 9113, section 9.2, calls inadequate |

## Statistics

`HTTP2::Server#stats` counts the connections and requests served, and why connections ended: the client left, was
idle, was too slow, broke the protocol or caused a flood; the server was shut down; or there was an internal error.

```crystal
stats = server.http2_server.stats
stats.open                                   # connections now
stats.requests                               # since the start
stats.ended[HTTP2::Server::Ending::Flood]    # connections
```

A client disconnected for a flood is logged as a warning, one every ten seconds at most, and an internal error as an
error. Other reasons are logged at the debug level. The logger is `http2.server`.

## What is not implemented

* A client. The specs have a small one.
* Server push, and the priorities by dependencies of old HTTP/2, which RFC 9113 deprecates: they are checked, then ignored.
* `Upgrade: h2c`, which RFC 9113 removed, and extended CONNECT (WebSockets over HTTP/2). WebSocket clients use HTTP/1.1.
* Trailers of responses. Those of requests are checked and dropped.

## Conformance

* `crystal spec`: every example of RFC 7541, appendix C, in both directions; the rules of RFC 9113 frame by frame; the
  floods and time limits above; a server over real sockets, in cleartext and TLS; and a fuzzer (`FUZZ_SECONDS=60` for a
  longer run, `FUZZ_SEED` to repeat one). With `CRYSTAL_WORKERS=4`, on several threads.
* A soak test: good, cancelled, stalled, slow, vanishing and misbehaving clients against a server on four threads that is
  restarted under load; no fiber, file or memory may stay behind. `crystal run --release spec/support/soak.cr -- 60`
* [h2spec](https://github.com/summerwind/h2spec) 2.6.0 in strict mode: 147 of 147 cases, in cleartext and over TLS.
  `script/h2spec` runs it.
* Interoperates with curl and nghttp2 (`nghttp`, `h2load`) and with Python's `h2`.

## Design

`HTTP2::Connection` holds the protocol and touches no socket: frames go in, frames come out, so that every rule can be
tested without a network. `HTTP2::Server` gives it one fiber that reads, one that writes, and others that call the handler
for one request after the other: one, and one more for each handler that waits for something. As in HTTP/1.1, a fiber so
serves several requests of a client. All but the one that reads end when there is nothing to do.

Those fibers may run on several threads. OpenSSL does not allow two calls at once on one connection, so
`HTTP2::Server::Tls` makes them one at a time and waits for the network between them, not within. It cannot when the
kernel does the encryption (`SSL_OP_ENABLE_KTLS`, off by default): keep the server on one thread then.

A client that closes only its half of the connection still gets the answers to all it asked for, however long the handlers
take, and then the connection ends. What can't be completed is reset: a request whose body did not come whole, and a
response larger than the client's windows, which will not open any more. A client that is gone looks the same at first.
Its connection ends when a write fails, and the PING sent after each `stall_timeout` makes sure that one does.

Over TLS, the first 64 KB of a connection, and of what comes after a pause, go out in records of the size of a packet. A
client can use the first of them at once, while a large record would keep it waiting for a round trip more.

A response is handed to the system no sooner than it can nearly be sent (`TCP_NOTSENT_LOWAT`, on Linux), so that a more
urgent one does not wait behind megabytes that are out of reach.

What a handler writes in pieces of 16 KB or more is not copied: the handler waits while the system takes it from where it
is, together with the headers of its frames (`writev`). It gets its memory back only when that is over, also when the
request was cancelled or the client is gone. Over TLS it is copied once, as a record has to be in one piece.

Memory that is used over and over, for what was read, for responses and for what is written, stays with its connection and
is given up after a second of quiet. It never moves to another connection.

What is left of an idle connection is its state, about 4 KB, and one fiber that waits, with a page of stack (4 KB) in use.
It waits without a buffer: the first bytes that come are read onto the stack, and only then there is memory for more. The
32 KB that the standard library reads a socket into are only there for HTTP/1. OpenSSL keeps about 15 KB more, though it
gives its buffers up (`SSL_MODE_RELEASE_BUFFERS`, which Crystal sets). No timer runs for it: `idle_timeout` is a limit on
its wait.

The garbage collector keeps what was used once for the next time, and does not run while nothing happens. So the server
takes 20 to 30 KB for each idle connection in cleartext, and about 60 KB over TLS. `HTTP2::Server.give_memory_back` returns
what is not in use to the system: with 2000 idle connections, 22 KB each became 15 KB, and 64 KB became 37 KB over TLS. It
stops the server for a moment, a few times: 10 to 20 ms for 1000 connections. So call it when there is nothing to do, for
example after a peak, not regularly.

`benchmark/run [REVISION]` counts instructions and allocations, takes the time and measures idle connections, next to those
of another revision.

The defences and the scheduling owe ideas, not code, to four implementations worth reading: Rust's
[http2](https://docs.rs/http2), [Netty](https://netty.io), [h2o](https://github.com/h2o/h2o) and Go's
[http2](https://pkg.go.dev/golang.org/x/net/http2).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Report vulnerabilities privately, as [SECURITY.md](SECURITY.md) describes.

## License

MIT, see [LICENSE](LICENSE)
