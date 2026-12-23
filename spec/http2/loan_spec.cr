require "../spec_helper"
require "../../src/http2/server"
require "../support/certificate"
require "../support/client"
require "../support/peer"

private def loan(peer : Peer, size = 40_000) : HTTP2::Stream
  stream = peer.request!(1)
  peer.respond(stream, end_stream: false)
  peer.connection.lend(stream, Bytes.new(size, 'a'.ord.to_u8)).should be_true
  stream
end

private def take(peer : Peer, room = 1_000_000) : HTTP2::Output
  HTTP2::Output.new(takes_pieces: true).tap { |output| peer.connection.take(output, room) }
end

describe "a large part of a response" do
  describe "in the memory of its handler" do
    it "is sent after what was written before" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.respond(stream, end_stream: false)
      peer.connection.write(stream, "small".to_slice)
      peer.connection.lend(stream, Bytes.new(20_000)).should be_true
      peer.said.should eq(["HEADERS 1", "DATA 1 5", "DATA 1 16384", "DATA 1 3616"])
      peer.connection.returned?(stream).should be_true
      peer.connection.finish(stream)
      peer.said.should eq(["DATA 1 0 END"])
    end

    it "is not copied, and returned when it was sent" do
      peer = Peer.ready
      stream = loan(peer)
      peer.connection.returned?(stream).should be_false
      output = take(peer)
      output.pieces.map(&.bytes.size).should eq([16_384, 16_384, 7232])
      peer.connection.returned?(stream).should be_false
      peer.connection.give_back
      peer.connection.returned?(stream).should be_true
    end

    it "keeps to the client's windows" do
      peer = Peer.ready
      stream = loan(peer, 100_000)
      take(peer).pieces.sum(&.bytes.size).should eq(65_535)
      peer.connection.give_back
      peer.connection.returned?(stream).should be_false
      peer.window_update(0, 100_000)
      take(peer).size.should eq(0)
      peer.window_update(1, 100_000)
      take(peer).size.should eq(34_465 + 3 * 9)
      peer.connection.give_back
      peer.connection.returned?(stream).should be_true
    end

    it "takes the end of the response with it, and is returned all the same" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.respond(stream, end_stream: false)
      peer.connection.lend(stream, Bytes.new(20_000), last: true).should be_true
      # its handler waits for the client: nobody else has to
      peer.connection.give_up_slow.should be_nil
      sent = peer.output { peer.connection.returned?(stream).should be_false }
      sent.map(&.end_stream?).should eq([false, false, true])
      peer.connection.returned?(stream).should be_true
      peer.connection.open?(stream).should be_false
      peer.connection.idle_since.should_not be_nil
      expect_raises(IO::Error, "ended") { peer.connection.lend(stream, Bytes.new(20_000)) }
    end

    it "leaves the end for later while there is more of the request to read" do
      {false, true}.each do |whole|
        peer = Peer.ready
        stream = peer.request!(1, Peer::POST, end_stream: false)
        peer.data(1, "question", end_stream: whole)
        peer.respond(stream, end_stream: false)
        peer.connection.lend(stream, Bytes.new(20_000), last: true).should be_true
        peer.said.should eq(["HEADERS 1", "DATA 1 16384", "DATA 1 3616"])
        peer.connection.returned?(stream).should be_true
        peer.connection.read(stream, Bytes.new(100)).should eq(8)
        peer.connection.finish(stream)
        peer.said.first.should eq("DATA 1 0 END")
      end
    end

    it "is not returned as sent when the request ends before the last of it is" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.respond(stream, end_stream: false)
      peer.connection.lend(stream, Bytes.new(100_000), last: true).should be_true
      peer.output.last.end_stream?.should be_false
      peer.reset(1)
      expect_raises(IO::Error, "cancelled") { peer.connection.returned?(stream) }
      peer.said.should be_empty
    end

    it "is only one at a time" do
      peer = Peer.ready
      stream = loan(peer)
      peer.connection.lend(stream, Bytes.new(20_000)).should be_false
      take(peer)
      peer.connection.lend(stream, Bytes.new(20_000)).should be_false
      peer.connection.give_back
      peer.connection.lend(stream, Bytes.new(20_000)).should be_true
    end

    it "is returned at once when the request ends before any of it is sent" do
      peer = Peer.ready
      stream = loan(peer)
      peer.reset(1)
      expect_raises(IO::Error, "cancelled") { peer.connection.returned?(stream) }
      take(peer).pieces.should be_empty
    end

    it "is not returned while it is being sent, though the request ends" do
      {->(peer : Peer) { peer.reset(1) }, ->(peer : Peer) { peer.connection.close }}.each do |ending|
        peer = Peer.ready
        stream = loan(peer)
        take(peer, 100).pieces.size.should eq(1)
        ending.call(peer)
        peer.connection.returned?(stream).should be_false
        peer.connection.give_back
        expect_raises(IO::Error) { peer.connection.returned?(stream) }
      end
    end
  end

  describe "of a handler that uses its memory again" do
    it "comes as it was written" do
      handler = ->(http : HTTP::Server::Context) do
        buffer = Bytes.new(50_000)
        20.times do |i|
          buffer.fill(i.to_u8)
          http.response.write(buffer)
        end
        buffer.fill(255_u8)
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        ids = Array.new(5) { client.request("GET", "/") }
        ids.each do |id|
          body = client.wait(id).body.to_slice
          body.size.should eq(1_000_000)
          20.times { |i| body[i * 50_000, 50_000].all?(i).should be_true }
        end
      end
    end

    # The system has part of it and the client reads no more: the handler gives
    # up, but must not get its memory back while the rest may still be sent.
    it "is never sent with what the handler puts there after it gave up" do
      ended = Channel(Nil).new(1)
      handler = ->(http : HTTP::Server::Context) do
        buffer = Bytes.new(8_000_000, 1_u8)
        begin
          http.response.write(buffer)
        ensure
          buffer.fill(255_u8)
          ended.send(nil)
        end
      end
      config = HTTP2::Server::Config.new
      config.stall_timeout = 100.milliseconds
      config.write_timeout = 600.milliseconds
      with_server(config, handler) do |address|
        client = connect(address, [{4_u16, 100_000_000_u32}])
        client.window_update(0, 100_000_000)
        id = client.request("GET", "/")
        # as soon as the server's side is over its time, the client reads all
        select
        when ended.receive
        when timeout(400.milliseconds)
        end
        response = client.wait(id)
        response.reset.should eq(HTTP2::ErrorCode::CANCEL)
        body = response.body.to_slice
        body.should_not be_empty
        body.all?(1_u8).should be_true
      end
    end
  end

  describe "of which the handler said how long it is" do
    it "ends with its last frame" do
      failure = Channel(Exception?).new(1)
      handler = ->(http : HTTP::Server::Context) do
        http.response.content_length = 40_000
        2.times { http.response.write(Bytes.new(20_000)) }
        begin
          http.response.flush
          http.response.write(Bytes.new(20_000)) if http.request.path == "/more"
          http.response.flush
          failure.send(nil)
        rescue ex : HTTP::Server::ClientError
          failure.send(ex)
          raise ex
        end
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        {"/" => nil, "/more" => "the response has ended"}.each do |path, message|
          id = client.request("GET", path)
          frames = [] of Wire
          until client.responses[id].ended?
            client.read.try { |frame| frames << frame if frame.name == "DATA" }
          end
          frames.sum(&.payload.size).should eq(40_000)
          frames.last.payload.should_not be_empty
          # what comes after what was announced is an error of the handler
          failure.receive.try(&.cause.try(&.message)).should eq(message)
          client.responses[id].reset.should be_nil
        end
      end
    end

    it "does not end before all of it was written" do
      handler = ->(http : HTTP::Server::Context) do
        http.response.content_length = 40_000
        http.response.write(Bytes.new(20_000))
        http.response.flush
        # or too much in one go
        http.response.write(Bytes.new(20_001)) if http.request.path == "/more"
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        {"/", "/more"}.each do |path|
          response = client.get(path)
          response.ended?.should be_false
          response.reset.should eq(HTTP2::ErrorCode::INTERNAL_ERROR)
        end
      end
    end

    it "can be written before the request was read" do
      read = Channel(String).new(1)
      handler = ->(http : HTTP::Server::Context) do
        http.response.content_length = 20_000
        http.response.write(Bytes.new(20_000))
        http.response.flush
        read.send(http.request.body.not_nil!.gets_to_end)
      end
      with_server(handler: handler) do |address|
        client = connect(address)
        id = client.request("POST", "/", end_stream: false)
        until client.responses[id].body.size == 20_000
          client.read
        end
        client.responses[id].ended?.should be_false
        client.data(id, "question")
        client.wait(id).ended?.should be_true
        read.receive.should eq("question")
      end
    end
  end

  # To wait with a time limit costs much more than to take turns.
  it "goes out together with those of other requests, and no handler has to wait" do
    waited = [] of Bool
    server = HTTP2::Server.new(HTTP::Handler::HandlerProc.new do |http|
      http.response.write(Bytes.new(20_000))
      http.response.flush
      waited << !http.response.as(HTTP2::Server::Response).@stream.@writable.nil?
    end)
    ours, theirs = UNIXSocket.pair
    done = Channel(Nil).new
    HTTP2::Server::Lane.run(HTTP2::Server::Lane.first(1)) { server.serve(ours); done.send(nil) }
    client = Client.new(theirs)
    client.window_update(0, 1_000_000)
    client.get("/")
    waited.clear
    requests = IO::Memory.new
    ids = Array.new(5) { client.write_request(requests, "GET", "/") }
    theirs.write(requests.to_slice)
    ids.each { |id| client.wait(id).body.size.should eq(20_000) }
    waited.should eq([false] * 5)
    theirs.close
    done.receive
  end

  it "comes over TLS too" do
    pattern = Bytes.new(300_000) { |i| (i % 251).to_u8 }
    server = HTTP::Server.new { |http| http.response.write(pattern) }
    server.http2.linger_timeout = 10.milliseconds
    address = server.bind_tls("127.0.0.1", 0, Certificate.context)
    spawn server.listen
    context = OpenSSL::SSL::Context::Client.insecure
    context.alpn_protocol = "h2"
    client = Client.new(OpenSSL::SSL::Socket::Client.new(TCPSocket.new(address.address, address.port), context))
    client.get("/").body.to_slice.should eq(pattern)
    server.close
  end
end
