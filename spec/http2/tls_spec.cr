require "../spec_helper"
require "../../src/http2/server"
require "../support/client"
require "../support/certificate"

lib LibSSL
  fun ssl_key_update = SSL_key_update(ssl : SSL, type : Int) : Int
  fun ssl_set_accept_state = SSL_set_accept_state(ssl : SSL)
end

private KEY_UPDATE_REQUESTED = 1

private def tls_pair(accept = true) : {OpenSSL::SSL::Socket::Server, Channel(OpenSSL::SSL::Socket::Client)}
  ours, theirs = UNIXSocket.pair
  connected = Channel(OpenSSL::SSL::Socket::Client).new(1)
  spawn { connected.send(OpenSSL::SSL::Socket::Client.new(theirs, OpenSSL::SSL::Context::Client.insecure, sync_close: true)) }
  {OpenSSL::SSL::Socket::Server.new(ours, Certificate.context, sync_close: true, accept: accept), connected}
end

describe HTTP2::Server::Tls do
  it "carries bytes both ways, to the end" do
    socket, connected = tls_pair
    client = connected.receive
    tls = HTTP2::Server::Tls.new(socket)
    sent = Random.new(1).random_bytes(300_000)
    spawn { tls.write(sent); tls.finish }
    received = Bytes.new(sent.size)
    client.read_fully(received)
    received.should eq(sent)
    client.read(Bytes.new(1)).should eq(0)
  end

  it "says when the client ended, with a word or without" do
    socket, connected = tls_pair
    client = connected.receive
    tls = HTTP2::Server::Tls.new(socket)
    client << "last"
    client.close
    buffer = Bytes.new(10)
    tls.read(buffer).should eq(4)
    tls.read(buffer).should eq(0)

    socket, connected = tls_pair
    connected.receive.@bio.to_reference.io.as(UNIXSocket).close_write
    HTTP2::Server::Tls.new(socket).read(buffer).should eq(0)
  end

  it "waits to write while OpenSSL has something to read first" do
    # as in a handshake, or in a message that came in parts
    socket, connected = tls_pair(accept: false)
    LibSSL.ssl_set_accept_state(socket.@ssl)
    tls = HTTP2::Server::Tls.new(socket)
    received = Channel(String).new
    spawn do
      buffer = Bytes.new(10)
      received.send(String.new(buffer[0, tls.read(buffer)]))
    end
    spawn { tls.write("hello".to_slice) }
    client = connected.receive
    client.read_string(5).should eq("hello")
    client << "bye"
    client.flush
    received.receive.should eq("bye")
  end

  it "lets the socket be closed without waiting for the client" do
    socket, connected = tls_pair
    connected.receive
    HTTP2::Server::Tls.new(socket).finish
    socket.close
    socket.closed?.should be_true
  end

  # with the calls of two threads in OpenSSL at once, this ends the process
  it "survives threads, and clients that change their keys all the time" do
    threads = Fiber::ExecutionContext::Parallel.new("http2", 4)
    server = HTTP2::Server.new { |context| IO.copy(context.request.body.not_nil!, context.response) }
    results = Channel(Bool).new
    4.times do
      ours, theirs = UNIXSocket.pair
      threads.spawn do
        server.serve(OpenSSL::SSL::Socket::Server.new(ours, Certificate.context))
        ours.close
      end
      spawn do
        io = OpenSSL::SSL::Socket::Client.new(theirs, OpenSSL::SSL::Context::Client.insecure)
        client = Client.new(io)
        fine = (1..10).all? do
          id = client.request("POST", "/", end_stream: false)
          sent = String.build do |body|
            60.times do |i|
              LibSSL.ssl_key_update(io.@ssl, KEY_UPDATE_REQUESTED)
              part = (i.to_s * 9000)[0, 9000]
              client.data(id, part, end_stream: false)
              body << part
            end
          end
          client.data(id, "")
          client.wait(id).text == sent
        end
        results.send(fine)
      rescue IO::Error | OpenSSL::Error
        results.send(false)
      end
    end
    4.times { results.receive.should be_true }
  end
end
