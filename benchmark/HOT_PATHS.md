# Hot paths

Where the server spends its time under `h2load`, what was tried to make it twice as fast, and what that gave. Read at
`cac99fb` (0.2.1). The changes were prototypes, and their diffs are
[at the end](#the-prototypes). [What became of them](#what-became-of-them) says which were made since; the numbers here are
from before that.

## The answer

There were two targets, each of them "twice as fast".

| Load | CPU before | Code changes only | And built with a profile | 2x? |
|---|---:|---:|---:|---|
| Small, 30 response headers, 20 at a time | 5.53 µs | 2.63 µs, **2.10x** | 2.22 µs, 2.49x | **yes** |
| Small, 20 at a time | 1.86 µs | 1.22 µs, **1.53x** | 1.09 µs, 1.71x | no; 1.85x with `GC_MARKERS=1` too |
| Small, 20 at a time, TLS | 2.37 µs | 1.53 µs, **1.55x** | 1.33 µs, 1.78x | no; 1.85x with `GC_MARKERS=1` too |
| Small, 100 at a time | 1.48 µs | 0.98 µs, **1.51x** | 0.77 µs, 1.92x | nearly |
| Small, one at a time | 9.16 µs | 8.51 µs, **1.08x** | 8.00 µs, 1.14x | no |
| Small, one at a time, TLS | 12.63 µs | 11.63 µs, **1.09x** | 10.84 µs, 1.17x | no |
| Upload | 341 µs | 325 µs, **1.05x** | 323 µs, 1.06x | no; 1.12x with larger windows |
| Upload, TLS | 544 µs | 504 µs, **1.08x** | 514 µs, 1.06x | no; 1.17x with larger windows |
| 100 KB responses | 199 µs | 197 µs, 1.01x | 189 µs, 1.06x | no |
| Download, with and without TLS | | no change that the clock shows | | no |

CPU time of the server for each request, or for each MB in the last four rows. Medians of 7 or 11 runs, all prototypes that
paid off together. Downloads are from `benchmark/run`, whose clock counts in steps of 10 ms.

- **Small responses:** the shard and what it makes the standard library and the collector do is most of the time as soon
  as requests come together, so it can be made to go away. The largest part is garbage: 1,525 bytes for each request, of
  which 565 are left. One request at a time is different: 70% of that is the kernel's.
- **Large bodies:** there is no 2x in this shard's code. A download in cleartext is 95% kernel. Over TLS the kernel and
  OpenSSL have 74%, so if everything else took no time at all it would be 1.35x. For uploads, a C server that does nothing but
  read frames and give credit is 1.6x to 1.7x as fast as this one, and 1.3x to 1.4x over TLS. What was found there is one change of
  nine lines, for uploads: about 10% more throughput, and 72% to 79% less garbage.

`benchmark/run cac99fb`, which is not what the table was measured with, says the same: 15,279 instructions for a small
request became 8,566 (1.78x), 58,983 with 30 headers became 29,695 (1.99x). For 100,000 requests on four threads the 99th
percentile went from 4.6 to 2.9 ms, with 24 collections in place of 106.

## How it was measured

Two profilers, for two different questions:

- **`perf`** samples the clock: which share of the time each function has, with those of the kernel, the collector,
  OpenSSL and libc.
- **LLVM's profile instrumentation** (`llvm-profdata`, what PGO is made from) counts exactly how often each Crystal
  function is entered, for each request. Its counts are plain memory, so switching fibers does not confuse them. The same
  profile gives the "built with a profile" column.

`benchmark/profile CASE` runs both and prints the shares and the counts next to each other. They agree on what matters.
Where they do not, it is because the counts are taken before LLVM inlines: `String#==` is entered 71 times for each
request, more than anything else, and hardly shows up in the time.

The load is `h2load`, on two processors of its own; the server has one. Runs of the versions alternate.

**What these numbers are good for.** A virtual machine with four shared processors (Xeon, 2.3 GHz), over loopback. Its speed
drifts by 15% to 20%, so compare the versions within one table, never two tables. In the fastest rows `h2load` was
at its own limit, which is why this looks at the server's CPU time and not at requests per second. There are no
hardware counters, so nothing is known about cache or branch misses, and AutoFDO, BOLT and Propeller had nothing to work
with. XRay was left out because fiber switches break its stacks.

## Where the time goes

| | Kernel | Collector | Crystal | http2 | libc | OpenSSL |
|---|---:|---:|---:|---:|---:|---:|
| Small, 20 at a time | 32% | 23% | 23% | 15% | 7% | |
| Small, 20 at a time, TLS | 30% | 23% | 20% | 13% | 7% | 5% |
| Small, 30 headers | 18% | 19% | 36% | 16% | 10% | |
| Small, one at a time | 70% | 6% | 11% | 5% | 7% | |
| 100 KB responses | 74% | 8% | 8% | 6% | 4% | |
| Download | 95% | <1% | 2% | 2% | 1% | |
| Download, TLS | 41% | <1% | 2% | 1% | 22% | 33% |
| Upload | 63% | 7% | 8% | 4% | 18% | |
| Upload, TLS | 40% | 5% | 5% | 3% | 25% | 22% |

"Crystal" is the standard library and the scheduler. libc is mostly `memmove` in the last three rows: 12% to 19% of all the time.

## Target 1: small responses

In the order of what each one gave alone. "Time" is CPU time for small responses, 20 at a time, where the spread was 7% to 17%:
**anything below about 1.1x can't be told from noise there**, so the instructions are next to it.

| | Hot path | What it costs | Change | Time | Instructions, small | Instructions, 30 headers |
|---|---|---|---|---:|---:|---:|
| [A](#a-responses-and-streams-are-used-again) | `Session#handle` `server/session.cr:375`, `Stream.new` `connection.cr:304` | 11.5 allocations and 1,525 B for each request; the collector has 23% | Use the response and the stream again, as the standard library does for HTTP/1 | **1.31x** | 1.41x | 1.19x |
| [B](#b-fields-of-the-tables-are-checked-once) | `Message.request` `message.cr:26`, called at `connection.cr:299` | 5 `valid_token?`, 4 `check_invalid_header_content`, and most of the 71 `String#==`, for headers that are the same each time | Remember with the entry of the HPACK table that it was checked | 1.12x | 1.07x | 1.00x |
| [C](#c-fewer-turns-of-the-connections-lock) | `Session#run` `server/session.cr:154`, `next_waiting` `:341` | 9.65 locks for each request (18 for one at a time) | One atomic flag in place of two locks for each frame; look at a stream's state without the lock | 1.12x | 1.02x | 1.01x |
| [D](#d-locks-that-do-not-check-their-owner) | `Mutex.new` `connection.cr:122`, `session.cr:60`, `buffers.cr:12`, `tls.cr:130` | `lock` and `unlock` have 5.5%, and ask for the current fiber each time | `Mutex.new(:unchecked)` | 1.07x | 1.03x | 1.01x |
| [E](#e-headers-a-handler-sets-again-are-found-by-identity) | `Encoder#field` `hpack/encoder.cr:72` | 6.6% with 30 headers, plus lowercasing and hashing each name | Find a header by the identity of its strings: handlers mostly set literals | 1.05x | 1.06x | **1.36x** |
| [F](#f-header-names-are-hashed-eight-bytes-at-a-time) | `HTTP::Headers::Key#hash`, in the standard library | 11% with 30 headers, 4% without | Mix eight bytes at a time and not one | 1.05x | 1.02x | 1.07x |
| | | | **All of them** | **1.5x** | **1.79x** | **1.99x** |

The time of all of them together is the median of 21 pairs of runs: 1.54x, half of them between 1.48x and 1.57x. An earlier set
of 7 gave 1.75x, which was luck.

### What can go wrong

- **A is the risky one.** A handler that keeps `response` and writes to it after it returned (from a fiber it started) would
  write into the response to another request. The standard library has the same trap for HTTP/1, but today HTTP/2 does not. The
  first version of the prototype gave a stream back twice, two requests shared it, and the server hung; one spec caught that
  (`spec/http2/server_spec.cr:456`). Behind a proxy one connection carries many users, so a mistake here shows one
  the answer to another. It needs its own specs, for cancelled, failed and late-writing handlers, before anything else.
- **B leaves out checks that defend against request smuggling.** It does so only for an entry of a table that passed all of
  them before, and the order and the number of pseudo-header fields are still checked. Specs should send a bad field
  first as a literal, then by its index.
- **C** has to set the flag wherever the connection may end or fill up. A place that is forgotten is a reader that does not
  stop.
- **D** gives up the error for locking twice: it would hang instead.
- **E** keeps 64 pairs of strings and a table of 2 KB for each connection. **With all prototypes an idle connection took more
  memory**: 21 KB became 29 KB, and 58 KB became 65 KB over TLS (medians of 3; single runs differ by up to 10 KB). Which of them it is
  was not looked into. This had to be solved first, see [what became of them](#what-became-of-them).
- **B** and **E** read `HTTP::Headers`' `@hash`, which is not public.
- **F** belongs in Crystal, not in this shard.

### What is left

8,650 instructions for each request, with all six. The largest: `read_frame` with the decoder inlined (1,416), building the request's
`HTTP::Headers` (1,055), `memset` for the collector's free lists (805), the loop that calls handlers (411),
`HTTP::Headers#[]=` in the handler (394), marking (369). Next would be to build the request's headers only when a handler
asks for them. That was not tried.

For one request at a time nothing in this list helps much. Each takes 3 suspended fibers, and a read and a write for itself, and a C
server that does only that still needs 46% of the time.

## Target 2: large bodies

| | Hot path | What it costs | Change | CPU | Throughput |
|---|---|---|---|---:|---:|
| [G](#g-handlers-get-their-turn-while-a-body-comes) | `Session#read_frame` `server/session.cr:170`, `Connection#receive_data` `connection.cr:344` | The reader does not let the handler run while there is more to read, so a body piles up to 1 MB. The buffer grows from 16 KB again for each upload: about 100 KB of garbage for each MB, copied each time it grows | After 64 KB of a body, let the handlers run | 1.05x, TLS 1.05x | **1.13x, TLS 1.10x** |
| | `stream_window_size` and `connection_window_size`, `server/config.cr:20` | The client waits for credit | 4 MB and 8 MB, **only together with G** | 1.11x, TLS 1.11x | **1.19x, TLS 1.15x** |

G is worth having at once: nine lines, and 95 to 117 KB of garbage for each MB became 24 to 27 KB. 5% of CPU time is little, but
in cleartext three separate sets of runs gave it each time.

Larger windows **without** G make uploads slower: 0.80x, and 0.74x over TLS, with 0.7 to 1 MB of garbage for each MB. With G they
help, but they are also what one client may make the server keep in memory. So they are better left to those who
know their clients.

### What did not pay off

| Tried | Because | Gave |
|---|---|---|
| `TCP_CORK` around large writes | Each write is one full segment and one tiny one. A C server that avoided the tiny ones needed 1.4x to 1.8x less CPU | Download 0.57x, over TLS 0.80x; with a client that never sleeps 0.73x and 0.96x. **Why it does not do what it did in C is not known** |
| Encrypt from a buffer of whole records | One copy less: `memmove` has 18% | Download over TLS 0.81x; with a client that never sleeps 0.97x |
| DATA frames that fill a TLS record | Fewer records | 0.68x: 36 bytes of each 64 KB were left over and got a write of their own |
| `recv` before waiting, with larger buffers | Fewer trips to the event loop | 0.99x, and specs fail |
| Copy a body straight to a handler that waits | One copy less | 1.01x, and specs fail |
| `--mcpu native` | | Small, 20 at a time 0.98x; one at a time 1.06x |
| A heap of 64 MB from the start | Fewer collections | 1.06x, which is within the noise |

Do not read much into the numbers for downloads in cleartext. Even with a client that never sleeps, the same binary took between
91 and 327 µs for a MB.

### What could still help, and was not measured

- **TLS in the kernel** would save the copies and the system calls with one stroke. This machine's kernel does not have it, and the shard
  leaves sockets that use it alone.
- **More processors.** `README.md` says that four processes with `reuse_port` serve about 2.5 times as many small
  responses. For the throughput of a machine, that is more than all of this.

## Without changing code

- **`GC_MARKERS=1`** when the process has one processor: 1.10x for small responses. The collector starts a thread for each
  processor of the machine, whether the process may use it or not.
- **Building with a profile:** 1.06x on small responses and 1.15x with 30 headers for the code as it is, and more after the
  changes (1.12x to 1.27x for requests that come together). Crystal has no option for it. `benchmark/profile` shows the way: bitcode, `opt`, `llc`, link. It is for whoever builds the
  application, not for a shard.

## What became of them

What was made is not the prototype: see the commit.

| | | |
|---|---|---|
| A | **Not made** | See below |
| B | In 0.2.2 (347befc) | In another way: the header section of a client is checked once, `heads.cr` |
| C, D | In 0.2.2 (3eac6aa) | One lock for each frame, and `HTTP2.lock`, which checks its owner only without `--release` |
| E | [Pull request 12](https://github.com/azutoolkit/http2/pull/12) | The table is made with a connection's ninth response and dropped when it rests, so idle connections cost what they did |
| F | Not proposed to Crystal yet | |
| G | After 0.2.2 (6d02579) | `Session#let_handlers_read` |

**A should stay out**, also in part. A trial on the code of 0.2.2 used only the stream again, never the response. That gave
about 1.06x for small responses, 20 at a time. A handler that gives up on a worker in another thread was enough to break it:
the worker had read which stream to write to, and waited for the connection's lock while that stream became the one of another
request. With a pause at that place, to make it likely, 23,331 of 442,800 answers to other requests carried the worker's
header. Without A there were none. Whoever tries it again has to check under the lock whose stream it is.

Measure a change with `benchmark/run origin/master`, and look at `counted` first: it can see 2%, the clock here can't.

## What was checked

With A to G together: `crystal spec`, 259 examples and no failure, also with `CRYSTAL_WORKERS=4` and 20 seconds of fuzzing;
`script/h2spec`, 147 of 147 in cleartext and over TLS; 15 seconds of `spec/support/soak.cr`. That is what
CI does. It is not a review, and the prototypes come without specs of their own.

## The prototypes

Each diff is for `cac99fb` by itself. Put together, a few lines of `server/session.cr` and `connection.cr` conflict: keep both
sides.

### A. Responses and streams are used again

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/connection.cr b/src/http2/connection.cr
index 99ddbc2..68d964a 100644
--- a/src/http2/connection.cr
+++ b/src/http2/connection.cr
@@ -118,6 +118,10 @@ module HTTP2
     # Set while nobody waits for `output`.
     @come_back : (->)?
 
+    # A stream nobody uses any more, for the next request. Only the one who reads
+    # has to do with it.
+    property spare_stream : Stream?
+
     def initialize(@config : Server::Config = Server::Config.new)
       @mutex = Mutex.new
       @decoder = HPACK::Decoder.new
@@ -301,7 +305,11 @@ module HTTP2
         raise StreamError.new(id, ErrorCode::PROTOCOL_ERROR, "content-length without a body")
       end
 
-      stream = Stream.new(id, end_stream ? nil : Flow::ReceiveWindow.new(@stream_window), Flow::SendWindow.new(@peer.initial_window_size), @spare)
+      if end_stream && (stream = @spare_stream)
+        @spare_stream = nil
+        stream.reuse(id, @peer.initial_window_size)
+      end
+      stream ||= Stream.new(id, end_stream ? nil : Flow::ReceiveWindow.new(@stream_window), Flow::SendWindow.new(@peer.initial_window_size), @spare)
       stream.request = request
       stream.forwarded = block.fields.any? { |name, _| FORWARDED.includes?(name) }
       # a frame is newer than the header, if it came
diff --git a/src/http2/server/response.cr b/src/http2/server/response.cr
index ad7201f..a8faefc 100644
--- a/src/http2/server/response.cr
+++ b/src/http2/server/response.cr
@@ -27,6 +27,9 @@ module HTTP2
 
       @stream_output : Output
 
+      # :nodoc:
+      getter stream : Stream
+
       # :nodoc:
       def initialize(@connection : Connection, @stream : Stream, @body : Body?, @config : Config, @buffers : Buffers)
         @stream_output = uninitialized Output
@@ -34,6 +37,24 @@ module HTTP2
         @output = @stream_output = Output.new(self)
       end
 
+      # Makes it the response to another request, as the standard library does
+      # with that of an HTTP/1 connection. The one before must have ended well.
+      # :nodoc:
+      def reuse(@stream : Stream, @body : Body?) : Nil
+        @headers.clear
+        @cookies = nil
+        @status = :ok
+        @status_message = nil
+        @wrote_headers = @sent_whole = false
+        @output = @stream_output
+        @stream_output.reuse
+      end
+
+      # Whether it ended with all there was to say, and so did its stream: nobody
+      # but this handler had to do with it.
+      # :nodoc:
+      property? sent_whole = false
+
       # A stream can't be taken over: HTTP/2 has no `Upgrade`.
       def upgrade(&block : IO ->) : Nil
         # the block must stay a captured one, as in the method this overrides
@@ -124,7 +145,7 @@ module HTTP2
       # All there is of a response in one go, or only the head. Returns whether
       # the *body* was sent too.
       protected def send_whole?(body : Bytes) : Bool
-        @connection.respond(@stream, head, body, headers["Priority"]?)
+        @sent_whole = @connection.respond(@stream, head, body, headers["Priority"]?)
       end
 
       private def head : Message::ResponseFields
@@ -202,6 +223,13 @@ module HTTP2
           @out_count = 0
         end
 
+        # Keeps the buffer.
+        def reuse : Nil
+          @out_count = 0
+          @size = 0_i64
+          @closed = false
+        end
+
         def close : Nil
           return if closed?
           begin
diff --git a/src/http2/server/session.cr b/src/http2/server/session.cr
index a811345..c80f4f7 100644
--- a/src/http2/server/session.cr
+++ b/src/http2/server/session.cr
@@ -24,6 +24,8 @@ module HTTP2
       TURN = 1.millisecond
       # How many of them may begin before the first response is sent.
       GATHERED = 8
+      # How many streams are kept to be used again.
+      SPARE_STREAMS = 32
       # How long the client gets to answer that it knows this server is leaving.
       NOTICE_TIMEOUT = 1.second
 
@@ -32,6 +34,10 @@ module HTTP2
       @local_address : Socket::Address?
       # Requests no handler was called for yet.
       @waiting = Deque(Stream).new
+      # Streams that ended, for requests to come.
+      @spare_streams = [] of Stream
+      # A response that ended, for the fiber that begins next.
+      @spare_response : Response?
       # Fibers that call handlers, and whether one of them is yet to begin.
       @running = 0
       @coming = false
@@ -228,6 +234,11 @@ module HTTP2
         @input.rest
         @transport.rest_reading
         @connection.rest
+        @mutex.synchronize do
+          @spare_streams = [] of Stream
+          @spare_response = nil
+        end
+        @connection.spare_stream = nil
         Memory.clear_stack
         Memory.trim_stack
       end
@@ -300,6 +311,7 @@ module HTTP2
           # those cancelled while they waited will never run
           @waiting.reject! { |waiting| !@connection.open?(waiting) } if @waiting.size >= @config.max_concurrent_streams
           @waiting.push(stream)
+          @connection.spare_stream ||= @spare_streams.pop?
           needs_fiber?
         end
         start_fiber if help
@@ -324,13 +336,14 @@ module HTTP2
         # As long as fibers can run, nobody asks the event loop what came for other
         # connections. This does, and no other fiber starts meanwhile.
         Fiber.yield if @mutex.synchronize { @turn_over }
-        @mutex.synchronize do
+        response = @mutex.synchronize do
           @coming = @turn_over = false
           # that this one runs means that others could
           @turn_began = nil
+          @spare_response.tap { @spare_response = nil }
         end
-        while stream = next_waiting
-          handle(stream)
+        while stream = next_waiting(response)
+          response = handle(stream, response)
         end
       rescue ex
         # a fault of the log, or of this server: others go on
@@ -338,9 +351,17 @@ module HTTP2
         raise ex
       end
 
-      private def next_waiting : Stream?
+      # *ended* is the response before.
+      private def next_waiting(ended : Response?) : Stream?
         help = false
         stream = @mutex.synchronize do
+          if ended && ended.sent_whole?
+            # once: another fiber may go on with this response
+            ended.sent_whole = false
+            if @spare_streams.size < SPARE_STREAMS && !@resting && ended.stream.reusable?
+              @spare_streams.push(ended.stream)
+            end
+          end
           @turn_over ||= turn_over?
           until @turn_over
             waiting = @waiting.shift?
@@ -350,7 +371,7 @@ module HTTP2
           waiting
         end
         start_fiber if help
-        leave unless stream
+        leave(ended) unless stream
         stream
       end
 
@@ -364,35 +385,50 @@ module HTTP2
       end
 
       # Leaves what waits to another fiber.
-      private def leave : Nil
+      private def leave(ended : Response? = nil) : Nil
         help = @mutex.synchronize do
           @running -= 1
+          if @resting || @spare_response
+            ended.try(&.release)
+          else
+            @spare_response = ended
+          end
           needs_fiber?
         end
         start_fiber if help
       end
 
-      private def handle(stream : Stream) : Nil
+      # Returns the response if it may be used again.
+      private def handle(stream : Stream, response : Response?) : Response?
         head = stream.request
         if stream.body?
           expects_continue = head.headers["Expect"]?.try(&.compare("100-continue", case_insensitive: true)) == 0
           body = Body.new(@connection, stream, @config.pace, expects_continue)
         end
         request = Request.new(head, body, @remote_address, @local_address)
-        response = Response.new(@connection, stream, body, @config, @buffers)
+        if response
+          response.reuse(stream, body)
+        else
+          response = Response.new(@connection, stream, body, @config, @buffers)
+        end
         context = HTTP::Server::Context.new(request, response, remote_address: @remote_address, local_address: @local_address)
-        Log.with_context { call(context, response, stream) }
+        response if Log.with_context { call(context, response, stream) }
       rescue ex : IO::Error
         Log.debug(exception: ex) { "HTTP/2 response not sent" }
         @connection.cancel(stream, ErrorCode::CANCEL)
+        nil
       rescue ex
         Log.error(exception: ex) { "Unhandled exception" }
         @connection.cancel(stream, ErrorCode::INTERNAL_ERROR)
+        nil
       end
 
-      private def call(context : HTTP::Server::Context, response : Response, stream : Stream) : Nil
+      # Whether all went well.
+      private def call(context : HTTP::Server::Context, response : Response, stream : Stream) : Bool
+        well = false
         @handler.call(context)
         response.output.close
+        well = true
       rescue ex : HTTP::Server::ClientError
         Log.debug(exception: ex.cause) { ex.message }
         raise IO::Error.new(ex.message, ex)
@@ -405,8 +441,9 @@ module HTTP2
         rescue ex : HTTP::Server::ClientError
           raise IO::Error.new(ex.message, ex)
         end
+        false
       ensure
-        response.release
+        response.release unless well
       end
     end
   end
diff --git a/src/http2/stream.cr b/src/http2/stream.cr
index 66d3f26..8642a48 100644
--- a/src/http2/stream.cr
+++ b/src/http2/stream.cr
@@ -100,6 +100,27 @@ module HTTP2
       @received = ByteQueue.new
     end
 
+    # Makes it another stream, without a body. The one before had none either,
+    # was answered whole, and is known to nobody any more.
+    def reuse(@id : UInt32, window : Int64) : Nil
+      @state = State::Open
+      @priority = Priority.new
+      @own_priority = nil
+      @forwarded = false
+      @received_size = 0_u64
+      @send_window.grow(window - @send_window.available)
+      @sent = @sent_seen = @data_sent_seen = 0_u64
+      @pace = nil
+      @looked_at = nil
+      @failure = nil
+    end
+
+    # Whether `reuse` is allowed, as far as it can tell.
+    def reusable? : Bool
+      @state.closed? && @receive_window.nil? && @failure.nil? && !@in_flight && !@queued && @lent.empty? &&
+        !@ending && !@waited && @readable.nil? && @writable.nil? && @outgoing.same?(ByteQueue::NONE)
+    end
+
     # Whether the header section left the stream open for a body. The state
     # can't tell: the body may have come, whole, before the handler asks.
     def body? : Bool
```

</details>

### B. Fields of the tables are checked once

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/connection.cr b/src/http2/connection.cr
index 99ddbc2..40f582a 100644
--- a/src/http2/connection.cr
+++ b/src/http2/connection.cr
@@ -296,19 +296,28 @@ module HTTP2
       raise StreamError.new(id, ErrorCode::REFUSED_STREAM, "too many streams") if @streams.size >= @config.max_concurrent_streams
       return refuse_large(id, end_stream) if block.too_large?
 
-      request = well_formed(id) { Message.request(block.fields) }
+      request = well_formed(id) { Message.request(block.fields, @decoder.sources) }
       if end_stream && request.content_length.try(&.> 0)
         raise StreamError.new(id, ErrorCode::PROTOCOL_ERROR, "content-length without a body")
       end
 
       stream = Stream.new(id, end_stream ? nil : Flow::ReceiveWindow.new(@stream_window), Flow::SendWindow.new(@peer.initial_window_size), @spare)
       stream.request = request
-      stream.forwarded = block.fields.any? { |name, _| FORWARDED.includes?(name) }
+      prioritized = false
+      block.fields.each_with_index do |(name, _), i|
+        if source = @decoder.sources.unsafe_fetch(i)
+          stream.forwarded = true if source.kind.forwarded?
+          prioritized = true if source.kind.priority?
+        else
+          stream.forwarded = true if FORWARDED.includes?(name)
+          prioritized = true if name == "priority"
+        end
+      end
       # a frame is newer than the header, if it came
       early = @early_priorities.delete(id)
       @early_priorities.reject! { |other, _| other < id } unless @early_priorities.empty?
-      if (value = request.headers["Priority"]?) || early
-        stream.priority = early || Priority.parse(value) unless stream.forwarded?
+      if early || (prioritized && (value = request.headers["Priority"]?))
+        stream.priority = early || Priority.parse(value || "") unless stream.forwarded?
       end
       stream.state = stream.state.remote_ended if end_stream
       @streams[id] = stream
diff --git a/src/http2/hpack/decoder.cr b/src/http2/hpack/decoder.cr
index d7cce46..cc3c26a 100644
--- a/src/http2/hpack/decoder.cr
+++ b/src/http2/hpack/decoder.cr
@@ -3,6 +3,11 @@ module HTTP2::HPACK
   # section 3). Blocks must be decoded in the order they were sent, every one of
   # them: each may change the dynamic table.
   class Decoder
+    private STATIC_FIELDS = STATIC_TABLE.map { |name, value| Field.new(name, value) }
+
+    # Where each of the fields decoded last came from. Nil for one that came as
+    # it is.
+    getter sources = [] of Field?
     # A header block decoded. When the fields count for more than the limit
     # they are left out, and `too_large?` is true.
     record Block, fields : Array({String, String}), too_large : Bool do
@@ -27,6 +32,7 @@ module HTTP2::HPACK
     def decode(block : Bytes, max_size : Int32 = Int32::MAX, fields = Array({String, String}).new(12)) : Block
       reader = Reader.new(block)
       fields.clear
+      @sources.clear
       size = 0_i64
       started = false
 
@@ -39,13 +45,21 @@ module HTTP2::HPACK
         end
         started = true
 
-        name, value = field(pointerof(reader), byte)
+        source = nil
+        if byte & 0x80 != 0
+          source = entry(reader.integer(7))
+          name, value = source.name, source.value
+        else
+          name, value = field(pointerof(reader), byte)
+        end
         size += HPACK.field_size(name, value)
         if size > max_size
           # nothing more is kept, but the table must follow the encoder's
           fields.clear
+          @sources.clear
         else
           fields << {name, value}
+          @sources << source
         end
       end
 
@@ -53,21 +67,17 @@ module HTTP2::HPACK
     end
 
     private def field(reader : Reader*, byte : UInt8) : {String, String}
-      if byte & 0x80 != 0
-        return entry(reader.value.integer(7))
-      end
-
       indexed = byte & 0x40 != 0
       index = reader.value.integer(indexed ? 6 : 4)
-      name = index == 0 ? reader.value.string : entry(index)[0]
+      name = index == 0 ? reader.value.string : entry(index).name
       value = reader.value.string
       @table.add(name, value) if indexed
       {name, value}
     end
 
-    private def entry(index : Int32) : {String, String}
+    private def entry(index : Int32) : Field
       raise Error.new("index 0") if index == 0
-      STATIC_TABLE[index - 1]? || @table[index - 1 - STATIC_TABLE.size]? || raise Error.new("index #{index} is in neither table")
+      STATIC_FIELDS[index - 1]? || @table.field?(index - 1 - STATIC_TABLE.size) || raise Error.new("index #{index} is in neither table")
     end
 
     private def resize(size : Int32) : Nil
diff --git a/src/http2/hpack/dynamic_table.cr b/src/http2/hpack/dynamic_table.cr
index 5c88e10..2e8fc9f 100644
--- a/src/http2/hpack/dynamic_table.cr
+++ b/src/http2/hpack/dynamic_table.cr
@@ -6,6 +6,45 @@ module HTTP2::HPACK
     name.bytesize + value.bytesize + FIELD_OVERHEAD
   end
 
+  # A field of a table, and what was found out about it: the same one comes with
+  # request after request.
+  class Field
+    # What a request does with a field of this name.
+    enum Kind
+      Method
+      Scheme
+      Path
+      Authority
+      Host
+      ContentLength
+      Cookie
+      Priority
+      Forwarded
+      Other
+    end
+
+    getter name : String
+    getter value : String
+    getter kind : Kind
+    # Whether a request may have it. Not known before one had.
+    property? checked = false
+
+    def initialize(@name, @value)
+      @kind = case @name
+              when ":method"                             then Kind::Method
+              when ":scheme"                             then Kind::Scheme
+              when ":path"                               then Kind::Path
+              when ":authority"                          then Kind::Authority
+              when "host"                                then Kind::Host
+              when "content-length"                      then Kind::ContentLength
+              when "cookie"                              then Kind::Cookie
+              when "priority"                            then Kind::Priority
+              when "via", "forwarded", "x-forwarded-for" then Kind::Forwarded
+              else                                            Kind::Other
+              end
+    end
+  end
+
   # The last fields added, newest first, within a size (RFC 7541, section 2.3.2).
   class DynamicTable
     getter max_size : Int32
@@ -14,7 +53,7 @@ module HTTP2::HPACK
     # Entries ever added.
     getter inserted = 0_i64
 
-    @entries = Deque({String, String}).new
+    @entries = Deque(Field).new
 
     def initialize(@max_size : Int32)
     end
@@ -25,6 +64,10 @@ module HTTP2::HPACK
 
     # The entry at *index*, 0 being the newest.
     def []?(index : Int32) : {String, String}?
+      field?(index).try { |field| {field.name, field.value} }
+    end
+
+    def field?(index : Int32) : Field?
       @entries[index]? if index >= 0
     end
 
@@ -33,7 +76,7 @@ module HTTP2::HPACK
       size = HPACK.field_size(name, value)
       evict(@max_size - size)
       return false if size > @max_size
-      @entries.unshift({name, value})
+      @entries.unshift(Field.new(name, value))
       @bytesize += size
       @inserted += 1
       true
@@ -45,12 +88,12 @@ module HTTP2::HPACK
     end
 
     def to_a : Array({String, String})
-      @entries.to_a
+      @entries.map { |field| {field.name, field.value} }.to_a
     end
 
     private def evict(room : Int32) : Nil
       while @bytesize > room && (entry = @entries.pop?)
-        @bytesize -= HPACK.field_size(*entry)
+        @bytesize -= HPACK.field_size(entry.name, entry.value)
       end
     end
   end
diff --git a/src/http2/message.cr b/src/http2/message.cr
index 68ee276..b892155 100644
--- a/src/http2/message.cr
+++ b/src/http2/message.cr
@@ -22,14 +22,46 @@ module HTTP2
     # path otherwise.
     record Request, method : String, resource : String, headers : HTTP::Headers, content_length : UInt64?
 
-    # Raises `Malformed` when *fields* are not those of a request.
-    def self.request(fields : Fields) : Request
+    private HOST = HTTP::Headers::Key.new("Host")
+
+    # Raises `Malformed` when *fields* are not those of a request. *sources* has
+    # what a table knows about each of them.
+    def self.request(fields : Fields, sources : Array(HPACK::Field?)? = nil) : Request
       method = scheme = path = authority = nil
       headers = HTTP::Headers.new
       cookies = nil
       regular = host_given = length_given = false
 
-      fields.each do |name, value|
+      fields.each_with_index do |(name, value), i|
+        source = sources.try(&.unsafe_fetch(i))
+        if source && source.checked?
+          kind = source.kind
+          case kind
+          when .method?
+            given_twice(name) if method
+            method = value
+          when .scheme?
+            given_twice(name) if scheme
+            scheme = value
+          when .path?
+            given_twice(name) if path
+            path = value
+          when .authority?
+            given_twice(name) if authority
+            authority = value
+          when .cookie?
+            regular = true
+            (cookies ||= [] of String) << value
+          else
+            regular = true
+            host_given = true if kind.host?
+            length_given = true if kind.content_length?
+            add_checked(headers, name, value)
+          end
+          raise Malformed.new("pseudo-header field after a regular one") if regular && kind.value <= HPACK::Field::Kind::Authority.value
+          next
+        end
+
         check_value(name, value)
 
         if name.starts_with?(':')
@@ -41,6 +73,7 @@ module HTTP2
           when ":authority" then authority = once(name, authority, value)
           else                   raise Malformed.new("unknown pseudo-header field")
           end
+          source.try(&.checked=(true))
           next
         end
 
@@ -56,6 +89,7 @@ module HTTP2
         else
           add(headers, name, value)
         end
+        source.try(&.checked=(true))
       end
 
       add(headers, "Cookie", cookies.join("; ")) if cookies
@@ -63,7 +97,8 @@ module HTTP2
       raise Malformed.new("invalid :method") unless token?(method)
       host = the_host(headers) if host_given
       check_authority(host, authority, required: method == "CONNECT" || scheme.in?("http", "https"))
-      headers["Host"] = authority if authority
+      # `once` allows less than a header may have
+      headers.@hash[HOST] = authority if authority
 
       if method == "CONNECT"
         raise Malformed.new("CONNECT without :authority") unless authority
@@ -155,6 +190,17 @@ module HTTP2
       value
     end
 
+    private def self.given_twice(name : String) : NoReturn
+      raise Malformed.new("#{name} given twice")
+    end
+
+    # Adds a field that `add` took before: its characters are allowed.
+    private def self.add_checked(headers : HTTP::Headers, name : String, value : String) : Nil
+      key = HTTP::Headers::Key.new(name)
+      return unless existing = headers.@hash.put(key, value) { nil }
+      headers.@hash[key] = existing.is_a?(Array) ? (existing << value) : [existing, value]
+    end
+
     private def self.add(headers : HTTP::Headers, name : String, value : String) : Nil
       # refuses control characters but the tab (RFC 9110, section 5.5)
       headers.add(name, value)
```

</details>

### C. Fewer turns of the connection's lock

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/connection.cr b/src/http2/connection.cr
index 99ddbc2..e929c72 100644
--- a/src/http2/connection.cr
+++ b/src/http2/connection.cr
@@ -85,6 +85,10 @@ module HTTP2
     # Answers in `@control`.
     @replies = 0
 
+    # Whether the one who reads has to look at `finished?` and `wait_for_room`
+    # before the next frame: most of the time there is no reason to.
+    @attention = Atomic(Bool).new(false)
+
     @peer = PeerSettings.new
     @peer_ready = false
     @peer_leaving = false
@@ -193,10 +197,17 @@ module HTTP2
           process(header, payload)
         rescue ex : StreamError
           refuse(ex)
+        ensure
+          @attention.set(true) if @control.size >= MAX_CONTROL_SIZE
         end
       end
     end
 
+    # Without the lock: whether anything may keep the next frame from being read.
+    def attention? : Bool
+      @attention.get
+    end
+
     # Waits while too much is waiting for the client: one that sends requests and
     # reads no responses must not fill the memory.
     def wait_for_room : Nil
@@ -229,6 +240,7 @@ module HTTP2
       when Frame::Type::GOAWAY
         Frame::GoAway.parse(header, payload)
         @peer_leaving = true
+        @attention.set(true)
       when Frame::Type::PUSH_PROMISE
         raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "PUSH_PROMISE from a client")
       when Frame::Type::CONTINUATION
@@ -883,6 +895,7 @@ module HTTP2
     private def say_last_stream : Nil
       return if @final_stream
       final = @final_stream = @last_served
+      @attention.set(true)
       Frame.write_goaway(@control, final, ErrorCode::NO_ERROR)
       wake
     end
@@ -897,6 +910,7 @@ module HTTP2
       sending do
         next if @closed
         @closed = true
+        @attention.set(true)
         Frame.write_goaway(@control, @final_stream || @last_served, code, reason) unless @final_stream && code.no_error?
         @streams.values.each { |stream| remove(stream, "the connection ended") }
         @room.give
diff --git a/src/http2/server/session.cr b/src/http2/server/session.cr
index a811345..fae3326 100644
--- a/src/http2/server/session.cr
+++ b/src/http2/server/session.cr
@@ -151,9 +151,12 @@ module HTTP2
         end
 
         return unless read_preface
-        until @connection.finished?
+        loop do
+          if @connection.attention?
+            @connection.wait_for_room
+            break if @connection.finished?
+          end
           return unless wait_for_frame && read_frame
-          @connection.wait_for_room
         end
       end
 
@@ -344,7 +347,8 @@ module HTTP2
           @turn_over ||= turn_over?
           until @turn_over
             waiting = @waiting.shift?
-            break if waiting.nil? || @connection.open?(waiting)
+            # without the connection's lock: it may be cancelled a moment later as well
+            break if waiting.nil? || !waiting.state.closed?
           end
           help = needs_fiber? if waiting
           waiting
```

</details>

### D. Locks that do not check their owner

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/connection.cr b/src/http2/connection.cr
index 99ddbc2..5b226fe 100644
--- a/src/http2/connection.cr
+++ b/src/http2/connection.cr
@@ -119,7 +119,7 @@ module HTTP2
     @come_back : (->)?
 
     def initialize(@config : Server::Config = Server::Config.new)
-      @mutex = Mutex.new
+      @mutex = Mutex.new(:unchecked)
       @decoder = HPACK::Decoder.new
       # What responses had their data in, kept while the connection is in use.
       @spare = ByteQueue::Spare.new(SPARE_MEMORY)
diff --git a/src/http2/server/buffers.cr b/src/http2/server/buffers.cr
index 7e82693..1efb692 100644
--- a/src/http2/server/buffers.cr
+++ b/src/http2/server/buffers.cr
@@ -9,7 +9,7 @@ module HTTP2
       LIMIT = 4
 
       def initialize
-        @mutex = Mutex.new
+        @mutex = Mutex.new(:unchecked)
         @free = Array(UInt8*).new(LIMIT)
       end
 
diff --git a/src/http2/server/session.cr b/src/http2/server/session.cr
index a811345..aaa08e0 100644
--- a/src/http2/server/session.cr
+++ b/src/http2/server/session.cr
@@ -57,7 +57,7 @@ module HTTP2
         end
         @connection = Connection.new(@config)
         @buffers = Buffers.new
-        @mutex = Mutex.new
+        @mutex = Mutex.new(:unchecked)
         @started = Time.instant
       end
 
diff --git a/src/http2/server/tls.cr b/src/http2/server/tls.cr
index 01be196..96e8411 100644
--- a/src/http2/server/tls.cr
+++ b/src/http2/server/tls.cr
@@ -127,7 +127,7 @@ module HTTP2
       def initialize(@socket : OpenSSL::SSL::Socket)
         @io = @socket.@bio.to_reference.io
         @ssl = @socket.@ssl
-        @mutex = Mutex.new
+        @mutex = Mutex.new(:unchecked)
         @bio = LibCrypto.BIO_new(METHOD)
         raise OpenSSL::Error.new("BIO_new") if @bio.null?
         LibCrypto.BIO_set_data(@bio, self.as(Void*))
```

</details>

### E. Headers a handler sets again are found by identity

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/connection.cr b/src/http2/connection.cr
index 99ddbc2..dcffb4e 100644
--- a/src/http2/connection.cr
+++ b/src/http2/connection.cr
@@ -642,7 +642,11 @@ module HTTP2
         prioritize(stream, stream.priority)
       end
       @block_to_send.clear
-      @encoder.encode(@block_to_send, fields)
+      if fields.is_a?(Message::ResponseFields)
+        fields.encode(@encoder, @block_to_send)
+      else
+        @encoder.encode(@block_to_send, fields)
+      end
       Frame.write_headers(@control, stream.id, @block_to_send.to_slice, end_stream, @peer.max_frame_size)
     end
 
diff --git a/src/http2/hpack/encoder.cr b/src/http2/hpack/encoder.cr
index 8939756..a017398 100644
--- a/src/http2/hpack/encoder.cr
+++ b/src/http2/hpack/encoder.cr
@@ -30,6 +30,15 @@ module HTTP2::HPACK
 
     getter table : DynamicTable
 
+    # A header a handler sets has mostly the same strings each time: literals and
+    # constants. What they became last time: *at* is where the field was added to
+    # the table, or its place in the static one below zero.
+    private record Seen, name : String, value : String, at : Int64
+
+    private SEEN = 64
+
+    @seen = Slice(Seen?).new(SEEN, nil)
+
     @known : Hash(String, Known)
     # Where fields and names were last added to the table: the value of
     # `DynamicTable#inserted` after that.
@@ -61,26 +70,55 @@ module HTTP2::HPACK
     end
 
     def encode(io : IO, fields : Enumerable({String, String})) : Nil
-      if smallest = @smallest
-        HPACK.write_integer(io, 0x20_u8, 5, smallest)
-        HPACK.write_integer(io, 0x20_u8, 5, @table.max_size) unless smallest == @table.max_size
-        @smallest = nil
-      end
+      begin_block(io)
       fields.each { |name, value| field(io, name, value) }
     end
 
-    private def field(io : IO, name : String, value : String) : Nil
+    # Writes the field that these very strings became the last time. False when
+    # that is not known: `encode_seen` has to follow.
+    def seen?(io : IO, name : String, value : String) : Bool
+      seen = @seen.unsafe_fetch(slot(name, value))
+      return false unless seen && seen.name.same?(name) && seen.value.same?(value)
+      index = seen.at < 0 ? -seen.at.to_i : position(seen.at)
+      return false unless index
+      HPACK.write_integer(io, 0x80_u8, 7, index)
+      true
+    end
+
+    # Encodes a field, and remembers it by the strings a handler gave.
+    def encode_seen(io : IO, given_name : String, given_value : String, name : String, value : String) : Nil
+      return unless at = field(io, name, value)
+      @seen[slot(given_name, given_value)] = Seen.new(given_name, given_value, at)
+    end
+
+    # Announces a new size of the table, if there is one, before the fields.
+    def begin_block(io : IO) : Nil
+      return unless smallest = @smallest
+      HPACK.write_integer(io, 0x20_u8, 5, smallest)
+      HPACK.write_integer(io, 0x20_u8, 5, @table.max_size) unless smallest == @table.max_size
+      @smallest = nil
+    end
+
+    private def slot(name : String, value : String) : Int32
+      (((name.object_id >> 4) ^ (value.object_id >> 5)) & (SEEN - 1)).to_i
+    end
+
+    # Returns where it is in the tables, if a later block may refer to it.
+    private def field(io : IO, name : String, value : String) : Int64?
       # most fields have the value they had the last time
       latest = position(@names[name]?)
       if latest && @table[latest - STATIC_TABLE.size - 1]?.try(&.[1]) == value
-        return HPACK.write_integer(io, 0x80_u8, 7, latest)
+        HPACK.write_integer(io, 0x80_u8, 7, latest)
+        return @names[name]
       end
 
       known = @known[name]? || ORDINARY
       if index = find(known, name, value, latest)
-        return HPACK.write_integer(io, 0x80_u8, 7, index)
+        HPACK.write_integer(io, 0x80_u8, 7, index)
+        return index <= STATIC_TABLE.size ? -index.to_i64 : @fields[{name, value}]
       end
 
+      added = nil
       index = known.index > 0 ? known.index : latest || 0
       if known.sensitive
         HPACK.write_integer(io, 0x10_u8, 4, index)
@@ -88,10 +126,11 @@ module HTTP2::HPACK
         HPACK.write_integer(io, 0x00_u8, 4, index)
       else
         HPACK.write_integer(io, 0x40_u8, 6, index)
-        remember(name, value)
+        added = @table.inserted if remember(name, value)
       end
       string(io, name) if index == 0
       string(io, value)
+      added
     end
 
     # The index of a field that is in one of the tables, value and all. None of
@@ -102,15 +141,16 @@ module HTTP2::HPACK
       position(@fields[{name, value}]?) if latest
     end
 
-    private def remember(name : String, value : String) : Nil
-      return unless @table.add(name, value)
+    private def remember(name : String, value : String) : Bool
+      return false unless @table.add(name, value)
       @fields[{name, value}] = @table.inserted
       @names[name] = @table.inserted
-      return unless @fields.size > 2 * @table.size + 16
+      return true unless @fields.size > 2 * @table.size + 16
       # entries leave the table without a word: forget them now and then
       oldest = @table.inserted - @table.size
       @fields.reject! { |_, at| at <= oldest }
       @names.reject! { |_, at| at <= oldest }
+      true
     end
 
     # The index of the entry added as the *at*-th, if it is still in the table.
diff --git a/src/http2/message.cr b/src/http2/message.cr
index 68ee276..a850630 100644
--- a/src/http2/message.cr
+++ b/src/http2/message.cr
@@ -99,6 +99,22 @@ module HTTP2
       def initialize(@status : HTTP::Status, @headers : HTTP::Headers)
       end
 
+      # The same as `encoder.encode(io, self)`, sooner for what a handler sent before.
+      def encode(encoder : HPACK::Encoder, io : IO) : Nil
+        encoder.begin_block(io)
+        status = STATUSES[@status.code - 100]? || @status.code.to_s
+        encoder.encode_seen(io, ":status", status, ":status", status) unless encoder.seen?(io, ":status", status)
+        @headers.@hash.each do |key, values|
+          next if values.is_a?(String) && encoder.seen?(io, key.name, values)
+          name = Message.lowercase(key.name)
+          next if CONNECTION_FIELDS.includes?(name)
+          case values
+          in String        then encoder.encode_seen(io, key.name, values, name, Message.trim(values))
+          in Array(String) then values.each { |value| encoder.encode_seen(io, key.name, value, name, Message.trim(value)) }
+          end
+        end
+      end
+
       def each(& : {String, String} ->) : Nil
         yield({":status", STATUSES[@status.code - 100]? || @status.code.to_s})
         # what `HTTP::Headers` has to go through them makes an array of every value
```

</details>

### F. Header names are hashed eight bytes at a time

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/header_key.cr b/src/http2/header_key.cr
new file mode 100644
index 0000000..deb3405
--- /dev/null
+++ b/src/http2/header_key.cr
@@ -0,0 +1,30 @@
+require "http/headers"
+
+# PROTOTYPE, meant for the standard library: `HTTP::Headers::Key#hash` mixes the
+# hasher once for every byte of a name. This does it once for eight.
+record HTTP::Headers::Key, name : String do
+  # Uppercase letters as lowercase ones, and `_` as `-`, as in `==`.
+  FOLD = StaticArray(UInt8, 256).new do |i|
+    byte = i.to_u8
+    case byte
+    when 0x41..0x5a then byte + 32
+    when 0x5f       then 0x2d_u8
+    else                 byte
+    end
+  end
+
+  def hash(hasher)
+    pointer = name.to_unsafe
+    left = name.bytesize
+    fold = FOLD.to_unsafe
+    hasher = left.hash(hasher)
+    while left > 0
+      word = 0_u64
+      Math.min(left, 8).times { |i| word = (word << 8) | fold[pointer[i]] }
+      hasher = word.hash(hasher)
+      pointer += 8
+      left -= 8
+    end
+    hasher
+  end
+end
diff --git a/src/http2/message.cr b/src/http2/message.cr
index 68ee276..d2dec7e 100644
--- a/src/http2/message.cr
+++ b/src/http2/message.cr
@@ -1,3 +1,4 @@
+require "./header_key"
 require "http/headers"
 
 module HTTP2
```

</details>

### G. Handlers get their turn while a body comes

<details><summary>Diff</summary>

```diff
diff --git a/src/http2/server/session.cr b/src/http2/server/session.cr
index a811345..eb50c58 100644
--- a/src/http2/server/session.cr
+++ b/src/http2/server/session.cr
@@ -24,6 +24,9 @@ module HTTP2
       TURN = 1.millisecond
       # How many of them may begin before the first response is sent.
       GATHERED = 8
+      # How much of request bodies is read before the handlers get their turn:
+      # what they did not read piles up, in memory that is slow by then.
+      BODY_TURN = 65_536
       # How long the client gets to answer that it knows this server is leaving.
       NOTICE_TIMEOUT = 1.second
 
@@ -41,6 +44,8 @@ module HTTP2
       @turn_over = false
       # Whether it was given up, and nothing came since.
       @resting = false
+      # Of request bodies, since others had their turn.
+      @body_read = 0
       # Why the connection ended: the first reason there was.
       @ending : Ending?
       @written = Channel(Nil).new
@@ -177,6 +182,10 @@ module HTTP2
         if stream = @connection.receive(header, @input.take(header.length))
           dispatch(stream)
         end
+        if header.type == Frame::Type::DATA && (@body_read += header.length) >= BODY_TURN
+          @body_read = 0
+          Response.let_others_run
+        end
         true
       end
 
```

</details>
