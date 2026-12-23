require "../spec_helper"
require "../../src/http2/server"
require "../support/certificate"
require "../support/client"

private alias Lane = HTTP2::Server::Lane

private def with_threads(count : Int32, tls : Bool = false, &) : Nil
  meeting = Atomic(Int32).new(0)
  server = HTTP::Server.new do |http|
    case http.request.path
    when "/where" then http.response.print(Fiber.current.execution_context)
    when "/meet"
      # without letting another fiber of its thread run
      meeting.add(1)
      deadline = Time.instant + 2.seconds
      while meeting.get < 2 && Time.instant < deadline
      end
      http.response.print(meeting.get)
    end
  end
  server.http2_cleartext = true
  server.http2.linger_timeout = 10.milliseconds
  server.threads = count
  address = tls ? server.bind_tls("127.0.0.1", 0, Certificate.context) : server.bind_tcp("127.0.0.1", 0)
  spawn server.listen
  begin
    yield address, server
  ensure
    server.close unless server.closed?
    server.http2_server.shutdown(100.milliseconds)
    free
  end
end

# Waits until no connection of an earlier spec is left.
private def free : Nil
  wait_for_connections(0, 0)
end

private def wait_for_connections(*counts) : Nil
  deadline = Time.instant + 2.seconds
  until (open = Lane.first(2).map(&.connections).sort!) == counts.to_a
    raise "#{open} connections instead of #{counts}" if Time.instant > deadline
    sleep 1.millisecond
  end
end

private def where(address : Socket::IPAddress) : {Client, String}
  client = connect(address)
  {client, client.get("/where").text}
end

describe "HTTP::Server#threads" do
  it "shares connections out evenly, and counts those that are open" do
    with_threads(2) do |address|
      clients = Array.new(4) { where(address) }
      clients.map(&.last).tally.values.should eq([2, 2])
      Lane.first(2).map(&.connections).should eq([2, 2])

      # those who come next go where others have left
      left, stayed = clients.partition { |_, lane| lane == clients[0][1] }
      left.each { |client, _| client.@io.close }
      wait_for_connections(0, 2)
      Array.new(2) { where(address) }.each { |_, lane| lane.should_not eq(stayed[0][1]) }
    end
  end

  it "runs handlers in parallel" do
    with_threads(2) do |address|
      clients = Array.new(2) { connect(address) }
      ids = clients.map(&.request("GET", "/meet"))
      clients.zip(ids) { |client, id| client.wait(id).text.should eq("2") }
    end
  end

  it "keeps the requests of a connection on one thread" do
    with_threads(2) do |address|
      client, lane = where(address)
      ids = Array.new(20) { client.request("GET", "/where") }
      ids.each { |id| client.wait(id).text.should eq(lane) }
    end
  end

  it "counts for HTTP/1.1, and TLS" do
    with_threads(2) do |address|
      clients = Array.new(2) { HTTP::Client.new(address.address, address.port) }
      clients.map(&.get("/where").body).uniq!.size.should eq(2)
      clients.each(&.close)
    end
    with_threads(2, tls: true) do |address|
      context = OpenSSL::SSL::Context::Client.insecure
      context.alpn_protocol = "h2"
      clients = Array.new(2) { Client.new(OpenSSL::SSL::Socket::Client.new(TCPSocket.new(address.address, address.port), context)) }
      clients.map(&.get("/where").text).uniq!.size.should eq(2)
    end
  end

  it "does not keep connections beyond the server's end" do
    with_threads(2) do |address, server|
      clients = Array.new(4) { where(address).first }
      server.close
      server.http2_server.shutdown(1.second)
      free
      clients.each { |client| client.drain.goaway.should_not be_nil }
    end
  end

  it "uses the same ones for every server" do
    lanes = Lane.first(2)
    Lane.first(2).should eq(lanes)
    Lane.first(1).should eq(lanes.first(1))
  end

  it "changes nothing unless it is set" do
    HTTP::Server.new { }.threads.should eq(1)
    with_threads(1) do |address|
      where(address).last.should eq(Fiber.current.execution_context.to_s)
    end
    expect_raises(ArgumentError) { HTTP::Server.new { }.threads = 0 }
  end
end
