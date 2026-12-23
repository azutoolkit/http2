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
