require "../spec_helper"
require "../support/peer"

private alias Type = HTTP2::Frame::Type
private alias Flag = HTTP2::Frame::Flag

# Sends frames chosen at random, mostly plausible ones, while handlers chosen
# at random read and answer. Whatever happens, the server may only refuse the
# connection with a `ConnectionError`, and may never send more than it was
# allowed to, on a stream it may not use, a frame out of order, or memory that a
# handler has got back.
private class Fuzzer
  # What handlers write over the memory they lent, once it is theirs again.
  REUSED = 0xee_u8

  @peer : Peer
  @streams = [] of HTTP2::Stream
  @next_id = 1_u32
  # What the client allows, by stream.
  @window = 65_535_i64
  @initial = 65_535_i64
  @windows = {} of UInt32 => Int64
  # Streams the server ended.
  @ended = Set(UInt32).new
  @answering = Set(UInt32).new
  # What handlers lent, and wait for.
  @loans = {} of HTTP2::Stream => Bytes
  getter requests = 0
  getter returns = 0

  def initialize(@random : Random)
    @peer = Peer.ready(stream_window_size: @random.rand(1..70_000), max_concurrent_streams: @random.rand(1..20),
      max_header_list_size: 2000, control_burst: 100_000, reset_burst: 100_000, max_queued_replies: 100_000)
  end

  def run(steps : Int32) : Nil
    steps.times do
      @random.rand(3) == 0 ? handler_step : client_step
      output if @random.rand(3) == 0
      reclaim
    end
    check(@peer.output)
  rescue ex : HTTP2::ConnectionError
    @peer.connection.fail(ex)
    last = @peer.output.last
    last.name.should eq("GOAWAY")
    last.code.should eq(ex.code)
    @streams.each { |stream| @peer.connection.open?(stream).should be_false }
  end

  # Handlers go on, and the client may cancel, while the system still reads what
  # was taken.
  private def output : Nil
    frames = @peer.output(@random.rand(1..50_000)) do
      @random.rand(4).times do
        @random.next_bool ? handler_step : on_stream { |id| @peer.reset(id) }
        reclaim
      end
    end
    check(frames)
  end

  private def reclaim : Nil
    @loans.reject! do |stream, bytes|
      returned = begin
        @peer.connection.returned?(stream)
      rescue IO::Error
        # it won't be sent
        true
      end
      next false unless returned
      @returns += 1
      bytes.fill(REUSED)
      true
    end
  end

  private def client_step : Nil
    case @random.rand(100)
    when 0...30  then open
    when 30...50 then on_stream { |id| @peer.data(id, @random.random_bytes(@random.rand(0..3000)), @random.rand(4) == 0) }
    when 50...65 then grow
    when 65...72 then on_stream { |id| @peer.reset(id) }
    when 72...77 then on_stream { |id| @peer.request(id, [{"x-trailer", "1"}]) }
    when 77...82 then resize
    when 82...86 then @peer.ping(@random.next_bool)
    when 86...89 then on_stream { |id| padded(id) }
    when 89...91 then @peer.settings_ack
    when 91...94 then split
    when 94      then @peer.priority_update(@random.rand(@next_id + 6) | 1, ["u=0", "u=7, i", "i", "?"].sample(@random))
    when 95      then on_stream { |id| @peer.send(Type::PRIORITY, 0_u8, id, @random.random_bytes(5)) }
    when 96...98 then @peer.send(@random.rand(10..255).to_u8, @random.rand(256).to_u8, @random.rand(20), @random.random_bytes(10))
    when 98      then @peer.connection.prepare_to_leave if @random.rand(10) == 0
    else
      # anything at all
      anything if @random.rand(5) == 0
    end
  end

  private def anything : Nil
    type, flags = @random.rand(0..10).to_u8, @random.rand(256).to_u8
    id = @random.rand(0..@next_id.to_i + 2).to_u32
    payload = @random.random_bytes(@random.rand(0..40))
    # by chance it lets the server send more
    if type == Type::WINDOW_UPDATE && payload.size == 4
      grown(id, IO::ByteFormat::BigEndian.decode(UInt32, payload) & 0x7fff_ffff)
    end
    @peer.send(type, flags, id, payload)
  end

  private def grown(id : UInt32, increment : Int) : Nil
    id == 0 ? (@window += increment) : (@windows[id] = @windows.fetch(id, @initial) + increment)
  end

  private def on_stream(&) : Nil
    return if @next_id == 1
    # mostly live ones
    id = @random.rand(20) == 0 ? @random.rand(1_u32..@next_id) | 1 : @streams.select { |stream| @peer.connection.open?(stream) }.sample(@random).id
    yield id
  rescue IndexError
  end

  private def fields : Array({String, String})
    fields = @random.next_bool ? Peer::GET : Peer::POST
    case @random.rand(8)
    when 0 then fields + [{"x-large", "a" * @random.rand(0..3000)}]
    when 3 then fields + [{"priority", "u=#{@random.rand(8)}#{", i" if @random.next_bool}"}]
    when 1 then fields + [{"content-length", @random.rand(0..5).to_s}]
    when 2 then fields + [{"Bad", "1"}]
    else        fields + [{"x-#{@random.rand(30)}", @random.rand(100).to_s}]
    end
  end

  private def open : Nil
    id = @next_id
    @next_id += 2
    @windows[id] = @initial
    opened(@peer.request(id, fields, @random.next_bool))
  end

  private def split : Nil
    id = @next_id
    @next_id += 2
    @windows[id] = @initial
    block = @peer.encoder.encode(fields)
    cut = @random.rand(0..block.size)
    @peer.send(Type::HEADERS, @random.next_bool ? Flag::END_STREAM : 0_u8, id, block[0, cut])
    opened(@peer.send(Type::CONTINUATION, Flag::END_HEADERS, id, block + cut))
  end

  private def opened(stream : HTTP2::Stream?) : Nil
    return unless stream
    @requests += 1
    @streams << stream
  end

  private def padded(id : UInt32) : Nil
    padding = @random.rand(0..20)
    @peer.send(Type::DATA, Flag::PADDED, id, Bytes.new(1 + padding + @random.rand(0..5)).tap { |bytes| bytes[0] = padding.to_u8 })
  end

  private def grow : Nil
    increment = @random.rand(1..20_000)
    if @random.next_bool
      grown(0, increment)
      @peer.window_update(0, increment)
    else
      on_stream do |id|
        grown(id, increment)
        @peer.window_update(id, increment)
      end
    end
  end

  private def resize : Nil
    size = @random.rand(0_i64..100_000_i64)
    @windows.transform_values! { |window| window + size - @initial }
    @initial = size
    @peer.settings({4, size})
  end

  private def handler_step : Nil
    # mostly those that are open: soon most are not
    @streams.reject! { |stream| !@peer.connection.open?(stream) && !@loans.has_key?(stream) } if @random.rand(5) == 0
    return unless stream = @streams.empty? ? nil : @streams.sample(@random)
    # its handler waits, or gives up
    return (@peer.connection.cancel(stream, HTTP2::ErrorCode::CANCEL) if @random.rand(10) == 0) if @loans.has_key?(stream)
    case @random.rand(8)
    when 0, 1 then @peer.connection.read(stream, Bytes.new(@random.rand(1..5000)))
    when 2
      return unless @answering.add?(stream.id)
      @peer.respond(stream, @random.rand(4) == 0)
    when 3, 4 then @peer.connection.write(stream, Bytes.new(@random.rand(0..30_000))) if @answering.includes?(stream.id)
    when 5, 6
      @peer.respond(stream) if @answering.add?(stream.id)
      bytes = Bytes.new(@random.rand(1..(@random.rand(3) == 0 ? 60_000 : 8000)))
      @loans[stream] = bytes if @peer.connection.lend(stream, bytes)
    else
      if @answering.includes?(stream.id)
        @random.rand(5) == 0 ? @peer.connection.cancel(stream, HTTP2::ErrorCode::INTERNAL_ERROR) : @peer.connection.finish(stream)
      end
    end
  rescue IO::Error
    # the stream has ended
  end

  private def check(frames : Array(Wire)) : Nil
    frames.each do |frame|
      case frame.name
      when "DATA"
        @ended.includes?(frame.stream_id).should be_false
        frame.payload.includes?(REUSED).should be_false
        size = frame.payload.size
        size.should be <= Math.max(0, Math.min(@window, @windows[frame.stream_id])) if size > 0
        size.should be <= 16_384
        @window -= size
        @windows[frame.stream_id] -= size
      when "HEADERS"
        @ended.includes?(frame.stream_id).should be_false
        @peer.decoder.decode(frame.payload).fields.first[0].should eq(":status")
      when "WINDOW_UPDATE"
        frame.number.should be > 0
        @ended.includes?(frame.stream_id).should be_false
      end
      # an end may be followed by a reset, and by nothing else
      @ended << frame.stream_id if frame.end_stream? || frame.name == "RST_STREAM"
    end
  end
end

private def fuzz(seed : UInt64) : Fuzzer
  fuzzer = Fuzzer.new(Random.new(seed))
  begin
    fuzzer.run(500)
  rescue ex
    puts "FUZZ_SEED=#{seed}"
    raise ex
  end
  fuzzer
end

describe HTTP2::Connection do
  it "holds its rules whatever the client and the handlers do" do
    if seed = ENV["FUZZ_SEED"]?
      next fuzz(seed.to_u64)
    end
    deadline = Time.instant + (ENV["FUZZ_SECONDS"]? || "2").to_f.seconds
    requests = returns = 0
    until Time.instant > deadline
      fuzzer = fuzz(Random.rand(UInt64))
      requests += fuzzer.requests
      returns += fuzzer.returns
    end
    requests.should be > 100
    returns.should be > 100
  end

  it "may send more after a WINDOW_UPDATE that came by chance" do
    fuzz(9695196216461458593_u64)
  end
end
