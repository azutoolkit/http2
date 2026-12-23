require "../spec_helper"
require "../support/peer"

private alias Code = HTTP2::ErrorCode
private alias Type = HTTP2::Frame::Type
private alias Flag = HTTP2::Frame::Flag

private def read_all(peer, stream) : String
  io = IO::Memory.new
  slice = Bytes.new(1000)
  while (count = peer.connection.read(stream, slice)) && count > 0
    io.write(slice[0, count])
  end
  io.to_s
end

describe HTTP2::Connection do
  describe "the preface" do
    it "begins with this server's settings" do
      peer = Peer.new
      settings, window = peer.output
      settings.name.should eq("SETTINGS")
      settings.payload.hexstring.should eq("000300000064000400040000000600004000000900000001")
      {window.name, window.stream_id, window.number}.should eq({"WINDOW_UPDATE", 0, 1_048_576 - 65_535})
    end

    it "must begin with the client's settings" do
      expect_connection_error(Code::PROTOCOL_ERROR, "first frame") { Peer.new.request(1) }
      expect_connection_error(Code::PROTOCOL_ERROR, "first frame") { Peer.new.ping }
      expect_connection_error(Code::PROTOCOL_ERROR, "first frame") { Peer.new.settings_ack }
    end

    it "acknowledges settings" do
      peer = Peer.new
      peer.output
      peer.settings
      peer.said.should eq(["SETTINGS ACK"])
    end
  end

  describe "a request" do
    it "is served and answered" do
      peer = Peer.ready
      stream = peer.request!(1)
      stream.request.method.should eq("GET")
      peer.respond(stream)
      peer.connection.write(stream, "hello".to_slice).should eq(5)
      peer.connection.finish(stream)
      peer.connection.open?(stream).should be_true
      peer.said.should eq(["HEADERS 1", "DATA 1 5 END"])
      peer.connection.open?(stream).should be_false
      peer.connection.idle_since.should_not be_nil
    end

    it "has a body, given back to the windows as it is read" do
      peer = Peer.ready(stream_window_size: 100, connection_window_size: 65_535)
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.connection.read(stream, Bytes.new(10)).should be_nil
      peer.data(1, "a" * 60)
      peer.said.should be_empty
      read_all(peer, stream).should eq("a" * 60)
      # as much again, and twice the window for a handler that keeps up
      peer.said.should eq(["WINDOW_UPDATE 1 +160"])
      peer.data(1, "b", end_stream: true)
      read_all(peer, stream).should eq("b")
      peer.connection.read(stream, Bytes.new(10)).should eq(0)
    end

    it "takes trailers, and checks them" do
      peer = Peer.ready
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.data(1, "a")
      peer.request(1, [{"x-sum", "1"}]).should be_nil
      read_all(peer, stream).should eq("a")
      peer.said.should be_empty

      peer.request!(3, Peer::POST, end_stream: false)
      peer.request(3, [{":path", "/"}])
      peer.request!(5, Peer::POST, end_stream: false)
      peer.request(5, [{"x-sum", "1"}], end_stream: false)
      peer.request!(7, Peer::POST, end_stream: false)
      peer.request(7, [{"x-large", "a" * 20_000}])
      peer.said.should eq(["RST_STREAM 3 PROTOCOL_ERROR", "RST_STREAM 5 PROTOCOL_ERROR", "RST_STREAM 7 ENHANCE_YOUR_CALM"])
    end

    it "is refused when malformed, and the connection goes on" do
      peer = Peer.ready
      peer.request(1, Peer::GET + [{"X", "1"}]).should be_nil
      peer.request(3, Peer::GET + [{"content-length", "1"}]).should be_nil
      peer.said.should eq(["RST_STREAM 1 PROTOCOL_ERROR", "RST_STREAM 3 PROTOCOL_ERROR"])
      peer.request!(5)
    end

    it "must have a body of its content-length" do
      peer = Peer.ready
      fields = Peer::POST + [{"content-length", "3"}]
      long = peer.request!(1, fields, end_stream: false)
      peer.data(1, "abcd")
      peer.request!(3, fields, end_stream: false)
      peer.data(3, "ab", end_stream: true)
      peer.request!(5, fields, end_stream: false)
      peer.request(5, [{"x-sum", "1"}])
      peer.said.should eq([1, 3, 5].map { |id| "RST_STREAM #{id} PROTOCOL_ERROR" })
      expect_raises(IO::Error, "body larger") { peer.connection.read(long, Bytes.new(1)) }
      exact = peer.request!(7, fields, end_stream: false)
      peer.data(7, "abc", end_stream: true)
      read_all(peer, exact).should eq("abc")
    end

    it "is refused above the limit of streams, and may be sent again" do
      peer = Peer.ready(max_concurrent_streams: 2)
      first = peer.request!(1)
      peer.request!(3)
      peer.request(5).should be_nil
      peer.said.should eq(["RST_STREAM 5 REFUSED_STREAM"])
      peer.respond(first, end_stream: true)
      peer.request!(7)
    end

    it "gets 431 when its header section is over the limit, and the next one is understood" do
      peer = Peer.ready(max_header_list_size: 1000)
      peer.request(1, Peer::GET + [{"x-large", "a" * 1000}]).should be_nil
      frames = peer.output
      frames.map(&.name).should eq(["HEADERS"])
      peer.decoder.decode(frames[0].payload).fields.first.should eq({":status", "431"})
      # with a body on its way: told to stop
      peer.request(3, Peer::POST + [{"x-large", "b" * 1000}], end_stream: false).should be_nil
      peer.said.should eq(["HEADERS 3 END", "RST_STREAM 3 NO_ERROR"])
      peer.data(3, "ignored")
      peer.request!(5, Peer::GET + [{"x-small", "a"}]).request.headers["X-Small"].should eq("a")
    end

    it "is told to stop when it is answered before its end" do
      peer = Peer.ready
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.data(1, "abc")
      peer.respond(stream, end_stream: true)
      peer.said.should eq(["HEADERS 1 END", "RST_STREAM 1 NO_ERROR"])
      peer.connection.open?(stream).should be_false
      # what is left of the body must not look like its end
      expect_raises(IO::Error, "the response has ended") { peer.connection.read(stream, Bytes.new(1)) }
      # sent before the client knew
      peer.data(1, "def", end_stream: true)
      peer.window_update(1, 5)
      peer.said.should be_empty
    end
  end

  describe "the client's streams" do
    it "have odd and growing identifiers" do
      expect_connection_error(Code::PROTOCOL_ERROR) { Peer.ready.request(2) }
      peer = Peer.ready
      peer.request!(5)
      expect_connection_error(Code::STREAM_CLOSED) { peer.request(3) }
    end

    it "can't be used before they are opened" do
      expect_connection_error(Code::PROTOCOL_ERROR, "idle") { Peer.ready.data(1, "a") }
      expect_connection_error(Code::PROTOCOL_ERROR, "idle") { Peer.ready.window_update(1, 1) }
      expect_connection_error(Code::PROTOCOL_ERROR, "idle") { Peer.ready.reset(1) }
    end

    it "can't be used once the client ended them" do
      peer = Peer.ready
      peer.request!(1)
      peer.data(1, "a")
      peer.request!(3)
      peer.request(3, [{"x", "1"}])
      peer.said.should eq(["RST_STREAM 1 STREAM_CLOSED", "RST_STREAM 3 STREAM_CLOSED"])
    end

    it "can't be used once they are closed" do
      peer = Peer.ready
      peer.request!(1)
      peer.reset(1)
      # these may cross on the wire
      peer.window_update(1, 1)
      peer.reset(1)
      expect_connection_error(Code::STREAM_CLOSED) { peer.data(1, "a") }
    end

    it "can't depend on themselves" do
      peer = Peer.ready
      peer.send(Type::HEADERS, Flag::PRIORITY | Flag::END_HEADERS | Flag::END_STREAM, 1, "0000000110".hexbytes + peer.encoder.encode(Peer::GET)).should be_nil
      peer.said.should eq(["RST_STREAM 1 PROTOCOL_ERROR"])
      expect_connection_error(Code::PROTOCOL_ERROR) { peer.send(Type::PRIORITY, 0_u8, 3, "0000000310".hexbytes) }
    end

    it "end for the handler when the client cancels" do
      peer = Peer.ready
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.data(1, "abc")
      peer.reset(1)
      expect_raises(IO::Error, "cancelled") { peer.connection.read(stream, Bytes.new(1)) }
      expect_raises(IO::Error, "cancelled") { peer.respond(stream) }
      expect_raises(IO::Error, "cancelled") { peer.connection.write(stream, Bytes.new(1)) }
      stream.failure.should eq("the client cancelled the request")
      peer.said.should be_empty
    end
  end

  describe "a header block" do
    it "may come in pieces, with nothing in between" do
      peer = Peer.ready
      block = peer.encoder.encode(Peer::GET)
      peer.send(Type::HEADERS, Flag::END_STREAM, 1, block[0, 2]).should be_nil
      peer.connection.in_header_block?.should be_true
      peer.send(Type::CONTINUATION, 0_u8, 1, block[2, 1]).should be_nil
      peer.send(Type::CONTINUATION, Flag::END_HEADERS, 1, block + 3).should_not be_nil
      peer.connection.in_header_block?.should be_false

      peer.send(Type::HEADERS, 0_u8, 3, block)
      expect_connection_error(Code::PROTOCOL_ERROR, "inside a header block") { peer.ping }
      peer = Peer.ready
      peer.send(Type::HEADERS, 0_u8, 1, block)
      expect_connection_error(Code::PROTOCOL_ERROR, "inside a header block") { peer.send(Type::CONTINUATION, Flag::END_HEADERS, 3) }
      expect_connection_error(Code::PROTOCOL_ERROR, "outside a header block") { Peer.ready.send(Type::CONTINUATION, 0_u8, 1) }
    end

    it "must be decodable" do
      expect_connection_error(Code::COMPRESSION_ERROR) { Peer.ready.send(Type::HEADERS, Flag::END_HEADERS, 1, Bytes[0x80]) }
    end

    it "is decoded even when the stream is refused, to keep the table in step" do
      peer = Peer.ready(max_concurrent_streams: 1)
      peer.request!(1)
      peer.request(3, Peer::GET + [{"x-new", "value"}]).should be_nil
      peer.reset(1)
      peer.request!(5, Peer::GET + [{"x-new", "value"}]).request.headers["X-New"].should eq("value")
    end
  end

  describe "flow control" do
    it "sends no more than the stream's window" do
      peer = Peer.new
      peer.settings({4, 10})
      peer.output
      stream = peer.request!(1)
      peer.connection.write(stream, Bytes.new(25)).should eq(25)
      peer.connection.finish(stream)
      peer.said.should eq(["DATA 1 10"])
      peer.said.should be_empty
      peer.window_update(1, 1)
      peer.said.should eq(["DATA 1 1"])
      peer.window_update(1, 100)
      peer.said.should eq(["DATA 1 14 END"])
    end

    it "sends no more than the connection's window, and lets others end" do
      peer = Peer.new(send_buffer_size: 100_000)
      peer.settings({4, 1_000_000})
      peer.output
      stream = peer.request!(1)
      peer.connection.write(stream, Bytes.new(70_000))
      peer.output.sum(&.payload.size).should eq(65_535)
      empty = peer.request!(3)
      peer.connection.finish(empty)
      peer.said.should eq(["DATA 3 0 END"])
      peer.window_update(0, 10)
      peer.said.should eq(["DATA 1 10"])
    end

    it "follows changes of the initial window, below zero too" do
      peer = Peer.new
      peer.settings({4, 100})
      peer.output
      stream = peer.request!(1)
      peer.connection.write(stream, Bytes.new(300))
      peer.said.should eq(["DATA 1 100"])
      peer.settings({4, 40})
      peer.window_update(1, 60)
      peer.said.should eq(["SETTINGS ACK"])
      peer.window_update(1, 1)
      peer.said.should eq(["DATA 1 1"])
      peer.settings({4, 50})
      peer.said.should eq(["SETTINGS ACK", "DATA 1 10"])
    end

    it "refuses windows that overflow" do
      peer = Peer.ready
      peer.request!(1)
      peer.window_update(1, 0x7fff_ffff)
      peer.said.should eq(["RST_STREAM 1 FLOW_CONTROL_ERROR"])
      expect_connection_error(Code::FLOW_CONTROL_ERROR) { peer.window_update(0, 0x7fff_ffff) }
      peer = Peer.ready
      peer.request!(1)
      peer.window_update(1, 1)
      expect_connection_error(Code::FLOW_CONTROL_ERROR) { peer.settings({4, 0x7fff_ffff}) }
    end

    it "refuses data above the stream's window, and above the connection's" do
      peer = Peer.ready(stream_window_size: 10)
      peer.request!(1, Peer::POST, end_stream: false)
      peer.data(1, "a" * 11)
      peer.said.should eq(["RST_STREAM 1 FLOW_CONTROL_ERROR"])

      peer = Peer.ready(stream_window_size: 100_000, connection_window_size: 65_535)
      peer.request!(1, Peer::POST, end_stream: false)
      3.times { peer.data(1, Bytes.new(16_384)) }
      peer.data(1, Bytes.new(16_383))
      expect_connection_error(Code::FLOW_CONTROL_ERROR) { peer.data(1, "a") }
    end

    it "applies its own window once the client knows it" do
      peer = Peer.new(stream_window_size: 10)
      peer.settings
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.data(1, "a" * 20)
      peer.settings_ack
      peer.output
      read_all(peer, stream)
      peer.said.should eq(["WINDOW_UPDATE 1 +20"])
      peer.data(1, "a" * 10)
      peer.data(1, "a")
      peer.said.should eq(["RST_STREAM 1 FLOW_CONTROL_ERROR"])
    end

    it "gives back data nobody reads, and padding: the connection never stalls" do
      peer = Peer.ready(connection_window_size: 65_535)
      # cancelled by the client, ended by the server, refused, and all padding
      200.times do |round|
        id = 4 * round + 1
        cancelled = peer.request!(id, Peer::POST, end_stream: false)
        2.times { peer.data(id, Bytes.new(10_000)) }
        round.even? ? peer.reset(id) : peer.respond(cancelled, end_stream: true)
        peer.data(id, Bytes.new(10_000)) if round.odd?
        padded = peer.request!(id + 2, Peer::POST, end_stream: false)
        peer.send(Type::DATA, Flag::PADDED | Flag::END_STREAM, id + 2, Bytes.new(201).tap { |bytes| bytes[0] = 200 })
        peer.respond(padded, end_stream: true)
        peer.output
      end
    end

    it "lets an upload use most of the connection's window, while its handler keeps up" do
      peer = Peer.ready(stream_window_size: 10_000, connection_window_size: 80_000)
      stream = peer.request!(1, Peer::POST, end_stream: false)
      window = most = 10_000
      10.times do
        peer.data(1, "a" * 5_000)
        window -= 5_000
        read_all(peer, stream)
        peer.output.each { |frame| window += frame.number if frame.stream_id == 1 }
        most = Math.max(most, window)
      end
      # less what was read since the client was last told
      most.should be_close(60_000, 5_000)
      most.should be <= 60_000
      # one that does not read gets no more than it had
      peer.request!(3, Peer::POST, end_stream: false)
      peer.data(3, "a" * 10_000)
      peer.said.should be_empty
    end

    it "widens the connection's window for an upload from far away, up to a limit" do
      # the window after 20 rounds of what the client may send, each a round trip long
      after = ->(round_trip : Time::Span, limit : Int32, reads : Bool) do
        peer = Peer.new(stream_window_size: 10_000, connection_window_size: 80_000, max_connection_window_size: limit)
        peer.settings
        peer.output
        sleep round_trip
        peer.settings_ack
        stream = peer.request!(1, Peer::POST, end_stream: false)
        window, stream_window = 80_000, 10_000
        20.times do
          size = Math.min(window, stream_window)
          (1..size).each_slice(10_000) { |part| peer.data(1, "a" * part.size) }
          window -= size
          stream_window -= size
          read_all(peer, stream) if reads
          peer.output.each { |frame| frame.stream_id == 1 ? (stream_window += frame.number) : (window += frame.number) }
        end
        window
      end
      after.call(50.milliseconds, 300_000, true).should be_close(300_000, 150_000)
      after.call(50.milliseconds, 80_000, true).should be <= 80_000
      # a line this short needs no more
      after.call(Time::Span.zero, 300_000, true).should be <= 80_000
      # nor does a handler that reads nothing get more
      after.call(50.milliseconds, 300_000, false).should eq(70_000)
    end

    it "is given up when it has ended and the client does not take it" do
      peer = Peer.new(stall_timeout: 40.milliseconds, min_transfer_rate: 0)
      peer.settings({4, 3})
      peer.output
      peer.connection.give_up_slow.should be_nil
      peer.connection.slow_ones_due?.should be_false
      slow, open = peer.request!(1), peer.request!(3)
      {slow, open}.each { |stream| peer.respond(stream); peer.connection.write(stream, "hello".to_slice) }
      peer.connection.finish(slow)
      peer.connection.give_up_slow.should eq(40.milliseconds)
      peer.output
      peer.connection.slow_ones_due?.should be_false
      sleep 25.milliseconds
      # the client took something since
      peer.connection.give_up_slow.should eq(40.milliseconds)
      sleep 25.milliseconds
      peer.connection.give_up_slow.not_nil!.should be < 20.milliseconds
      sleep 20.milliseconds
      peer.connection.slow_ones_due?.should be_true
      peer.connection.give_up_slow
      peer.said.should eq(["RST_STREAM 1 CANCEL"])
      # its handler still watches the other one
      peer.connection.open?(open).should be_true
      peer.connection.give_up_slow.should be_nil
    end

    it "tells who waits for a stream of what changed just before" do
      peer = Peer.ready
      stream = peer.request!(1, Peer::POST, end_stream: false)
      peer.connection.read(stream, Bytes.new(1)).should be_nil
      peer.data(1, "a")
      stream.wait_readable(1.second)

      peer.respond(stream)
      while peer.connection.write(stream, Bytes.new(16_384)) > 0
      end
      peer.output
      stream.wait_writable(1.second)

      while peer.connection.write(stream, Bytes.new(16_384)) > 0
      end
      peer.reset(1)
      stream.wait_writable(1.second)
      expect_raises(IO::Error, "cancelled") { peer.connection.write(stream, Bytes.new(1)) }
    end

    it "keeps no field of a header block, whatever becomes of it" do
      peer = Peer.ready(max_header_list_size: 1000)
      secret = {"authorization", "secret"}
      stream = peer.request!(1, Peer::POST + [secret], end_stream: false)
      stream.request.headers["Authorization"].should eq("secret")
      peer.connection.@fields.should be_empty
      peer.request(1, [secret])                                              # trailers
      peer.request(3, Peer::GET + [secret, {"X", "1"}]).should be_nil        # malformed
      peer.request(5, Peer::GET + [secret, {"x", "1" * 1000}]).should be_nil # over the limit
      peer.connection.@fields.should be_empty
      peer.request!(7).request.headers.has_key?("Authorization").should be_false
    end

    it "makes little for a request and its response" do
      peer = Peer.ready
      peer.window_update(0, 10_000_000)
      body, output = Bytes.new(40_000), HTTP2::Output.new
      serve = ->(id : Int32) do
        stream = peer.request!(id)
        peer.respond(stream, end_stream: false)
        peer.connection.write(stream, body)
        peer.connection.finish(stream)
        output.clear
        peer.connection.take(output, 100_000)
      end
      10.times { |i| serve.call(2 * i + 1) }
      before = GC.stats.total_bytes
      100.times { |i| serve.call(2 * i + 21) }
      ((GC.stats.total_bytes - before) // 100).should be < 5_000
      # after a pause nothing is kept
      peer.connection.@heads.@known.should_not be_empty
      peer.connection.rest
      peer.connection.@heads.@known.should be_empty
      peer.connection.@spare.take(65_536).should be_nil
    end

    it "sends first what a response calls urgent, whatever the client says" do
      peer = Peer.ready
      images, styles = peer.request!(1), peer.request!(3)
      peer.connection.respond(images, [{":status", "200"}], end_stream: false)
      peer.connection.respond(styles, [{":status", "200"}], end_stream: false, priority: "u=1")
      peer.output
      [images, styles].each { |stream| peer.connection.write(stream, Bytes.new(20_000)) }
      peer.output(room: 16_384).map(&.stream_id).should eq([3])
      # a later word of the client counts for what the response did not say
      peer.priority_update(3, "u=6, i")
      styles.priority.should eq(HTTP2::Priority.new(1, true))
      peer.output.map(&.stream_id).should eq([3, 1, 1])
    end

    it "takes turns between streams" do
      peer = Peer.ready
      streams = [peer.request!(1), peer.request!(3), peer.request!(5)]
      streams.each { |stream| peer.connection.write(stream, Bytes.new(20_000)) }
      peer.said.should eq([1, 3, 5].map { |id| "DATA #{id} 16384" } + [1, 3, 5].map { |id| "DATA #{id} 3616" })
    end

    it "keeps no more than the buffer of a response" do
      peer = Peer.ready(send_buffer_size: 100)
      stream = peer.request!(1)
      peer.connection.write(stream, Bytes.new(150)).should eq(100)
      peer.connection.write(stream, Bytes.new(50)).should eq(0)
      peer.output
      peer.connection.write(stream, Bytes.new(50)).should eq(50)
    end
  end

  describe "settings" do
    it "limits the size of the table for response headers" do
      peer = Peer.new
      peer.settings({1, 0})
      peer.output
      decoder = HTTP2::HPACK::Decoder.new(0)
      2.times do |i|
        stream = peer.request!(2 * i + 1)
        peer.connection.respond(stream, [{":status", "200"}, {"x-name", "value"}], true)
        decoder.decode(peer.output[0].payload).fields.last.should eq({"x-name", "value"})
      end
    end

    it "splits header blocks over the largest frame the client takes" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.connection.respond(stream, [{":status", "200"}, {"x-large", "~" * 20_000}], true)
      frames = peer.output
      frames.map(&.name).uniq!.should eq(["HEADERS", "CONTINUATION"])
      frames.all? { |frame| frame.payload.size <= 16_384 }.should be_true
      frames.last.flags.should eq(Flag::END_HEADERS)
    end
  end

  describe "a short response that is there as a whole" do
    ok = [{":status", "200"}]

    it "is sent at once" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.connection.respond(stream, ok, "Hello".to_slice).should be_true
      peer.connection.open?(stream).should be_false
      peer.said.should eq(["HEADERS 1", "DATA 1 5 END"])
      peer.window_update(0, 2_147_483_647 - 65_535 + 5)
      expect_connection_error(HTTP2::ErrorCode::FLOW_CONTROL_ERROR) { peer.window_update(0, 1) }
    end

    it "waits for the windows" do
      { {4, 0}, {1, 65_535} }.each do |on, window|
        peer = Peer.new
        peer.settings({4, on == 1 ? 1_000_000 : 4})
        peer.output
        if on == 1
          first = peer.request!(1)
          peer.connection.write(first, Bytes.new(window))
          peer.output
        end
        stream = peer.request!(3)
        peer.connection.respond(stream, ok, "Hello".to_slice).should be_false
        peer.said.should eq(["HEADERS 3"])
        peer.connection.open?(stream).should be_true
      end
    end

    it "does not go before others that wait" do
      peer = Peer.ready
      long = peer.request!(1)
      peer.respond(long)
      peer.connection.write(long, Bytes.new(10))
      short = peer.request!(3)
      peer.connection.respond(short, ok, "Hello".to_slice).should be_false
      peer.connection.write(short, "Hello".to_slice)
      peer.connection.finish(short)
      peer.said.should eq(["HEADERS 1", "HEADERS 3", "DATA 1 10", "DATA 3 5 END"])
    end

    it "waits when the client reads too little: their number has no other limit" do
      peer = Peer.new(max_concurrent_streams: 1)
      peer.settings({4, 1_000_000})
      peer.window_update(0, 10_000_000)
      peer.output
      sent = (0...100).count { |i| (stream = peer.request(1 + 2 * i)) && peer.connection.respond(stream, ok, Bytes.new(1000)) }
      sent.should be_close(16, 1)
    end
  end

  describe "priorities" do
    it "send the most urgent response first" do
      peer = Peer.ready
      {nil, "u=5", "u=0", "u=1"}.each_with_index do |priority, i|
        fields = Peer::GET
        fields += [{"priority", priority}] if priority
        stream = peer.request!(1 + 2 * i, fields)
        peer.respond(stream)
        peer.connection.write(stream, Bytes.new(10))
        peer.connection.finish(stream)
      end
      peer.said.select(&.starts_with?("DATA")).should eq(["DATA 5 10 END", "DATA 7 10 END", "DATA 1 10 END", "DATA 3 10 END"])
    end

    it "send whole what is of no use in parts, and share between the others" do
      {"u=2" => [1, 1, 3, 3], "u=2, i" => [1, 3, 1, 3]}.each do |priority, order|
        peer = Peer.ready
        {1, 3}.each do |id|
          stream = peer.request!(id, Peer::GET + [{"priority", priority}])
          peer.respond(stream)
          peer.connection.write(stream, Bytes.new(20_000))
          peer.connection.finish(stream)
        end
        peer.output.select(&.name.==("DATA")).map(&.stream_id).should eq(order)
      end
    end

    it "give half to those that can be used in parts, next to one that is sent whole" do
      peer = Peer.ready
      {1 => "u=2", 3 => "u=2, i", 5 => "u=2, i", 7 => "u=2"}.each do |id, priority|
        stream = peer.request!(id, Peer::GET + [{"priority", priority}])
        peer.respond(stream)
        peer.connection.write(stream, Bytes.new(16_384 * 3))
        peer.connection.finish(stream)
      end
      peer.window_update(0, 1_000_000)
      peer.output.select(&.name.==("DATA")).map(&.stream_id).should eq([1, 3, 1, 5, 1, 3, 7, 5, 7, 3, 7, 5])
    end

    it "are not taken from requests that a proxy forwards: they may be of several clients" do
      {"via", "forwarded", "x-forwarded-for"}.each do |name|
        peer = Peer.ready
        peer.priority_update(5, "u=0")
        {1 => "u=7", 3 => "u=0", 5 => "u=7"}.each do |id, priority|
          stream = peer.request!(id, Peer::GET + [{"priority", priority}, {name, "a"}])
          peer.respond(stream)
          peer.connection.write(stream, Bytes.new(10))
        end
        peer.said.select(&.starts_with?("DATA")).should eq(["DATA 1 10", "DATA 3 10", "DATA 5 10"])
      end
    end

    it "are taken or not whatever the handler does to the headers" do
      peer = Peer.ready
      own = peer.request!(1, Peer::GET)
      own.request.headers["Via"] = "a"
      forwarded = peer.request!(3, Peer::GET + [{"via", "a"}])
      forwarded.request.headers.clear
      {1, 3}.each { |id| peer.priority_update(id, "u=1") }
      own.priority.urgency.should eq(1)
      forwarded.priority.urgency.should eq(3)
    end

    it "change with PRIORITY_UPDATE, which may come before the request" do
      peer = Peer.ready
      peer.priority_update(5, "u=0")
      {1, 3, 5}.each do |id|
        stream = peer.request!(id, Peer::GET + [{"priority", "u=4"}])
        peer.respond(stream)
        peer.connection.write(stream, Bytes.new(10))
      end
      peer.priority_update(3, "u=1")
      peer.said.select(&.starts_with?("DATA")).should eq(["DATA 5 10", "DATA 3 10", "DATA 1 10"])
      # of a stream that is gone
      peer.reset(1)
      peer.priority_update(1, "u=1")
      peer.said.should be_empty
    end

    it "come in frames that are checked, and not without end" do
      expect_connection_error(Code::PROTOCOL_ERROR) { Peer.ready.priority_update(2, "u=1") }
      expect_connection_error(Code::PROTOCOL_ERROR) { Peer.ready.priority_update(0, "u=1") }
      expect_connection_error(Code::PROTOCOL_ERROR) { Peer.ready.priority_update(1, "u=1", on: 1) }
      expect_connection_error(Code::FRAME_SIZE_ERROR) { Peer.ready.send(Type::PRIORITY_UPDATE, payload: Bytes.new(3)) }
      peer = Peer.ready(control_burst: 10, control_rate: 0)
      expect_connection_error(Code::ENHANCE_YOUR_CALM) { 11.times { |i| peer.priority_update(1 + 2 * i, "u=1") } }
    end
  end

  it "answers PING, and refuses what a client may not send" do
    peer = Peer.ready
    peer.ping(data: "0102030405060708".hexbytes)
    frame = peer.output[0]
    {frame.name, frame.ack?, frame.payload.hexstring}.should eq({"PING", true, "0102030405060708"})
    expect_connection_error(Code::PROTOCOL_ERROR) { peer.send(Type::PUSH_PROMISE, 0_u8, 1, Bytes.new(4)) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { peer.send(Type::DATA, 0_u8, 1, Bytes.new(16_385)) }
  end

  it "ignores unknown frames and settings" do
    peer = Peer.ready
    peer.send(0x42_u8, 0xff_u8, 7, Bytes.new(3))
    peer.settings({0x4242, 1})
    peer.said.should eq(["SETTINGS ACK"])
  end

  describe "against floods" do
    it "stops a client that opens and cancels requests" do
      peer = Peer.ready(reset_burst: 50, reset_rate: 0)
      expect_connection_error(Code::ENHANCE_YOUR_CALM, "reset") do
        100.times { |i| peer.request!(2 * i + 1); peer.reset(2 * i + 1) }
      end
      peer.connection.idle_since.should_not be_nil
    end

    it "stops a client that makes the server reset its requests" do
      {->(peer : Peer, id : Int32) { peer.window_update(id, 0x7fff_ffff) },
       ->(peer : Peer, id : Int32) { peer.data(id, "after the end") },
       ->(peer : Peer, id : Int32) { peer.send(Type::PRIORITY, 0_u8, id, Bytes.new(1)); nil },
      }.each do |provoke|
        peer = Peer.ready(reset_burst: 50, reset_rate: 0)
        expect_connection_error(Code::ENHANCE_YOUR_CALM, "reset") do
          100.times { |i| peer.request!(2 * i + 1); provoke.call(peer, 2 * i + 1); peer.output }
        end
      end
    end

    it "stops a client that sends malformed or oversized requests" do
      [{"X", "1"}, {"x", "a" * 20_000}].each do |field|
        peer = Peer.ready(reset_burst: 50, reset_rate: 0)
        expect_connection_error(Code::ENHANCE_YOUR_CALM, "reset") do
          100.times { |i| peer.request(2 * i + 1, Peer::GET + [field]); peer.output }
        end
      end
    end

    it "lets a client cancel as many requests as it lets end" do
      peer = Peer.ready(reset_burst: 10, reset_rate: 0)
      500.times do |i|
        peer.request!(4 * i + 1)
        peer.reset(4 * i + 1)
        peer.respond(peer.request!(4 * i + 3), end_stream: true)
        peer.output
      end
    end

    it "stops frames that do nothing" do
      {->(peer : Peer) { peer.ping },
       ->(peer : Peer) { peer.ping(ack: true) },
       ->(peer : Peer) { peer.settings },
       ->(peer : Peer) { peer.settings_ack },
       ->(peer : Peer) { peer.send(Type::PRIORITY, 0_u8, 9, Bytes.new(5)); nil },
       ->(peer : Peer) { peer.send(0x42_u8); nil },
       ->(peer : Peer) { peer.window_update(0, 1) },
       ->(peer : Peer) { peer.window_update(1, 1) },
       ->(peer : Peer) { peer.reset(1) },
      }.each_with_index do |send, index|
        peer = Peer.ready(control_burst: 100, control_rate: 0, reset_burst: 1000)
        peer.request!(1)
        expect_connection_error(Code::ENHANCE_YOUR_CALM) do
          200.times { send.call(peer); peer.output }
          fail "flood #{index} was not stopped"
        end
      end
    end

    it "stops empty DATA frames" do
      peer = Peer.ready
      peer.request!(1, Peer::POST, end_stream: false)
      expect_connection_error(Code::ENHANCE_YOUR_CALM, "empty DATA") { 20.times { peer.data(1, "") } }
    end

    it "takes the window updates of a client that receives data" do
      peer = Peer.ready(control_burst: 10, control_rate: 0)
      stream = peer.request!(1)
      1000.times do
        peer.connection.write(stream, Bytes.new(100)).should eq(100)
        peer.output
        peer.window_update(1, 100)
        peer.window_update(0, 100)
      end
    end

    it "stops a client that does not read the answers" do
      peer = Peer.ready(max_queued_replies: 50)
      expect_connection_error(Code::ENHANCE_YOUR_CALM, "not read") { 100.times { peer.ping } }
    end

    it "stops a header block without an end, by frames and by size" do
      peer = Peer.ready
      peer.send(Type::HEADERS, 0_u8, 1, Bytes.empty)
      expect_connection_error(Code::ENHANCE_YOUR_CALM, "endless") { 100.times { peer.send(Type::CONTINUATION, 0_u8, 1) } }
      peer = Peer.ready(max_header_list_size: 100_000)
      peer.send(Type::HEADERS, 0_u8, 1, Bytes.empty)
      sent = 0
      expect_connection_error(Code::ENHANCE_YOUR_CALM, "endless") { 100.times { peer.send(Type::CONTINUATION, 0_u8, 1, Bytes.new(16_384)); sent += 1 } }
      sent.should be <= 24
    end

    it "makes the reader wait while responses pile up" do
      peer = Peer.ready
      large = [{":status", "200"}, {"etag", "~" * 30_000}]
      10.times { |i| peer.connection.respond(peer.request!(2 * i + 1), large, true) }
      waited = Channel(Nil).new
      spawn { peer.connection.wait_for_room; waited.send(nil) }
      select
      when waited.receive then fail "did not wait"
      when timeout(20.milliseconds)
      end
      peer.output
      select
      when waited.receive
      when timeout(1.second) then fail "still waits"
      end
    end
  end

  describe "the end" do
    it "comes in two steps, and loses no request" do
      peer = Peer.ready
      first = peer.request!(1)
      peer.connection.prepare_to_leave
      goaway, ping = peer.output
      {goaway.name, goaway.number, goaway.code}.should eq({"GOAWAY", 0x7fff_ffff, Code::NO_ERROR})
      ping.name.should eq("PING")
      # sent before the client knew
      second = peer.request!(3)
      peer.ping(ack: true, data: ping.payload)
      goaway = peer.output[0]
      {goaway.name, goaway.number}.should eq({"GOAWAY", 3})
      peer.connection.finished?.should be_false
      peer.connection.wait_for_room.should be_true
      # it knew
      peer.request(5).should be_nil
      peer.said.should be_empty
      peer.respond(first, end_stream: true)
      peer.respond(second, end_stream: true)
      # wakes the reader
      peer.said.should eq(["HEADERS 1 END", "HEADERS 3 END", "PING"])
      peer.connection.finished?.should be_true
      peer.connection.wait_for_room.should be_false
    end

    it "tells the client why, and the handlers" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.connection.fail(HTTP2::ConnectionError.new(Code::PROTOCOL_ERROR, "a reason"))
      frame = peer.output[0]
      {frame.name, frame.number, frame.code, String.new(frame.payload + 8)}.should eq({"GOAWAY", 1, Code::PROTOCOL_ERROR, "a reason"})
      expect_raises(IO::Error) { peer.respond(stream) }
      peer.connection.closed?.should be_true
      peer.connection.wait_for_room.should be_false
      # nothing is taken or said after it
      peer.request(3).should be_nil
      peer.connection.close
      peer.said.should be_empty
    end

    it "comes after the last response when the client is leaving" do
      peer = Peer.ready
      stream = peer.request!(1)
      peer.send(Type::GOAWAY, payload: Bytes.new(8))
      peer.connection.finished?.should be_false
      peer.connection.wait_for_room.should be_true
      peer.respond(stream, end_stream: true)
      peer.connection.finished?.should be_true
      peer.connection.wait_for_room.should be_false
    end

    it "comes after the last response when the client sends nothing more" do
      peer = Peer.ready
      whole, half = peer.request!(1), peer.request!(3, Peer::POST, end_stream: false)
      peer.data(3, "part")
      peer.connection.receive_end
      # the rest of it can't come
      peer.said.should eq(["RST_STREAM 3 CANCEL"])
      expect_raises(IO::Error) { peer.connection.read(half, Bytes.new(10)) }

      peer.connection.finished?.should be_false
      peer.connection.wait_until_finished(1.millisecond).should be_false
      finished = Channel(Bool).new
      spawn { finished.send(peer.connection.wait_until_finished(5.seconds)) }
      Fiber.yield
      peer.respond(whole, end_stream: true)
      finished.receive.should be_true
      peer.connection.finished?.should be_true
      peer.connection.close
      peer.said.should eq(["HEADERS 1 END", "GOAWAY 0 NO_ERROR"])
    end

    it "does not wait for windows that can't grow any more" do
      peer = Peer.ready
      peer.settings({4, 10})
      waiting, first, second = peer.request!(1), peer.request!(3), peer.request!(5)
      peer.respond(waiting)
      peer.connection.write(waiting, Bytes.new(11))
      peer.said.should eq(["SETTINGS ACK", "HEADERS 1", "DATA 1 10"])
      peer.connection.receive_end
      peer.said.should eq(["RST_STREAM 1 CANCEL"])
      expect_raises(IO::Error) { peer.connection.write(waiting, Bytes.new(1)) }

      # what fits is sent
      peer.respond(first)
      peer.connection.write(first, Bytes.new(10))
      peer.connection.finish(first)
      peer.said.should eq(["HEADERS 3", "DATA 3 10 END"])

      peer.respond(second)
      peer.connection.write(second, Bytes.new(10))
      peer.said.should eq(["HEADERS 5", "DATA 5 10"])
      peer.connection.output.wait if peer.connection.output.given?
      peer.connection.write(second, Bytes.new(1))
      # who sends has to hear of it, though there is nothing to send
      peer.connection.output.given?.should be_true
      peer.said.should eq(["RST_STREAM 5 CANCEL"])
      peer.connection.finished?.should be_true
    end

    it "is noticed when a PING gets no answer" do
      peer = Peer.ready
      peer.connection.ping.should be_true
      ping = peer.output[0]
      peer.connection.ping.should be_false
      peer.ping(ack: true, data: ping.payload)
      peer.connection.ping.should be_true
    end
  end

  it "keeps little memory for request bodies that were read, whatever the client sends" do
    peer = Peer.ready
    scratch = Bytes.new(200_000)
    streams = Array.new(100) do |i|
      stream = peer.request!(2 * i + 1, Peer::POST, end_stream: false)
      12.times { peer.send(Type::DATA, 0_u8, stream.id, Bytes.new(16_384)) }
      while peer.connection.read(stream, scratch)
      end
      peer.output
      stream
    end
    streams.sum(&.received.size).should eq(0)
    streams.sum(&.received.capacity).should be <= 2 * 1_048_576 + 98 * 16_384

    peer.connection.rest
    streams.sum(&.received.capacity).should eq(0)
  end

  describe "with many responses waiting" do
    it "keeps little memory for them, and sends every one whole" do
      peer = Peer.ready
      streams = Array.new(100) { |i| peer.request!(2 * i + 1).tap { |stream| peer.respond(stream) } }
      left = streams.to_h { |stream| {stream, 200_000} }
      chunk = Bytes.new(65_536)
      write = -> do
        left.each do |stream, size|
          while size > 0 && (count = peer.connection.write(stream, chunk[0, Math.min(size, chunk.size)])) > 0
            size -= count
          end
          peer.connection.finish(stream) if size == 0 && !stream.ending?
          left[stream] = size
        end
      end

      write.call
      streams.min_of(&.outgoing.size).should eq(16_384)
      held = [] of Int32
      sent = Hash(UInt32, Int32).new(0)
      400.times do |i|
        streams.each { |stream| peer.window_update(stream.id, 200_000) } if i == 0
        peer.window_update(0, 60_000)
        peer.output.each { |frame| sent[frame.stream_id] += frame.payload.size if frame.name == "DATA" }
        write.call
        held << streams.sum(&.outgoing.capacity)
      end
      held.max.should be <= 524_288 + 100 * 16_384
      sent.values.should eq(Array.new(100, 200_000))
      peer.connection.@outgoing_memory.should eq(0)
    end

    it "gives back the memory of those that were cancelled" do
      peer = Peer.ready
      8.times do |i|
        stream = peer.request!(2 * i + 1)
        peer.respond(stream)
        peer.connection.write(stream, Bytes.new(65_536)).should eq(65_536)
      end
      late = peer.request!(17)
      peer.respond(late)
      peer.connection.write(late, Bytes.new(65_536)).should eq(16_384)
      peer.connection.write(late, Bytes.new(65_536)).should eq(0)
      peer.reset(1)
      peer.connection.write(late, Bytes.new(65_536)).should be > 0
    end
  end
end
