require "log/spec"
require "../spec_helper"
require "../../src/http2/server"
require "../support/certificate"
require "../support/client"
require "../support/peer"

private alias Code = HTTP2::ErrorCode
private alias Ending = HTTP2::Server::Ending
private alias Type = HTTP2::Frame::Type
private alias Flag = HTTP2::Frame::Flag

private def config(&) : HTTP2::Server::Config
  HTTP2::Server::Config.new.tap { |config| yield config }
end

private def goaway_of(client : Client) : Code?
  client.drain.goaway.try(&.code)
end

private def eventually(timeout = 2.seconds, &) : Nil
  deadline = Time.instant + timeout
  until yield
    fail "did not happen in #{timeout}" if Time.instant > deadline
    sleep 5.milliseconds
  end
end

# What the server allocates for each of *count* requests, sent *at_once*: they
# are made and read without allocating anything.
private def allocated(io : IO, client : Client, count : Int32, at_once : Int32) : Int64
  requests = IO::Memory.new
  ends = [0]
  count.times do |i|
    client.write_request(requests, "GET", "/")
    ends << requests.pos if (i + 1) % at_once == 0
  end
  received = Bytes.new(65_536)
  before = GC.stats.total_bytes
  ends.each_cons_pair do |from, to|
    io.write(requests.to_slice[from, to - from])
    io.flush
    left = at_once
    while left > 0
      frames = received[0, io.read(received)]
      until frames.empty?
        header = HTTP2::Frame::Header.parse(frames)
        left -= 1 if header.type <= Type::HEADERS && header.flag?(Flag::END_STREAM)
        frames += 9 + header.length
      end
    end
  end
  (GC.stats.total_bytes - before).to_i64 // count
end

private class FullDisk < Log::Backend
  def initialize
    super(:direct)
  end

  def write(entry : Log::Entry)
    raise "no space left"
  end
end

# A client that sent all it has to say already: reading from it never waits. It
# leaves once *answered* is closed, or when that takes too long.
private class Hasty < IO
  # How much the server took.
  getter taken = 0

  def initialize(@sent : Bytes, @answered : Channel(Nil))
  end

  def read(slice : Bytes) : Int32
    count = Math.min(slice.size, @sent.size - @taken)
    if count == 0
      select
      when @answered.receive?
      when timeout(2.seconds)
      end
    end
    @sent[@taken, count].copy_to(slice)
    @taken += count
    count
  end

  def write(slice : Bytes) : Nil
  end
end

# Yields a client whose connection is served by the only fiber that runs at a time.
private def in_one_lane(server : HTTP2::Server, &) : Nil
  ours, theirs = UNIXSocket.pair
  done = Channel(Nil).new
  HTTP2::Server::Lane.run(HTTP2::Server::Lane.first(1)) { server.serve(ours); done.send(nil) }
  yield Client.new(theirs)
  theirs.close
  done.receive
end

# Lets *client* be quiet, twice, and looks at what *server* keeps for it.
private def check_idle(client : Client, server : HTTP::Server) : Nil
  client.get("/large").body.size.should eq(1_000_000)
  session = server.http2_server.@sessions.first
  io = session.@transport.@io
  socket = io.is_a?(OpenSSL::SSL::Socket) ? io.@bio.to_reference.io : io
  2.times do
    session.@connection.@come_back.should be_nil
    eventually { session.@connection.@come_back }
    session.@input.@buffer.size.should eq(0)
    session.@buffers.@free.should be_empty
    session.@transport.@tls.try { |tls| tls.@buffer.size.should eq(0) }
    socket.as(TCPSocket).@in_buffer.null?.should be_true
    client.get("/version").text.should start_with("HTTP/2")
  end
end

# Leaves its mark on about *depth* times 8 KB of the stack.
@[NoInline]
private def use_stack(depth : Int32) : Int32
  room = uninitialized UInt8[8192]
  room.to_slice.fill(0xAA_u8)
  depth == 0 ? room[0].to_i : use_stack(depth - 1) + room[1]
end

# How many of the next *size* bytes of this fiber's stack `use_stack` wrote.
@[NoInline]
private def left_by_use_stack(size : Int32) : Int32
  here = 0
  (Pointer(UInt8).new(pointerof(here).address) - size).to_slice(size - 512).count(0xAA_u8)
end

# Leaves 64 MB that nobody uses.
@[NoInline]
private def fill_memory : Int32
  Array.new(64) { Bytes.new(1_048_576, 1_u8) }.size
end

# What the garbage collector has from the system, in use or not.
private def memory_held : Int64
  stats = GC.prof_stats
  stats.heap_size.to_i64 - stats.unmapped_bytes.to_i64
end

private def memory_in_use : Int64
  GC.collect
  stats = GC.stats
  stats.heap_size.to_i64 - stats.free_bytes.to_i64
end

# How much of the last 256 KB of this fiber's stack is not zero.
private def used_stack : Int32
  Bytes.new(Fiber.current.@stack.bottom.as(UInt8*) - 262_144, 262_144).count { |byte| byte != 0 }
end

describe HTTP2::Server do
  describe "requests and responses" do
    it "reach the handlers of an HTTP::Server" do
      with_server do |address|
        client = connect(address)
        response = client.get("/version")
        response.status.should eq(200)
        response.text.should eq("HTTP/2.0 GET example.com")
        response["content-length"].should eq("24")
        client.get("/address").text.should eq("Socket::IPAddress Socket::IPAddress true")
      end
    end

    it "share the port with HTTP/1.1" do
      with_server do |address, server|
        HTTP::Client.get("http://#{address}/version").body.should eq("HTTP/1.1 GET #{address}")
        connect(address).get("/version").status.should eq(200)
        server.http2_cleartext = false
        socket = TCPSocket.new(address.address, address.port)
        socket << HTTP2::PREFACE
        socket.gets.should eq("HTTP/1.1 400 Bad Request")
      end
    end

    it "carry large bodies both ways" do
      with_server do |address|
        client = connect(address)
        client.get("/large").body.size.should eq(1_000_000)
        body = Random.new(1).hex(200_000)
        client.wait(client.request("POST", "/echo", body: body)).text.should eq(body)
      end
    end

    it "gives each handler headers of its own" do
      handler = ->(context : HTTP::Server::Context) do
        headers = context.request.headers
        context.response.print("#{context.request.path} #{headers["X-A"]} #{headers["X-User"]?}")
        headers.get("X-A") << "3"
        headers["X-User"] = "the first one"
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        fields = [{"x-a", "1"}, {"x-a", "2"}]
        {"/", "/", "/b"}.each { |path| client.get(path, fields).text.should eq("#{path} 1,2 ") }
        client.get("/", fields + [{"x-user", "other"}]).text.should eq("/ 1,2 other")
      end
    end

    it "gives the handler a body that came, whole, before the handler ran" do
      with_server do |address|
        client = connect(address)
        client.get("/")
        both = IO::Memory.new
        fields = [{":method", "POST"}, {":scheme", "http"}, {":authority", "example.com"}, {":path", "/echo"}]
        HTTP2::Frame.write_headers(both, 3, HTTP2::HPACK::Encoder.new.encode(fields), false, 16_384)
        HTTP2::Frame.write(both, Type::DATA, Flag::END_STREAM, 3, "all at once".to_slice)
        client.io.write(both.to_slice)
        client.wait(3).text.should eq("all at once")
      end
    end

    it "have a body that does not pile up while the handler could read it" do
      size = 240_000
      sent = IO::Memory.new
      client = Client.new(sent)
      # more than 65,535 bytes may only come from who knows the server's settings
      client.send(Type::SETTINGS, Flag::ACK)
      id = client.write_request(sent, "POST", "/", last: false)
      (size // 16_000).times { HTTP2::Frame.write(sent, Type::DATA, 0_u8, id, Bytes.new(16_000)) }
      HTTP2::Frame.write(sent, Type::DATA, Flag::END_STREAM, id, Bytes.empty)

      answered = Channel(Nil).new
      hasty = Hasty.new(sent.to_slice, answered)
      read = ahead = 0
      handler = HTTP::Handler::HandlerProc.new do |context|
        body = context.request.body.not_nil!
        slice = Bytes.new(16_384)
        while (count = body.read(slice)) > 0
          ahead = Math.max(ahead, hasty.taken - read)
          read += count
        end
      ensure
        answered.close
      end
      done = Channel(Nil).new
      # with one thread the handler only runs when the one who reads lets it
      HTTP2::Server::Lane.run(HTTP2::Server::Lane.first(1)) { HTTP2::Server.new(handler).serve(hasty); done.send(nil) }
      done.receive
      read.should eq(size)
      # 64 KB, and what the server reads at once
      ahead.should be < 65_536 + 2 * HTTP2::Server::Input::LARGEST
    end

    {% if flag?(:linux) %}
      it "come soon when they are urgent, whatever was written before" do
        handler = HTTP::Handler::HandlerProc.new do |context|
          size = context.request.path == "/large" ? 8_000_000 : 10
          context.response.write(Bytes.new(size))
        end
        with_server(handler: handler) do |address|
          client = connect(address, [{4_u16, 10_000_000_u32}])
          client.window_update(0, 10_000_000)
          client.reading = false
          # or the system lets more and more be on its way
          client.io.as(TCPSocket).recv_buffer_size = 65_536
          large = client.request("GET", "/large", {"priority" => "i"})
          # as much is on its way as the system takes
          sleep 100.milliseconds
          before = client.responses[large].body
          client.wait(client.request("GET", "/", {"priority" => "u=0"})).ended?.should be_true
          before.size.should be < 1_000_000
        end
      end
    {% end %}

    it "say in a header how urgent they are" do
      handler = HTTP::Handler::HandlerProc.new do |context|
        context.response.headers["Priority"] = "u=1" if context.request.path == "/style"
        context.response.write(Bytes.new(200_000))
      end
      with_server(handler: handler) do |address|
        client = connect(address, [{4_u16, 1_000_000_u32}])
        client.reading = false
        image = client.responses[client.request("GET", "/image")]
        until image.body.size == 65_535
          client.read
        end
        style = client.responses[client.request("GET", "/style")]
        # both wait for the connection's window once there are the headers
        until style.fields.any?
          client.read
        end
        style["priority"].should eq("u=1")
        sleep 10.milliseconds
        client.window_update(0, 50_000)
        until style.body.size + image.body.size == 115_535
          client.read
        end
        style.body.size.should eq(50_000)
      end
    end

    it "run at the same time on one connection" do
      gate = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new do |context|
        gate.receive if context.request.path == "/wait"
        context.response.print(context.request.path)
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        waiting = client.request("GET", "/wait")
        client.get("/first").text.should eq("/first")
        gate.send(nil)
        client.wait(waiting).text.should eq("/wait")
      end
    end

    it "hold nothing of other ones, though their memory is used again" do
      secret = "secret" * 5000
      strays = 0
      handler = HTTP::Handler::HandlerProc.new do |context|
        response = context.response
        case context.request.path
        when "/secret" then response.print(secret)
        when "/raise"
          response.print(secret)
          raise "a bug"
        when "/reset"
          response.print(secret)
          response.reset
          response.print("clean")
        when "/stray"
          # a fiber the handler forgot, of a request the client cancels
          spawn do
            loop { response.write(secret.to_slice) }
          rescue HTTP::Server::ClientError | IO::Error
            strays += 1
          end
          sleep 1.millisecond
        when "/late"
          response.print("clean")
          response.close
          # the response has ended, and its memory with it
          expect_raises(IO::Error) { response.print(secret) }
        else
          # in small pieces, over a moment
          20.times { response.print(context.request.query); sleep 100.microseconds }
        end
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        Log.capture("http2.server") do
          20.times do |i|
            ids = %w(/clean?1 /secret /raise /reset /late /clean?2 /secret /clean?3).map { |path| {path, client.request("GET", path)} }
            client.reset(ids[6][1]) if i.odd?
            ids.each do |path, id|
              next if id == ids[6][1]
              response = client.wait(id)
              case path
              when "/secret" then response.text.should eq(secret)
              when "/raise"  then response.text.should_not contain("secret")
              when /clean/   then response.text.should eq(path[-1].to_s * 20)
              else                response.text.should eq("clean")
              end
            end
            stray = client.request("GET", "/stray")
            until client.responses[stray].body.size > 0
              client.read
            end
            client.reset(stray)
            %w(/clean?4 /reset).each { |path| client.get(path).text.should_not contain("secret") }
          end
          # each was refused
          limit = Time.instant + 2.seconds
          while strays < 20 && Time.instant < limit
            sleep 1.millisecond
          end
          strays.should eq(20)
          (limit - Time.instant).should be > 1.5.seconds
        end
      end
    end

    it "come whole after the connection was quiet, and gave its memory up" do
      with_tls_server do |address|
        client = Client.new(tls(address, "h2"))
        client.get("/large").body.size.should eq(1_000_000)
        client.request("GET", "/version") # its answer is not read before the pause
        sleep HTTP2::Server::Session::QUIET_TIME + 200.milliseconds
        client.get("/large").body.size.should eq(1_000_000)
        client.responses[3].text.should start_with("HTTP/2")
      end
    end

    it "have no body for HEAD, 204 and 304" do
      with_server do |address|
        client = connect(address)
        head = client.wait(client.request("HEAD", "/version"))
        {head.status, head["content-length"], head.body.size}.should eq({200, "25", 0})
        none = client.get("/204")
        {none.status, none["content-length"]?, none.body.size}.should eq({204, nil, 0})
        client.wait(client.request("HEAD", "/large")).body.size.should eq(0)
      end
    end

    it "send cookies and headers as HTTP/2 wants them" do
      with_server do |address|
        response = connect(address).get("/cookies")
        response.fields.select { |field| field[0] == "set-cookie" }.map(&.[1]).should eq(["a=1", "b=2"])
        response["connection"]?.should be_nil
        response["x-upper"].should eq("Kept")
        response["content-length"].should eq("0")
      end
    end

    it "say 100 when the client waits for it, once the body is read" do
      with_server do |address|
        client = connect(address)
        id = client.request("POST", "/echo", {"expect" => "100-continue"}, end_stream: false)
        until client.responses.has_key?(id)
          client.read
        end
        client.responses[id].status.should eq(100)
        client.data(id, "body")
        response = client.wait(id)
        response.interim.size.should eq(1)
        {response.status, response.text}.should eq({200, "body"})
        # a handler that does not read the body does not ask for it
        response = client.wait(client.request("POST", "/version", {"expect" => "100-continue"}, end_stream: false))
        response.interim.should be_empty
        response.status.should eq(200)
      end
    end

    it "hint at what to load before they are ready" do
      handler = HTTP::Handler::HandlerProc.new do |context|
        response = context.response
        response = response.as(HTTP2::Server::Response)
        response.early_hints(HTTP::Headers{"Link" => "</app.css>; rel=preload; as=style"})
        response.print("page")
        response.flush
        expect_raises(IO::Error, "already sent") { response.early_hints(HTTP::Headers.new) }
      end
      with_server(handler: handler) do |address|
        response = connect(address).get("/")
        response.interim.should eq([[{":status", "103"}, {"link", "</app.css>; rel=preload; as=style"}]])
        {response.status, response.text}.should eq({200, "page"})
      end
    end

    it "are as long as the client was told" do
      handler = ->(context : HTTP::Server::Context) do
        headers = context.response.headers
        case context.request.path
        when "/lower" then headers["content-length"] = "4"
        when "/twice" then headers["Content-Length"] = ["4", "4"]
        when "/late"  then context.response.content_length = 10
        end
        context.response.print("some")
        context.response.flush unless context.request.path == "/lower"
        # nobody hears of this any more
        headers["Content-Length"] = "4"
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        # in one piece, and by the header that is there then
        response = client.get("/lower")
        {response.fields, response.text, response.ended?}.should eq({[{":status", "200"}, {"content-length", "4"}], "some", true})
        response = client.get("/")
        {response["content-length"]?, response.text, response.ended?}.should eq({nil, "some", true})
        client.get("/late").reset.should eq(Code::INTERNAL_ERROR)
        client.get("/twice").reset.should eq(Code::INTERNAL_ERROR)
      end
    end

    it "end in an error when the handler fails" do
      with_server do |address|
        client = connect(address)
        Log.capture("http2.server") do
          client.get("/raise").status.should eq(500)
          client.get("/upgrade").status.should eq(500)
          # too late for a status: the client must see that it is not whole
          client.get("/late").reset.should eq(Code::INTERNAL_ERROR)
        end
        client.get("/short").reset.should eq(Code::INTERNAL_ERROR)
        client.get("/none").reset.should eq(Code::INTERNAL_ERROR)
        client.get("/").text.should eq("hello")
      end
    end
  end

  describe "the connection" do
    # A server that waits before it reads must hear of all that came until then.
    it "ends when the client leaves, after all it asked for" do
      with_server do |address|
        [0, 1, 100].each do |requests|
          [true, false].each do |together|
            client = connect(address)
            client.get("/") unless together
            bytes = IO::Memory.new
            ids = Array.new(requests) { client.write_request(bytes, "GET", "/version") }
            client.io.write(bytes.to_slice)
            Fiber.yield unless together
            client.io.as(TCPSocket).close_write
            client.io.as(TCPSocket).read_timeout = 2.seconds
            while client.read
            end
            ids.count { |id| client.responses[id].ended? }.should eq(requests)
          end
        end
      end
    end

    # To close one half is not to leave, however long the handlers take.
    it "waits for the handlers of a client that sends nothing more" do
      release = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new { |context| release.receive?; context.response.print("done") }
      with_server(handler: handler) do |address|
        client = connect(address)
        ids = Array.new(10) { client.request("GET", "/") }
        client.io.as(TCPSocket).close_write
        ended = Channel(Nil).new
        spawn { client.drain; ended.close }
        select
        when ended.receive? then fail "the connection ended before its requests were served"
        when timeout(100.milliseconds)
        end
        release.close
        ended.receive?
        ids.map { |id| client.responses[id].text }.should eq(["done"] * 10)
        ids.all? { |id| client.responses[id].ended? }.should be_true
        client.goaway.try(&.code).should eq(Code::NO_ERROR)
      end
    end

    it "tells a client that sends nothing more which responses don't fit in its windows" do
      with_server do |address|
        client = connect(address)
        small, large = client.request("GET", "/"), client.request("GET", "/large", {"priority" => "u=7"})
        client.io.as(TCPSocket).close_write
        # long before `stall_timeout`
        client.io.as(TCPSocket).read_timeout = 2.seconds
        client.drain
        client.responses[small].text.should eq("hello")
        client.responses[small].ended?.should be_true
        client.responses[large].reset.should eq(Code::CANCEL)
      end
    end

    it "ends within the time of a shutdown for a client that sends nothing more" do
      release = Channel(Nil).new
      called = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new { called.send(nil); release.receive? }
      with_server(handler: handler) do |address, server|
        client = connect(address)
        client.request("GET", "/")
        called.receive
        client.io.as(TCPSocket).close_write
        started = Time.instant
        server.http2_server.shutdown(100.milliseconds)
        (Time.instant - started).should be < 1.second
        server.http2_server.connections.should eq(0)
        client.drain.closed?.should be_true
        release.close
      end
    end

    it "ends for a client that is gone, though a handler does not return" do
      release = Channel(Nil).new
      called = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new { called.send(nil); release.receive? }
      with_server(config { |c| c.stall_timeout = 50.milliseconds }, handler) do |address, server|
        client = connect(address)
        client.request("GET", "/")
        called.receive
        client.io.close
        eventually { server.http2_server.connections == 0 }
        server.http2_server.stats.ended[Ending::ClientLeft].should eq(1)
        release.close
      end
    end

    it "takes what comes in parts of any size, each after all before was read" do
      with_server do |address|
        client = connect(address)
        # more than one read can take, exactly as much, and less
        [60_000, 32_786, 16_384, 1024, 1023, 1].each do |size|
          bytes = IO::Memory.new
          id = client.write_request(bytes, "POST", "/echo", last: false)
          count, rest = size.divmod(16_384)
          count.times { HTTP2::Frame.write(bytes, Type::DATA, 0_u8, id, Bytes.new(16_384)) }
          HTTP2::Frame.write(bytes, Type::DATA, Flag::END_STREAM, id, Bytes.new(rest))
          client.io.write(bytes.to_slice[0, 7])
          sleep 1.millisecond
          client.io.write(bytes.to_slice + 7)
          client.wait(id).body.size.should eq(size)
        end
      end
    end

    it "ends with a reason when the client breaks the protocol" do
      with_server do |address|
        client = connect(address)
        client.send(Type::DATA, 0_u8, 1, Bytes.new(1))
        goaway_of(client).should eq(Code::PROTOCOL_ERROR)
        client = connect(address, start: false)
        client.io << HTTP2::PREFACE.sub("SM", "XX") << "\0" * 100
        goaway_of(client).should eq(Code::PROTOCOL_ERROR)
        client = connect(address)
        # refused before the payload is waited for
        HTTP2::Frame::Header.new(1_000_000, Type::DATA, 0_u8, 1_u32).write(client.io)
        goaway_of(client).should eq(Code::FRAME_SIZE_ERROR)
      end
    end

    it "ends without a reset for a client still sending, which could lose the reason" do
      with_server do |address|
        client = connect(address)
        client.get("/")
        client.send(Type::PING, 0_u8, 1, Bytes.new(8))
        until client.goaway
          client.read
        end
        # a closed socket would answer the first write with a reset, and the next one would fail
        3.times { client.io.write(Bytes.new(1000)); sleep 5.milliseconds }
        goaway_of(client).should eq(Code::PROTOCOL_ERROR)
      end
    end

    it "ends when the client goes, and its handlers learn it" do
      failure = Channel(Exception?).new(1)
      handler = HTTP::Handler::HandlerProc.new do |context|
        begin
          context.request.body.not_nil!.gets_to_end
          failure.send(nil)
        rescue ex : IO::Error
          failure.send(ex)
        end
      end
      with_server(handler: handler) do |address, server|
        client = connect(address)
        id = client.request("POST", "/", end_stream: false)
        client.data(id, "part", end_stream: false)
        sleep 20.milliseconds
        client.io.close
        failure.receive.should be_a(IO::Error)
        eventually { server.http2_server.connections == 0 }
      end
    end
  end

  it "is not surprised by a client that left before its connection began" do
    listener = TCPServer.new("127.0.0.1", 0)
    client = TCPSocket.new("127.0.0.1", listener.local_address.port)
    socket = listener.accept
    client.linger = 0
    client.close
    expect_raises(Socket::Error) { socket.remote_address }
    HTTP2::Server.new(->(_context : HTTP::Server::Context) { }).serve(socket)
  ensure
    socket.try(&.close)
    listener.try(&.close)
  end

  describe "memory" do
    it "is little for a small request, alone or with others" do
      handler = HTTP::Handler::HandlerProc.new do |context|
        context.response.content_type = "text/plain"
        context.response.print "ok"
      end
      server = HTTP2::Server.new(handler)
      ours, theirs = UNIXSocket.pair
      done = Channel(Nil).new
      # as with `HTTP::Server#threads`: more handlers at the very same time need more
      HTTP2::Server::Lane.run(HTTP2::Server::Lane.first(1)) { server.serve(ours); done.send(nil) }
      client = Client.new(theirs)
      10.times { client.get("/") }
      alone = allocated(theirs, client, 1000, at_once: 1)
      together = allocated(theirs, client, 1000, at_once: 10)
      Math.max(alone, together).should be < 1_500
      theirs.close
      done.receive
    end
  end

  describe "memory for response headers" do
    it "is little for those that are set each time" do
      names = Array.new(30) { |i| "X-Field-#{i}" }
      handler = HTTP::Handler::HandlerProc.new do |context|
        names.each { |name| context.response.headers[name] = "value" }
      end
      in_one_lane(HTTP2::Server.new(handler)) do |client|
        10.times { client.get("/") }
        allocated(client.io, client, 500, at_once: 10).should be < 3_600
      end
    end
  end

  describe "an idle connection" do
    it "has no buffer, and no fiber that writes" do
      with_server { |address, server| check_idle(connect(address), server) }
    end

    it "has none over TLS either" do
      with_tls_server { |address, server| check_idle(Client.new(tls(address, "h2")), server) }
    end

    it "is told when it ends, and gets what a handler writes late" do
      late = HTTP::Handler::HandlerProc.new do |context|
        2.times do
          context.response.print("part")
          context.response.flush
          sleep HTTP2::Server::Session::QUIET_TIME + 200.milliseconds if context.request.path == "/slow"
        end
      end
      with_server(config(&.idle_timeout = 1300.milliseconds), late) do |address|
        client = connect(address)
        client.get("/slow").text.should eq("partpart")
        client.get("/").text.should eq("partpart")
        goaway_of(client).should eq(Code::NO_ERROR)
      end
    end

    it "costs little memory" do
      with_server do |address, server|
        request = IO::Memory.new
        request << HTTP2::PREFACE
        HTTP2::Frame.write_settings(request, [] of {UInt16, UInt32})
        HTTP2::Frame.write_headers(request, 1_u32, HTTP2::HPACK::Encoder.new.encode([{":method", "GET"}, {":scheme", "http"}, {":path", "/version"}]), true, 16_384)
        before = memory_in_use
        clients = Array.new(200) do
          TCPSocket.new(address.address, address.port).tap { |client| client.sync = true; client.write(request.to_slice) }
        end
        sessions = server.http2_server.@sessions
        eventually(5.seconds) { sessions.size == 200 && sessions.all? { |session| session.@connection.@come_back } }
        # the clients' sockets are in it
        ((memory_in_use - before) // 200).should be < 10_000
        clients.each(&.close)
      end
    end
  end

  describe "a fiber's stack" do
    it "goes back to the system where it was used once" do
      left = Channel(Int32).new
      spawn do
        use_stack(20)
        HTTP2::Server::Memory.trim_stack
        left.send(used_stack)
      end
      left.receive.should be < 16_384
    end

    it "keeps nothing of the fiber that had it before" do
      left = Channel(Int32).new
      spawn do
        use_stack(20)
        HTTP2::Server::Memory.clear_stack
        left.send(left_by_use_stack(3000))
      end
      left.receive.should eq(0)
    end
  end

  describe ".give_memory_back" do
    it "returns what was collected to the system" do
      fill_memory
      before = memory_held
      HTTP2::Server.give_memory_back
      (before - memory_held).should be > 32 * 1_048_576
    end
  end

  describe "a response that was sent" do
    it "is over at once, however busy the server is" do
      peer = Peer.ready
      config = HTTP2::Server::Config.new
      response = HTTP2::Server::Response.new(peer.connection, peer.request!(1), nil, config, HTTP2::Server::Buffers.new)

      # the event loop only gets its turn when no fiber can run
      turns, busy = 0, true
      spawn do
        while busy && (turns += 1) < 100_000
          Fiber.current.enqueue
          Fiber.suspend
        end
      end
      spawn { peer.output; peer.connection.give_back }
      # returns when it was sent from where it is
      response.write(Bytes.new(20_000))
      busy = false
      turns.should be < 100_000
    end
  end

  describe "a bug below the connection" do
    it "ends it with a reason when reading fails" do
      with_faulty_connection do |client, socket, ended, server|
        client.get("/").text.should eq("hello")
        Log.capture("http2.server") do |logs|
          socket.fail_to_read = true
          client.send(Type::PING, 0_u8, 0, Bytes.new(8))
          goaway_of(client).should eq(Code::INTERNAL_ERROR)
          logs.check(:error, /while reading/)
        end
        ended.receive
        server.stats.ended[Ending::InternalError].should eq(1)
      end
    end

    it "ends it, and the handlers, when writing fails" do
      with_faulty_connection do |client, socket, ended, server|
        client.get("/").text.should eq("hello")
        Log.capture("http2.server") do |logs|
          socket.fail_to_write = true
          # nothing would ever tell this handler
          client.request("POST", "/", end_stream: false)
          client.request("GET", "/")
          ended.receive
          logs.check(:error, /while writing/)
          server.stats.ended[Ending::InternalError].should eq(1)
        end
        client.drain
      end
    end
  end

  describe "time limits" do
    it "ends a connection whose client takes the last bytes too slowly" do
      with_faulty_connection(config { |c| c.write_timeout = 200.milliseconds }) do |client, socket, ended|
        # every write moves on, a little at a time
        socket.slow = true
        client.request("GET", "/large")
        sleep 50.milliseconds
        # breaks the protocol
        client.send(Type::PING, 0_u8, 1, Bytes.new(8))
        started = Time.instant
        ended.receive
        (Time.instant - started).should be < 500.milliseconds
      end
    end

    it "ends a connection that stops in the preface, or before its settings" do
      with_server(config { |c| c.handshake_timeout = 50.milliseconds }) do |address|
        client = connect(address, start: false)
        client.io << HTTP2::PREFACE[0, 10]
        client.drain
        client = connect(address, start: false)
        client.io << HTTP2::PREFACE
        frame = nil
        while read = Wire.read?(client.io)
          frame = read
        end
        frame.not_nil!.code.should eq(Code::SETTINGS_TIMEOUT)
      end
    end

    it "ends an idle connection, whatever PINGs it gets" do
      with_server(config { |c| c.idle_timeout = 100.milliseconds }) do |address|
        client = connect(address)
        client.get("/").text.should eq("hello")
        started = Time.instant
        spawn do
          40.times { client.send(Type::PING, 0_u8, 0, Bytes.new(8)); sleep 10.milliseconds }
        rescue IO::Error
        end
        goaway_of(client).should eq(Code::NO_ERROR)
        (Time.instant - started).should be < 300.milliseconds
      end
    end

    it "ends a frame that takes too long, though its bytes keep coming" do
      with_server(config { |c| c.read_timeout = 100.milliseconds }) do |address|
        client = connect(address)
        client.get("/")
        started = Time.instant
        HTTP2::Frame::Header.new(1000, Type::PING, 0_u8, 0_u32).write(client.io)
        spawn do
          60.times { client.io.write_byte(0_u8); sleep 10.milliseconds }
        rescue IO::Error
        end
        client.drain
        (Time.instant - started).should be < 400.milliseconds
      end
    end

    it "ends a header block that is not finished" do
      with_server(config { |c| c.read_timeout = 100.milliseconds }) do |address|
        client = connect(address)
        client.get("/")
        client.send(Type::HEADERS, 0_u8, 3, Bytes[0x82])
        goaway_of(client).should eq(Code::PROTOCOL_ERROR)
      end
    end

    it "asks a silent client if it is there, and ends when it is not" do
      release = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new { |context| release.receive?; context.response.print("done") }
      with_server(config { |c| c.stall_timeout = 50.milliseconds }, handler) do |address, server|
        # answers PING while it reads
        client = connect(address)
        id = client.request("GET", "/")
        spawn { sleep 200.milliseconds; release.close }
        client.wait(id).text.should eq("done")
      end
      release = Channel(Nil).new
      with_server(config { |c| c.stall_timeout = 50.milliseconds }, handler) do |address, server|
        gone = connect(address)
        gone.request("GET", "/")
        eventually { server.http2_server.connections == 1 }
        eventually { server.http2_server.connections == 0 }
        release.close
      end
    end

    it "gives up a response the client does not take" do
      failure = Channel(Exception).new(1)
      handler = HTTP::Handler::HandlerProc.new do |context|
        begin
          context.response.write(Bytes.new(200_000))
        rescue ex : HTTP::Server::ClientError
          failure.send(ex)
          raise ex
        end
      end
      with_server(config { |c| c.stall_timeout = 50.milliseconds }, handler) do |address|
        client = connect(address, [{4_u16, 10_u32}])
        client.reading = false
        response = client.wait(client.request("GET", "/"))
        failure.receive.cause.should be_a(IO::TimeoutError)
        response.reset.should eq(Code::CANCEL)
        response.body.size.should eq(10)
      end
    end

    it "gives up a short response the client does not take, after its handler returned" do
      with_server(config { |c| c.stall_timeout = 50.milliseconds }) do |address|
        client = connect(address, [{4_u16, 0_u32}])
        client.wait(client.request("GET", "/")).reset.should eq(Code::CANCEL)
      end
    end

    it "gives up all short responses the client does not take, whatever else it takes" do
      with_server(config { |c| c.stall_timeout = 100.milliseconds }) do |address|
        client = connect(address, [{4_u16, 0_u32}])
        client.reading = false
        ignored = Array.new(5) { client.request("GET", "/") }
        taken = client.request("GET", "/large")
        spawn do
          200.times { client.window_update(taken, 1000); sleep 5.milliseconds }
        rescue IO::Error
        end
        started = Time.instant
        ignored.each { |id| client.wait(id).reset.should eq(Code::CANCEL) }
        (Time.instant - started).should be_close(100.milliseconds, 90.milliseconds)
        client.responses[taken].reset.should be_nil
      end
    end

    it "gives up a request body, and a response, that move too slowly" do
      slow = config { |c| c.stall_timeout = 100.milliseconds; c.min_transfer_rate = 1000 }
      handler = HTTP::Handler::HandlerProc.new do |context|
        context.request.method == "POST" ? context.request.body.try(&.skip_to_end) : context.response.write(Bytes.new(200_000))
      end
      with_server(slow, handler) do |address|
        client = connect(address, [{4_u16, 10_u32}])
        client.reading = false
        upload = client.request("POST", "/", end_stream: false)
        download = client.request("GET", "/")
        # each byte comes well within `stall_timeout`
        spawn do
          100.times do
            client.data(upload, "a", end_stream: false)
            client.window_update(download, 1)
            sleep 10.milliseconds
          end
        rescue IO::Error
        end
        started = Time.instant
        Log.capture("http2.server") do
          client.wait(upload).status.should eq(500)
          client.wait(download).reset.should eq(Code::CANCEL)
        end
        (Time.instant - started).should be < 600.milliseconds
      end
    end

    it "lets go on what moves fast enough, and what waits for its turn" do
      steady = config { |c| c.stall_timeout = 60.milliseconds; c.min_transfer_rate = 1000 }
      with_server(steady) do |address|
        client = connect(address)
        id = client.request("POST", "/echo", end_stream: false)
        20.times { client.data(id, "a" * 100, end_stream: false); sleep 10.milliseconds }
        client.data(id, "")
        client.wait(id).body.size.should eq(2000)
        # the first is sent whole, slowly: the second does nothing wrong
        client.reading = false
        first = client.request("GET", "/large", {"priority" => "u=0"})
        second = client.request("GET", "/large", {"priority" => "u=7"})
        client.window_update(first, 1_000_000)
        client.window_update(second, 1_000_000)
        spawn do
          60.times { client.window_update(0, 34_000); sleep 5.milliseconds }
        end
        client.wait(first).body.size.should eq(1_000_000)
        client.wait(second).body.size.should eq(1_000_000)
      end
    end

    it "gives up a request body that does not come" do
      with_server(config { |c| c.stall_timeout = 50.milliseconds }) do |address|
        client = connect(address)
        Log.capture("http2.server") do |logs|
          client.wait(client.request("POST", "/echo", end_stream: false)).status.should eq(500)
          logs.check(:error, /Unhandled exception/)
        end
        client.get("/").text.should eq("hello")
      end
    end
  end

  describe "requests of one connection" do
    it "don't wait for handlers that do" do
      release = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new do |context|
        release.receive? if context.request.path == "/wait"
        context.response.print("done")
      end
      in_one_lane(HTTP2::Server.new(handler)) do |client|
        blocked, quick = [] of UInt32, [] of UInt32
        requests = IO::Memory.new
        40.times { |i| (i.even? ? blocked : quick) << client.write_request(requests, "GET", i.even? ? "/wait" : "/") }
        client.io.write(requests.to_slice)
        quick.each { |id| client.wait(id).text.should eq("done") }
        # those that come later as well
        client.get("/").text.should eq("done")
        client.responses.count { |id, response| id.in?(blocked) && response.ended? }.should eq(0)
        release.close
        blocked.each { |id| client.wait(id).text.should eq("done") }
      end
    end

    it "are served after one whose handler fails" do
      handler = HTTP::Handler::HandlerProc.new do |context|
        raise "oops" if context.request.path == "/fail"
        context.response.print("done")
      end
      in_one_lane(HTTP2::Server.new(handler)) do |client|
        requests = IO::Memory.new
        ids = Array.new(6) { |i| client.write_request(requests, "GET", i.even? ? "/fail" : "/") }
        Log.capture("http2.server") do
          client.io.write(requests.to_slice)
          ids.map { |id| client.wait(id).status }.should eq([500, 200] * 3)
        end
      end
    end

    it "are served after one whose failure could not even be logged" do
      config = HTTP2::Server::Config.new
      config.max_concurrent_streams = 1
      failing = Channel(Nil).new(1)
      handler = HTTP::Handler::HandlerProc.new do |context|
        if context.request.path == "/fail"
          failing.send(nil)
          raise "oops: this and the next error are part of a spec"
        end
        context.response.print("done")
      end
      disk = FullDisk.new
      Log.builder.bind("http2.server", :error, disk)
      begin
        in_one_lane(HTTP2::Server.new(handler, config)) do |client|
          failed = client.request("GET", "/fail")
          failing.receive
          client.reset(failed)
          client.get("/").text.should eq("done")
        end
      ensure
        Log.builder.unbind("http2.server", :error, disk)
      end
    end

    it "don't reach a handler when they are cancelled before their turn" do
      served = [] of String
      handler = HTTP::Handler::HandlerProc.new { |context| served << context.request.path }
      in_one_lane(HTTP2::Server.new(handler)) do |client|
        requests = IO::Memory.new
        client.write_request(requests, "GET", "/first")
        cancelled = client.write_request(requests, "GET", "/cancelled")
        HTTP2::Frame.write_rst_stream(requests, cancelled, Code::CANCEL)
        last = client.write_request(requests, "GET", "/last")
        client.io.write(requests.to_slice)
        client.wait(last).status.should eq(200)
        served.should eq(["/first", "/last"])
      end
    end

    it "let those of others have their turn" do
      served = 0
      handler = HTTP::Handler::HandlerProc.new do |context|
        next unless context.request.path == "/busy"
        served += 1
        started = Time.instant
        while Time.instant - started < 1.millisecond
        end
      end
      server = HTTP2::Server.new(handler)
      in_one_lane(server) do |busy|
        in_one_lane(server) do |other|
          other.get("/")
          requests = IO::Memory.new
          100.times { busy.write_request(requests, "GET", "/busy") }
          busy.io.write(requests.to_slice)
          eventually { served > 0 }
          other.get("/").status.should eq(200)
          served.should be < 50
        end
      end
    end
  end

  it "runs no more handlers at once than streams, though clients cancel" do
    running = 0
    most = 0
    served = 0
    release = Channel(Nil).new
    handler = HTTP::Handler::HandlerProc.new do |_|
      running += 1
      served += 1
      most = Math.max(most, running)
      release.receive?
      running -= 1
    end
    with_server(config { |c| c.max_concurrent_streams = 5 }, handler) do |address|
      client = connect(address)
      begun = Array.new(5) { client.request("GET", "/") }
      eventually { running == 5 }
      begun.each { |id| client.reset(id) }
      95.times { client.reset(client.request("GET", "/")) }
      last = client.request("GET", "/")
      # cancelled with nothing after them
      3.times { client.reset(client.request("GET", "/")) }
      sleep 50.milliseconds
      most.should eq(5)
      release.close
      client.wait(last).status.should eq(200)
      # those cancelled before their turn never ran
      served.should eq(6)
      most.should eq(5)
    end
  end

  describe "#stats" do
    it "says how many connections and requests there were, and why connections ended" do
      quick = config do |config|
        config.handshake_timeout = config.read_timeout = 100.milliseconds
        config.stall_timeout = 50.milliseconds
        config.idle_timeout = 200.milliseconds
      end
      handler = HTTP::Handler::HandlerProc.new { |context| sleep 1.second if context.request.path == "/slow" }
      with_server(quick, handler) do |address, server|
        stats = -> { server.http2_server.stats }
        ended = ->(ending : Ending, count : Int32) do
          eventually { stats.call.ended[ending] == count }
          eventually { stats.call.open == 0 }
          stats.call.ended.values.sum.should eq(stats.call.connections)
        end
        stats.call.ended.values.sum.should eq(0)

        client = connect(address)
        2.times { client.get("/") }
        stats.call.open.should eq(1)
        client.io.close
        ended.call(Ending::ClientLeft, 1)
        stats.call.requests.should eq(2)

        connect(address).tap(&.get("/")).drain
        ended.call(Ending::Idle, 1)

        # no settings, half a frame, no answer to a PING
        connect(address, start: false).io.tap { |io| io << HTTP2::PREFACE }.gets_to_end
        ended.call(Ending::Timeout, 1)
        connect(address).io.tap { |io| io.write(Bytes[0, 0]) }.gets_to_end
        ended.call(Ending::Timeout, 2)
        silent = connect(address)
        silent.request("GET", "/slow")
        eventually { stats.call.ended[Ending::Timeout] == 3 }

        connect(address).tap(&.send(Type::DATA, 0_u8, 1, Bytes.new(1))).drain
        ended.call(Ending::ProtocolError, 1)
        stats.call.ended[Ending::Flood].should eq(0)
      end
    end

    it "counts those ended by a shutdown" do
      with_server do |address, server|
        connect(address).get("/")
        server.http2_server.shutdown(50.milliseconds)
        server.http2_server.stats.ended[Ending::Shutdown].should eq(1)
      end
    end

    it "counts floods, and logs one of many" do
      with_server(config { |config| config.control_burst = 10 }) do |address, server|
        Log.capture("http2.server", :warn) do |logs|
          3.times do
            client = connect(address)
            pings = IO::Memory.new
            20.times { HTTP2::Frame.write(pings, Type::PING, 0_u8, 0_u32, Bytes.new(8)) }
            client.io.write(pings.to_slice)
            client.drain
          end
          eventually { server.http2_server.stats.ended[Ending::Flood] == 3 }
          logs.check(:warn, /Disconnected 127\.0\.0\.1:\d+ for a flood: too many frames without use$/)
          logs.empty
        end
      end
    end

    it "says how many floods were not logged" do
      counters = HTTP2::Server::Counters.new
      now = Time.instant
      Log.capture("http2.server") do |logs|
        5.times { |i| counters.flood(nil, "pings", now + i.seconds) }
        counters.flood(nil, "pings", now + 10.seconds)
        logs.check(:warn, "Disconnected an HTTP/2 client for a flood: pings")
        logs.check(:warn, "Disconnected an HTTP/2 client for a flood: pings (and 4 more since the last time)")
        logs.empty
      end
    end
  end

  describe "#shutdown" do
    it "lets requests end, and takes no more" do
      entered = Channel(Nil).new
      release = Channel(Nil).new
      handler = HTTP::Handler::HandlerProc.new do |context|
        entered.send(nil)
        release.receive
        context.response.print("done")
      end
      with_server(handler: handler) do |address, server|
        client = connect(address)
        id = client.request("GET", "/")
        entered.receive
        finished = Channel(Nil).new
        spawn { server.http2_server.shutdown(5.seconds); finished.send(nil) }
        until client.goaway.try(&.number) == id
          client.read
        end
        client.request("GET", "/late")
        release.send(nil)
        client.wait(id).text.should eq("done")
        client.drain
        client.goaway.try(&.code).should eq(Code::NO_ERROR)
        client.responses.has_key?(id + 2).should be_false
        finished.receive
        server.http2_server.connections.should eq(0)
      end
    end

    it "does not wait for clients that are idle or gone" do
      with_server do |address, server|
        idle = connect(address)
        idle.get("/")
        started = Time.instant
        # never answers the PING
        server.http2_server.shutdown(10.seconds)
        (Time.instant - started).should be < 3.seconds
        server.http2_server.connections.should eq(0)
      end
    end

    it "ends what is left when the time is over" do
      with_server(handler: HTTP::Handler::HandlerProc.new { |context| context.response.write(Bytes.new(1_000_000)) }) do |address, server|
        client = connect(address)
        client.reading = false
        id = client.request("GET", "/")
        until client.responses[id].body.size == 65_535
          client.read
        end
        started = Time.instant
        server.http2_server.shutdown(100.milliseconds)
        (Time.instant - started).should be < 3.seconds
        server.http2_server.connections.should eq(0)
      end
    end
  end

  describe "over TLS" do
    it "is chosen by ALPN, and HTTP/1.1 stays" do
      with_tls_server do |address|
        socket = tls(address, "h2")
        socket.alpn_protocol.should eq("h2")
        client = Client.new(socket)
        client.get("/version").text.should eq("HTTP/2.0 GET example.com")
        client.get("/large").body.size.should eq(1_000_000)
        client.send(Type::DATA, 0_u8, 9, Bytes.new(1))
        goaway_of(client).should eq(Code::PROTOCOL_ERROR)

        socket = tls(address, nil)
        socket << "GET /version HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
        socket.flush
        socket.gets_to_end.should end_with("HTTP/1.1 GET a")
      end
    end

    it "answers all that a client asked for before it said that it sends nothing more" do
      with_tls_server do |address|
        client = Client.new(tls(address, "h2"))
        ids = Array.new(100) { client.request("GET", "/version") }
        # `close` would not read what comes after it
        LibSSL.ssl_shutdown(client.io.as(OpenSSL::SSL::Socket).@ssl)
        client.drain
        ids.count { |id| client.responses[id].ended? }.should eq(100)
      end
    end

    it "ends a handshake that takes too long, though its bytes keep coming" do
      with_tls_server do |address, server|
        server.http2.handshake_timeout = 100.milliseconds
        socket = TCPSocket.new(address.address, address.port)
        socket.read_timeout = 2.seconds
        started = Time.instant
        # the beginning of a large record
        socket.write(Bytes[22, 3, 1, 2, 0, 1, 0, 1, 252, 3, 3])
        spawn do
          100.times { socket.write_byte(0_u8); sleep 10.milliseconds }
        rescue IO::Error
        end
        begin
          socket.getb_to_end
        rescue ex : IO::Error
          raise ex if ex.is_a?(IO::TimeoutError)
        end
        (Time.instant - started).should be < 400.milliseconds
      end
    end

    it "is refused with a weak cipher suite" do
      with_tls_server do |address|
        { {"AES128-SHA", Code::INADEQUATE_SECURITY}, {"ECDHE-RSA-AES128-SHA", Code::INADEQUATE_SECURITY} }.each do |cipher, code|
          goaway_of(Client.new(tls(address, "h2", cipher))).should eq(code)
        end
        Client.new(tls(address, "h2", "ECDHE-RSA-AES128-GCM-SHA256")).get("/").text.should eq("hello")
      end
    end

    it "knows the cipher suites RFC 9113 forbids" do
      %w(ECDHE-RSA-AES128-GCM-SHA256 ECDHE-ECDSA-CHACHA20-POLY1305 DHE-RSA-AES256-GCM-SHA384 ECDHE-ECDSA-AES128-CCM).each do |name|
        HTTP2::Server::Transport.adequate_cipher?(name).should be_true
      end
      %w(AES128-GCM-SHA256 ECDHE-RSA-AES128-SHA256 DHE-RSA-AES256-SHA ADH-AES128-GCM-SHA256 DES-CBC3-SHA).each do |name|
        HTTP2::Server::Transport.adequate_cipher?(name).should be_false
      end
    end
  end
end

# A socket with bugs, each of which shows once.
private class FaultySocket < TCPSocket
  property? fail_to_read = false
  property? fail_to_write = false
  property? slow = false

  def unbuffered_read(slice : Bytes) : Int32
    count = super
    return count unless fail_to_read?
    @fail_to_read = false
    raise "a bug"
  end

  def unbuffered_write(slice : Bytes) : Nil
    if slow?
      while slice.size > 1000
        super(slice[0, 1000])
        slice += 1000
        sleep 20.milliseconds
      end
    end
    return super unless fail_to_write?
    @fail_to_write = false
    raise "a bug"
  end
end

# Yields a client, the server's end of its connection, and a channel that
# receives when the server is done with it.
private def with_faulty_connection(config : HTTP2::Server::Config = HTTP2::Server::Config.new, &) : Nil
  config.linger_timeout = 50.milliseconds
  server = HTTP2::Server.new(config) do |context|
    context.request.body.try(&.skip_to_end)
    context.response.write(context.request.path == "/large" ? Bytes.new(1_000_000) : "hello".to_slice)
  end
  TCPServer.open("127.0.0.1", 0) do |listener|
    socket = FaultySocket.new("127.0.0.1", listener.local_address.port)
    client = Client.new(listener.accept)
    ended = Channel(Nil).new(1)
    spawn do
      server.serve(socket)
    ensure
      socket.close
      ended.send(nil)
    end
    yield client, socket, ended, server
    client.io.close
  end
end

private def with_tls_server(&) : Nil
  server = HTTP::Server.new do |http|
    case http.request.path
    when "/version" then http.response.print("#{http.request.version} #{http.request.method} #{http.request.headers["Host"]}")
    when "/large"   then http.response.write(Bytes.new(1_000_000))
    else                 http.response.print("hello")
    end
  end
  server.http2.linger_timeout = 50.milliseconds
  address = server.bind_tls("127.0.0.1", 0, Certificate.context)
  spawn server.listen
  begin
    yield address, server
  ensure
    server.close
    server.http2_server.shutdown(100.milliseconds)
  end
end

private def tls(address : Socket::IPAddress, protocol : String?, cipher : String? = nil) : OpenSSL::SSL::Socket::Client
  context = OpenSSL::SSL::Context::Client.insecure
  context.alpn_protocol = protocol if protocol
  if cipher
    context.ciphers = "#{cipher}:@SECLEVEL=0"
    context.add_options(OpenSSL::SSL::Options::NO_TLS_V1_3)
  end
  OpenSSL::SSL::Socket::Client.new(TCPSocket.new(address.address, address.port), context)
end
