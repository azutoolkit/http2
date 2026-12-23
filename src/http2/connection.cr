require "./frame"
require "./heads"
require "./lock"
require "./hpack"
require "./message"
require "./output"
require "./priority"
require "./rate_limit"
require "./server/config"
require "./settings"
require "./ready_streams"
require "./stream"

module HTTP2
  # The server's side of an HTTP/2 connection (RFC 9113), without its socket:
  # frames go in with `receive`, and what there is to send comes out of `take`.
  # Handlers use `respond`, `write`, `finish`, `read` and `cancel`.
  #
  # Every method may be called from any fiber. None of them waits.
  # :nodoc:
  class Connection
    # Frames that end a client which sends them over and over, all of them empty.
    MAX_EMPTY_DATA_FRAMES = 10
    # The memory a request body may keep for what comes next once it was read:
    # that of a few streams, or, when there are more, a frame's for each.
    KEPT_MEMORY = 1_048_576
    FEW_STREAMS =         2

    # Within this round trip, a window of 1 MiB lets more than a gigabit through
    # in a second: a larger one would only take memory.
    NEARBY = 5.milliseconds
    # The memory of responses that is kept for the next ones.
    SPARE_MEMORY = 262_144
    # The largest identifier of a stream.
    MAX_STREAM_ID = 0x7fff_ffff_u32
    # WINDOW_UPDATE frames that are useful for each DATA frame sent.
    UPDATES_PER_FRAME =     10
    MAX_UPDATE_CREDIT = 10_000
    # Bytes besides DATA that may wait for a client before no more is read
    # from it: see `wait_for_room`.
    MAX_CONTROL_SIZE = 262_144
    # Bytes that may wait there before a short response has to wait its turn.
    MAX_AT_ONCE = Frame::DEFAULT_MAX_SIZE

    # Signalled when there is something to `take`.
    getter output = Signal.new
    # Whether the one who takes lets requests begin first. For those who wait for
    # it, and may know it late: without the lock.
    property? gathering = false
    # Signalled when the control frames were taken, and when the last request was
    # served of a client that sends nothing more.
    @room = Signal.new

    # The header block being received.
    private class Block
      getter stream_id : UInt32
      getter? end_stream : Bool
      getter dependency : UInt32?
      getter bytes = IO::Memory.new
      property frames = 0

      def initialize(@stream_id, @end_stream, @dependency)
      end
    end

    @streams = {} of UInt32 => Stream
    # The fields of the header block being dealt with.
    @fields = Message::Fields.new
    @heads = Heads.new
    @idle_since : Time::Instant = Time.instant
    # Streams with something to send that their own window allows.
    @ready = ReadyStreams.new
    # Priorities that came before the requests they are about.
    @early_priorities = {} of UInt32 => Priority
    # Bytes of responses sent.
    @data_sent = 0_u64
    # Responses that were left to be sent, with their end: no handler waits for
    # them any more. When those have to be looked at next.
    @finished = 0
    @look_at : Time::Instant?
    # The memory of what waits to be sent, of all streams.
    @outgoing_memory = 0
    # Those with something in what was taken last. For the one who takes.
    @in_flight = [] of Stream
    # Frames to send before any DATA, in order.
    @control = IO::Memory.new
    # Answers in `@control`.
    @replies = 0

    @peer = PeerSettings.new
    @peer_ready = false
    @peer_leaving = false
    # Whether the client sends nothing more, so that no window will grow.
    @peer_ended = false
    @settings_acknowledged = false
    @block : Block?
    @empty_data_frames = 0
    @send_window = Flow::SendWindow.new
    @update_credit = 0

    # The highest stream opened by the client, and the highest one served.
    @last_seen = 0_u32
    @last_served = 0_u32
    # Streams this server reset: what the client sent before it knew is ignored.
    @reset_streams = Deque(UInt32).new

    @max_block_size : Int64
    @max_block_frames : Int64

    # How long the client took to answer the settings: a round trip.
    @round_trip = Time::Span.zero
    @started_at = Time.instant
    # When the client last got more of the connection's window.
    @topped_up_at = Time.instant

    @pings = 0_u64
    @pings_answered = 0_u64
    # The last stream served, once the client was told there won't be more.
    @final_stream : UInt32?
    @preparing_to_leave = false
    @closed = false
    # Set while nobody waits for `output`.
    @come_back : (->)?

    def initialize(@config : Server::Config = Server::Config.new)
      @mutex = HTTP2.lock
      @decoder = HPACK::Decoder.new
      # What responses had their data in, kept while the connection is in use.
      @spare = ByteQueue::Spare.new(SPARE_MEMORY)
      # The header block that is being written, in memory used again.
      @block_to_send = IO::Memory.new
      @encoder = HPACK::Encoder.new
      @receive_window = Flow::ReceiveWindow.new(Math.max(@config.connection_window_size, Flow::DEFAULT_WINDOW))
      # the client doesn't know this server's settings until it says so
      @stream_window = Flow::DEFAULT_WINDOW
      @resets = RateLimit.new(@config.reset_burst, @config.reset_rate)
      @control_frames = RateLimit.new(@config.control_burst, @config.control_rate)
      @priority_frames = RateLimit.new(@config.control_burst, @config.control_rate)
      # what is over the limit is still decoded, up to here
      @max_block_size = Math.max(@config.max_header_list_size, Frame::DEFAULT_MAX_SIZE).to_i64 * 4
      @max_block_frames = Math.max(5_i64, @max_block_size // Frame::DEFAULT_MAX_SIZE * 5 // 4)
    end

    # Sends this server's settings: its part of the connection preface.
    def start : Nil
      sending do
        Frame.write_settings(@control, {
          {PeerSettings::MAX_CONCURRENT_STREAMS, @config.max_concurrent_streams.to_u32},
          {PeerSettings::INITIAL_WINDOW_SIZE, @config.stream_window_size.to_u32},
          {PeerSettings::MAX_HEADER_LIST_SIZE, @config.max_header_list_size.to_u32},
          {PeerSettings::NO_RFC7540_PRIORITIES, 1_u32},
        })
        extra = @config.connection_window_size - Flow::DEFAULT_WINDOW
        Frame.write_window_update(@control, 0_u32, extra) if extra > 0
      end
    end

    # Since when no request is in flight. Nil while one is.
    def idle_since : Time::Instant?
      @mutex.synchronize { @idle_since if @streams.empty? }
    end

    # Whether the client sent its settings.
    def ready? : Bool
      @mutex.synchronize { @peer_ready }
    end

    # Whether a header block has begun and not ended.
    def in_header_block? : Bool
      @mutex.synchronize { !@block.nil? }
    end

    def closed? : Bool
      @mutex.synchronize { @closed }
    end

    # Whether one side is leaving, or the client sends nothing more, and the last
    # request was served.
    def finished? : Bool
      @mutex.synchronize { over? }
    end

    private def over? : Bool
      @closed || ((@peer_leaving || @peer_ended || !@final_stream.nil?) && @streams.empty?)
    end

    # ------------------------------------------------------ from the client

    # Checks the header of a frame, before its payload is read.
    def check(header : Frame::Header) : Nil
      return if header.length <= Frame::DEFAULT_MAX_SIZE
      raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "frame of #{header.length} bytes")
    end

    # Takes a frame. Returns a stream when it completed the head of a request.
    #
    # Raises `ConnectionError` when the connection can't go on: see `fail`.
    def receive(header : Frame::Header, payload : Bytes) : Stream?
      @mutex.synchronize do
        return if @closed
        begin
          process(header, payload)
        rescue ex : StreamError
          refuse(ex)
        end
      end
    end

    # Waits while too much is waiting for the client: one that sends requests and
    # reads no responses must not fill the memory. False when it is `finished?`.
    def wait_for_room : Bool
      # without the lock: what changes meanwhile might as well change after this
      return true unless @closed || @peer_leaving || @final_stream || @control.size >= MAX_CONTROL_SIZE
      loop do
        @mutex.synchronize do
          return false if over?
          return true if @control.size < MAX_CONTROL_SIZE
        end
        @room.wait
      end
    end

    # The client sends nothing more, but may still read. Requests that are not
    # whole never will be: they are cut short. The others are served.
    def receive_end : Nil
      sending do
        @peer_ended = true
        @streams.values.each { |stream| cut_short(stream, ErrorCode::CANCEL) if stream.state.receiving? }
      end
    end

    # After `receive_end`, waits until the last request is served, for *timeout* at
    # most. Whether it was.
    def wait_until_finished(timeout : Time::Span) : Bool
      deadline = Time.instant + timeout
      until finished?
        left = deadline - Time.instant
        return false unless left.positive?
        @room.wait?(left)
      end
      true
    end

    private def process(header : Frame::Header, payload : Bytes) : Stream?
      type = header.type
      unless @peer_ready || (type == Frame::Type::SETTINGS && !header.flag?(Frame::Flag::ACK))
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "the first frame is not SETTINGS")
      end
      if block = @block
        unless type == Frame::Type::CONTINUATION && header.stream_id == block.stream_id
          raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "frame type #{type} inside a header block")
        end
        return receive_continuation(block, header, payload)
      end

      case type
      when Frame::Type::HEADERS         then return receive_headers(header, payload)
      when Frame::Type::DATA            then receive_data(header, payload)
      when Frame::Type::WINDOW_UPDATE   then receive_window_update(header, payload)
      when Frame::Type::SETTINGS        then receive_settings(header, payload)
      when Frame::Type::RST_STREAM      then receive_reset(header, payload)
      when Frame::Type::PING            then receive_ping(header, payload)
      when Frame::Type::PRIORITY        then receive_priority(header, payload)
      when Frame::Type::PRIORITY_UPDATE then receive_priority_update(header, payload)
      when Frame::Type::GOAWAY
        Frame::GoAway.parse(header, payload)
        @peer_leaving = true
      when Frame::Type::PUSH_PROMISE
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "PUSH_PROMISE from a client")
      when Frame::Type::CONTINUATION
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "CONTINUATION outside a header block")
      else
        # unknown types are ignored (RFC 9113, section 5.5)
        spend_control
      end
      nil
    end

    private def receive_headers(header : Frame::Header, payload : Bytes) : Stream?
      frame = Frame::Headers.parse(header, payload)
      id = header.stream_id
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "client opened stream #{id}") if id.even?
      return receive_block(id, frame.fragment, frame.end_stream, frame.dependency) if frame.end_headers

      block = @block = Block.new(id, frame.end_stream, frame.dependency)
      extend_block(block, frame.fragment)
      nil
    end

    private def receive_continuation(block : Block, header : Frame::Header, payload : Bytes) : Stream?
      extend_block(block, payload)
      return unless header.flag?(Frame::Flag::END_HEADERS)
      @block = nil
      receive_block(block.stream_id, block.bytes.to_slice, block.end_stream?, block.dependency)
    end

    private def extend_block(block : Block, fragment : Bytes) : Nil
      block.frames += 1
      if block.frames > @max_block_frames || block.bytes.size + fragment.size > @max_block_size
        raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "endless header block")
      end
      block.bytes.write(fragment)
    end

    private def receive_block(id : UInt32, bytes : Bytes, end_stream : Bool, dependency : UInt32?) : Stream?
      # decoded whatever becomes of it, or the next block could not be
      block = begin
        @decoder.decode(bytes, @config.max_header_list_size, @fields)
      rescue ex : HPACK::Error
        raise ConnectionError.new(ErrorCode::COMPRESSION_ERROR, ex.message || "invalid header block")
      end

      if stream = @streams[id]?
        receive_trailers(stream, block, end_stream)
        nil
      elsif id > @last_seen
        open(id, block, end_stream, dependency)
      else
        on_closed_stream(id)
        nil
      end
    ensure
      @fields.clear
    end

    private def open(id : UInt32, block : HPACK::Decoder::Block, end_stream : Bool, dependency : UInt32?) : Stream?
      @last_seen = id
      # the client was told this stream would not be served
      return if @final_stream

      raise StreamError.new(id, ErrorCode::PROTOCOL_ERROR, "stream depends on itself") if dependency == id
      raise StreamError.new(id, ErrorCode::REFUSED_STREAM, "too many streams") if @streams.size >= @config.max_concurrent_streams
      return refuse_large(id, end_stream) if block.too_large?

      head = well_formed(id) { @heads.of(block.fields) }
      if end_stream && head.request.content_length.try(&.> 0)
        raise StreamError.new(id, ErrorCode::PROTOCOL_ERROR, "content-length without a body")
      end

      stream = Stream.new(id, end_stream ? nil : Flow::ReceiveWindow.new(@stream_window), Flow::SendWindow.new(@peer.initial_window_size), @spare)
      stream.request = head.request
      stream.forwarded = head.forwarded
      # a frame is newer than the header, if it came
      priority = early_priority(id) || head.priority
      stream.priority = priority if priority && !head.forwarded
      stream.state = stream.state.remote_ended if end_stream
      @streams[id] = stream
      @last_served = id
      @update_credit = Math.min(@update_credit + UPDATES_PER_FRAME, MAX_UPDATE_CREDIT)
      stream
    end

    # The priority that came before the request, if one did. Those of requests
    # that will never come are forgotten.
    private def early_priority(id : UInt32) : Priority?
      return if @early_priorities.empty?
      priority = @early_priorities.delete(id)
      @early_priorities.reject! { |other, _| other < id }
      priority
    end

    # Answers a request whose header section is over the limit.
    private def refuse_large(id : UInt32, end_stream : Bool) : Nil
      fields = [{":status", "431"}, {"content-length", "0"}]
      Frame.write_headers(@control, id, @encoder.encode(fields), true, @peer.max_frame_size)
      reset(id, ErrorCode::NO_ERROR) unless end_stream
      count_reply
      spend_reset
      wake
    end

    private def receive_trailers(stream : Stream, block : HPACK::Decoder::Block, end_stream : Bool) : Nil
      raise StreamError.new(stream.id, ErrorCode::STREAM_CLOSED, "HEADERS after the end of the request") unless stream.state.receiving?
      raise StreamError.new(stream.id, ErrorCode::PROTOCOL_ERROR, "second HEADERS that does not end the request") unless end_stream
      raise StreamError.new(stream.id, ErrorCode::ENHANCE_YOUR_CALM, "trailer section over the limit") if block.too_large?
      well_formed(stream.id) { Message.trailers(block.fields) }
      end_request(stream)
    end

    private def well_formed(id : UInt32, &)
      yield
    rescue ex : Message::Malformed
      raise StreamError.new(id, ErrorCode::PROTOCOL_ERROR, ex.message || "malformed message")
    end

    private def receive_data(header : Frame::Header, payload : Bytes) : Nil
      frame = Frame::Data.parse(header, payload)
      # what the connection's window counts does not depend on the stream
      raise ConnectionError.new(ErrorCode::FLOW_CONTROL_ERROR, "more data than the connection allows") unless @receive_window.receive(payload.size)

      stream = @streams[header.stream_id]?
      unless stream && stream.state.receiving? && stream.receive_window.receive(payload.size)
        # nobody will read it
        reclaim(payload.size)
        return on_closed_stream(header.stream_id) unless stream
        raise StreamError.new(stream.id, ErrorCode::STREAM_CLOSED, "DATA after the end of the request") unless stream.state.receiving?
        raise StreamError.new(stream.id, ErrorCode::FLOW_CONTROL_ERROR, "more data than the stream allows")
      end

      count_empty(frame)
      reclaim(frame.padding, stream) if frame.padding > 0
      stream.received_size += frame.data.size
      if (expected = stream.request.content_length) && stream.received_size > expected
        reclaim(frame.data.size)
        raise StreamError.new(stream.id, ErrorCode::PROTOCOL_ERROR, "body larger than content-length")
      end
      stream.received.write(frame.data)
      end_request(stream) if frame.end_stream
      stream.notify_readable
    end

    private def count_empty(frame : Frame::Data) : Nil
      if !frame.data.empty? || frame.end_stream
        @empty_data_frames = 0
        return
      end
      spend_control
      @empty_data_frames += 1
      raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "too many empty DATA frames") if @empty_data_frames > MAX_EMPTY_DATA_FRAMES
    end

    private def end_request(stream : Stream) : Nil
      if (expected = stream.request.content_length) && stream.received_size != expected
        raise StreamError.new(stream.id, ErrorCode::PROTOCOL_ERROR, "body smaller than content-length")
      end
      stream.state = stream.state.remote_ended
      stream.notify_readable
    end

    private def receive_window_update(header : Frame::Header, payload : Bytes) : Nil
      # the more was sent, the more of these are useful
      @update_credit > 0 ? (@update_credit -= 1) : spend_control
      increment = Frame::WindowUpdate.parse(header, payload).increment

      if header.stream_id == 0
        raise ConnectionError.new(ErrorCode::FLOW_CONTROL_ERROR, "connection window too large") unless @send_window.grow(increment)
        wake unless @ready.empty?
      elsif stream = @streams[header.stream_id]?
        raise StreamError.new(stream.id, ErrorCode::FLOW_CONTROL_ERROR, "stream window too large") unless stream.send_window.grow(increment)
        enqueue(stream)
      else
        on_closed_stream(header.stream_id, harmless: true)
      end
    end

    private def receive_settings(header : Frame::Header, payload : Bytes) : Nil
      frame = Frame::Settings.parse(header, payload)
      return settings_acknowledged if frame.ack

      spend_control
      @peer_ready = true
      window = @peer.initial_window_size
      Frame.write_settings_ack(@control)
      count_reply
      frame.values.each { |id, value| @peer.apply(id, value) }
      @encoder.limit = @peer.header_table_size
      resize_send_windows(@peer.initial_window_size - window)
      wake
    end

    private def resize_send_windows(difference : Int64) : Nil
      return if difference == 0
      @streams.each_value do |stream|
        raise ConnectionError.new(ErrorCode::FLOW_CONTROL_ERROR, "stream window too large") unless stream.send_window.grow(difference)
        enqueue(stream)
      end
    end

    private def settings_acknowledged : Nil
      return spend_control if @settings_acknowledged
      @settings_acknowledged = true
      @round_trip = Time.instant - @started_at
      @stream_window = @config.stream_window_size
      @streams.each_value(&.receive_window?.try(&.resize(@stream_window)))
    end

    private def receive_reset(header : Frame::Header, payload : Bytes) : Nil
      Frame::RstStream.parse(header, payload)
      if stream = @streams[header.stream_id]?
        remove(stream, "the client cancelled the request")
        spend_reset
      else
        on_closed_stream(header.stream_id, harmless: true)
        spend_control
      end
    end

    private def receive_ping(header : Frame::Header, payload : Bytes) : Nil
      ping = Frame::Ping.parse(header, payload)
      spend_control
      if ping.ack
        return if ping.data != @pings
        @pings_answered = @pings
        # the client knows now that it must not open streams
        say_last_stream if @preparing_to_leave
      else
        Frame.write_ping(@control, ping.data, ack: true)
        count_reply
        wake
      end
    end

    private def receive_priority(header : Frame::Header, payload : Bytes) : Nil
      spend_control
      frame = Frame::Priority.parse(header, payload)
      raise StreamError.new(header.stream_id, ErrorCode::PROTOCOL_ERROR, "stream depends on itself") if frame.dependency == header.stream_id
    end

    private def prioritize(stream : Stream, priority : Priority) : Nil
      if own = stream.own_priority
        priority = priority.with(own)
      end
      queued = stream.queued?
      @ready.delete(stream) if queued
      stream.priority = priority
      @ready.push(stream) if queued
    end

    # A client changes its mind about a response (RFC 9218, section 7.1).
    private def receive_priority_update(header : Frame::Header, payload : Bytes) : Nil
      raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "too many PRIORITY_UPDATE frames") unless @priority_frames.spend?
      frame = Frame::PriorityUpdate.parse(header, payload)
      id = frame.stream_id
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "PRIORITY_UPDATE for stream #{id}") if id.even?

      priority = Priority.parse(frame.value)
      if stream = @streams[id]?
        return if stream.forwarded?
        prioritize(stream, priority)
      elsif id > @last_seen && (@early_priorities.has_key?(id) || @early_priorities.size < @config.max_concurrent_streams)
        @early_priorities[id] = priority
      end
    end

    # A frame for a stream that is not open. Those a client may send before it
    # knows that the stream ended are *harmless*.
    private def on_closed_stream(id : UInt32, harmless : Bool = false) : Nil
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "frame on idle stream #{id}") if id > @last_seen || id.even?
      return if harmless || @reset_streams.includes?(id)
      return if (final = @final_stream) && id > final
      raise ConnectionError.new(ErrorCode::STREAM_CLOSED, "frame on closed stream #{id}")
    end

    # Ends the stream an error is about.
    private def refuse(error : StreamError) : Nil
      # nothing was opened that could be reset
      raise ConnectionError.new(error.code, error.message || "") if error.stream_id > @last_seen
      if stream = @streams[error.stream_id]?
        remove(stream, error.message || "stream error")
      end
      reset(error.stream_id, error.code)
      count_reply
      spend_reset
      wake
    end

    private def spend_control : Nil
      raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "too many frames without use") unless @control_frames.spend?
    end

    private def spend_reset : Nil
      raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "too many requests reset") unless @resets.spend?
    end

    private def count_reply : Nil
      @replies += 1
      raise ConnectionError.new(ErrorCode::ENHANCE_YOUR_CALM, "answers are not read") if @replies > @config.max_queued_replies
    end

    # --------------------------------------------------------- to the client

    # Adds to *output* what can be sent now, about *room* bytes at most: the most
    # urgent streams first. Of those as urgent, the ones their client wants whole
    # get every other frame, one stream after the other, and the rest take turns.
    #
    # `give_back` has to follow when it was sent, or never will be. Returns whether
    # that is the end: the connection is closed.
    def take(output : Output, room : Int32) : Bool
      @mutex.synchronize do
        loop do
          take_control(output)
          break if output.size >= room
          break unless take_data(output) || (@peer_ended && cut_stuck)
        end
        @closed
      end
    end

    # Gives handlers what they lent, and was in the output, back.
    def give_back : Nil
      return if @in_flight.empty?
      @mutex.synchronize do
        @in_flight.each do |stream|
          stream.in_flight = false
          stream.notify_writable
        end
        @in_flight.clear
      end
    end

    private def take_control(output : Output) : Nil
      return if @control.size == 0
      output.head.write(@control.to_slice)
      @control.clear
      @replies = 0
      @room.give
    end

    # Writes one DATA frame. False when none can be sent.
    private def take_data(output : Output) : Bool
      @ready.take { |queue| take_data(output, queue) }
    end

    private def take_data(output : Output, queue : Deque(Stream)) : Bool
      queue.size.times do
        stream = queue.shift
        size = stream.peek(Frame::DEFAULT_MAX_SIZE).size.to_i64
        size = Math.min(size, Math.min(stream.send_window.available, @send_window.available))
        if size <= 0 && stream.pending > 0
          # waits for the connection's window here, for its own outside
          stream.send_window.available > 0 ? queue.push(stream) : (stream.queued = false)
          next
        end

        send_data(output, stream, Math.max(size, 0).to_i)
        return true
      end
      false
    end

    # Cuts short what waits for a window, when none will grow any more. For when
    # nothing else can be sent. False when there is nothing.
    private def cut_stuck : Bool
      stuck = @streams.values.select { |stream| stream.pending > 0 }
      stuck.each { |stream| cut_short(stream, ErrorCode::CANCEL) }
      !stuck.empty?
    end

    private def send_data(output : Output, stream : Stream, size : Int32) : Nil
      last = stream.ending? && size == stream.pending
      Frame::Header.new(size, Frame::Type::DATA, last ? Frame::Flag::END_STREAM : Frame::Flag::NONE, stream.id).write(output.head)
      if stream.outgoing.empty?
        send_lent(output, stream, size)
      else
        output.head.write(stream.peek(size))
        stream.outgoing.skip(size)
      end
      count_sent(stream, size)

      stream.queued = false
      last ? end_response(stream) : enqueue(stream, first: stream.priority.whole?)
      # one that lent something has to wait for `give_back`
      stream.notify_writable unless stream.in_flight?
    end

    private def send_lent(output : Output, stream : Stream, size : Int32) : Nil
      if output.add(stream.lent[0, size]) && !stream.in_flight?
        stream.in_flight = true
        @in_flight << stream
      end
      stream.lent += size
    end

    # Puts a stream in the queue, if it has something to send that its window
    # allows.
    private def enqueue(stream : Stream, first : Bool = false) : Nil
      return if stream.queued? || !stream.state.sending?
      if stream.pending == 0
        return unless stream.ending?
      elsif stream.send_window.available <= 0
        # see `cut_stuck`
        wake if @peer_ended
        return
      end
      stream.queued = true
      @ready.push(stream, first)
      wake
    end

    # ---------------------------------------------------- from the handlers

    # Sends the head of a response, or an interim one. *priority* is the value of
    # its `Priority` field.
    def respond(stream : Stream, fields : Enumerable({String, String}), end_stream : Bool, priority : String? = nil) : Nil
      sending do
        check_open(stream)
        send_head(stream, fields, end_stream, priority)
        end_response(stream) if end_stream
      end
    end

    private def send_head(stream : Stream, fields : Enumerable({String, String}), end_stream : Bool, priority : String?) : Nil
      if priority
        stream.own_priority = priority
        prioritize(stream, stream.priority)
      end
      @block_to_send.clear
      if fields.is_a?(Message::ResponseFields)
        fields.encode(@encoder, @block_to_send)
      else
        @encoder.encode(@block_to_send, fields)
      end
      Frame.write_headers(@control, stream.id, @block_to_send.to_slice, end_stream, @peer.max_frame_size)
    end

    # Sends the head of a response, and with it the whole *body*, of a frame at
    # most, if that need not wait. Returns whether it did, which ends the response.
    def respond(stream : Stream, fields : Enumerable({String, String}), body : Bytes, priority : String? = nil) : Bool
      sending do
        check_open(stream)
        send_head(stream, fields, false, priority)
        next false unless at_once?(stream, body.size)
        Frame.write(@control, Frame::Type::DATA, Frame::Flag::END_STREAM, stream.id, body)
        count_sent(stream, body.size)
        end_response(stream)
        true
      end
    end

    # Whether *size* bytes can be sent before all that comes later: nothing waits
    # for its turn, and the windows allow it. As the stream ends with that, not
    # for much: the number of streams no longer limits what waits for a client
    # that reads nothing.
    private def at_once?(stream : Stream, size : Int32) : Bool
      @ready.empty? && @control.size + size <= MAX_AT_ONCE &&
        size <= Math.min(stream.send_window.available, @send_window.available)
    end

    private def count_sent(stream : Stream, size : Int32) : Nil
      stream.send_window.spend(size)
      @send_window.spend(size)
      stream.sent += size
      @data_sent += size
      @update_credit = Math.min(@update_credit + UPDATES_PER_FRAME, MAX_UPDATE_CREDIT)
    end

    # Takes as much of *slice* as there is room for. Returns how much: after 0,
    # `Stream#wait_writable` waits for more.
    def write(stream : Stream, slice : Bytes) : Int32
      @mutex.synchronize do
        check_open(stream)
        count = Math.min(slice.size, room_for(stream, slice.size) - stream.outgoing.size)
        if count <= 0
          stream.expect_writable
          return 0
        end
        account(stream) { stream.outgoing!.write(slice[0, count]) }
        enqueue(stream)
        count
      end
    end

    # Takes all of *slice* without copying it: it must not change until `returned?`
    # says so. False when that can't be. With the *last* of a response goes its
    # end, unless the handler may still read from the request, which that ends too.
    def lend(stream : Stream, slice : Bytes, last : Bool = false) : Bool
      @mutex.synchronize do
        check_open(stream)
        return false if stream.in_flight? || !stream.lent.empty?
        stream.lent = slice
        stream.ending = last && !stream.state.receiving? && stream.received.empty?
        enqueue(stream)
        true
      end
    end

    # Whether what was lent was sent, and may be changed again. Raises when it
    # won't be sent, but not before it may be changed. After false,
    # `Stream#wait_writable` waits for it.
    def returned?(stream : Stream) : Bool
      @mutex.synchronize do
        unless stream.in_flight?
          return true if stream.lent.empty? && (stream.state.sending? || (stream.ending? && !stream.failure))
          raise IO::Error.new(stream.failure || "the response has ended") unless stream.state.sending?
        end
        stream.expect_writable
        false
      end
    end

    # How much of a response may wait to be sent when there are *more* bytes of
    # it. A frame always may: a stream never waits for another one to make room.
    private def room_for(stream : Stream, more : Int32) : Int32
      queue = stream.outgoing
      room = Math.min(queue.size.to_i64 + more, @config.send_buffer_size).to_i
      return room if room <= queue.capacity || room <= Frame::DEFAULT_MAX_SIZE

      growth = ByteQueue.capacity_for(room) - queue.capacity
      return room if @outgoing_memory + growth <= @config.connection_send_buffer_size
      Math.min(room, Math.max(queue.capacity, Frame::DEFAULT_MAX_SIZE))
    end

    # Yields to what may change the memory of a stream's response.
    private def account(stream : Stream, &) : Nil
      before = stream.outgoing.capacity
      yield
      @outgoing_memory += stream.outgoing.capacity - before
    end

    # Ends the response after what was written.
    def finish(stream : Stream) : Nil
      @mutex.synchronize do
        check_open(stream)
        stream.ending = stream.left = true
        @finished += 1
        enqueue(stream)
      end
    end

    # Bytes the client took since the last call, for a response that waits: its
    # own when only its own window holds it back, or else all of the
    # connection's, as this server chose to send others first.
    def progress(stream : Stream) : UInt64
      @mutex.synchronize { moved(stream) }
    end

    private def moved(stream : Stream) : UInt64
      held_back = stream.send_window.available <= 0 && stream.pending > 0
      moved = held_back ? stream.sent - stream.sent_seen : @data_sent - stream.data_sent_seen
      stream.sent_seen = stream.sent
      stream.data_sent_seen = @data_sent
      moved
    end

    # Whether it is time for `give_up_slow`, though there is something to send.
    def slow_ones_due? : Bool
      return false if @finished == 0
      @mutex.synchronize do
        return false if @finished == 0
        now = Time.instant
        now >= (@look_at ||= now + @config.stall_timeout)
      end
    end

    # Cuts responses short that no handler waits for, and whose client takes them
    # too slowly. Returns when to look again, or nil if there are none.
    def give_up_slow : Time::Span?
      # `finish` wakes who asks here after it changed this
      return if @finished == 0
      @mutex.synchronize do
        @look_at = nil
        return if @finished == 0
        now = Time.instant
        least = @config.stall_timeout
        slow = nil
        @streams.each_value do |stream|
          next unless stream.left?
          left = patience(stream, now)
          left.positive? ? (least = Math.min(least, left)) : (slow ||= [] of Stream) << stream
        end
        if slow
          slow.each { |stream| cut_short(stream, ErrorCode::CANCEL) }
          wake
        end
        @look_at = now + least
        least
      end
    end

    # What is left of it for the client of a finished response.
    private def patience(stream : Stream, now : Time::Instant) : Time::Span
      pace = stream.pace ||= @config.pace
      if before = stream.looked_at
        pace.waited(now - before)
      end
      stream.looked_at = now
      pace.moved(moved(stream))
      pace.left
    end

    def open?(stream : Stream) : Bool
      # without the lock: it may be closed right after this as well
      !stream.state.closed?
    end

    # Reads from the body of a request. Returns 0 at its end, and nil when the
    # rest did not arrive yet: `Stream#wait_readable` waits for it.
    def read(stream : Stream, slice : Bytes) : Int32?
      @mutex.synchronize do
        if failure = stream.failure
          raise IO::Error.new(failure)
        end
        count = stream.received.read(slice)
        if count > 0
          stream.received.trim(@streams.size > FEW_STREAMS ? Frame::DEFAULT_MAX_SIZE : KEPT_MEMORY)
          reclaim(count, stream)
          count
        elsif !stream.state.receiving?
          0
        else
          stream.waited = true
          stream.expect_readable
          nil
        end
      end
    end

    # Cuts a response short.
    def cancel(stream : Stream, code : ErrorCode) : Nil
      sending do
        cut_short(stream, code) if @streams.has_key?(stream.id)
      end
    end

    private def cut_short(stream : Stream, code : ErrorCode) : Nil
      remove(stream, "the request was cancelled")
      reset(stream.id, code)
    end

    # ------------------------------------------------- the connection's end

    # Asks the client if it is still there. False when it did not answer the
    # last time.
    def ping : Bool
      sending do
        return false if @pings != @pings_answered
        send_ping
        true
      end
    end

    # The same without an answer to expect: a client that is gone, and did not
    # only end its side, makes the next write fail after this one.
    def probe : Nil
      sending { send_ping }
    end

    def ping_answered? : Bool
      @mutex.synchronize { @pings == @pings_answered }
    end

    # Tells the client to open no more streams. Those it opened before it knew
    # are served; its answer to a PING says that it knows.
    def prepare_to_leave : Nil
      sending do
        next if @closed || @preparing_to_leave
        @preparing_to_leave = true
        Frame.write_goaway(@control, MAX_STREAM_ID, ErrorCode::NO_ERROR)
        send_ping
      end
    end

    # Leaves without waiting for that answer.
    def leave : Nil
      sending { say_last_stream unless @closed }
    end

    # Tells the client which stream is the last one that will be served.
    private def say_last_stream : Nil
      return if @final_stream
      final = @final_stream = @last_served
      Frame.write_goaway(@control, final, ErrorCode::NO_ERROR)
      wake
    end

    # Ends the connection because of an error.
    def fail(error : ConnectionError) : Nil
      close(error.code, error.message || "")
    end

    # Ends the connection. What there is to `take` tells the client why.
    def close(code : ErrorCode = ErrorCode::NO_ERROR, reason : String = "") : Nil
      sending do
        next if @closed
        @closed = true
        Frame.write_goaway(@control, @final_stream || @last_served, code, reason) unless @final_stream && code.no_error?
        @streams.values.each { |stream| remove(stream, "the connection ended") }
        @room.give
      end
    end

    # Gives up memory that is only there to be used again. The fiber that writes
    # is woken, as it has some too.
    def rest : Nil
      @mutex.synchronize do
        @block_to_send = IO::Memory.new
        @fields = Message::Fields.new
        @heads.clear
        @encoder.rest
        @streams.each_value do |stream|
          stream.received.trim
          account(stream) { stream.outgoing.trim }
        end
        @spare.clear
        wake
      end
    end

    # Lets the one who waits for `output` leave: *come_back* is called, once,
    # when there is something again. False when there is already.
    def leave_output(&come_back : ->) : Bool
      @mutex.synchronize do
        return false if @output.given?
        @come_back = come_back
      end
      true
    end

    # Called with the lock held.
    private def wake : Nil
      if come_back = @come_back
        @come_back = nil
        come_back.call
      else
        @output.give
      end
    end

    private def sending(&)
      @mutex.synchronize do
        begin
          yield
        ensure
          wake
        end
      end
    end

    private def send_ping : Nil
      @pings += 1
      Frame.write_ping(@control, @pings, ack: false)
    end

    private def check_open(stream : Stream) : Nil
      raise IO::Error.new(stream.failure || "the response has ended") unless stream.state.sending? && !stream.ending?
    end

    private def end_response(stream : Stream) : Nil
      stream.state = stream.state.local_ended
      @resets.earn
      # a client still sending its request must stop (RFC 9113, section 8.1)
      reset(stream.id, ErrorCode::NO_ERROR) unless stream.state.closed?
      remove(stream, stream.state.closed? && stream.received.empty? ? nil : "the response has ended")
      # the answer wakes the fiber that reads, which ends the connection
      send_ping if @final_stream && @streams.empty?
    end

    private def reset(id : UInt32, code : ErrorCode) : Nil
      Frame.write_rst_stream(@control, id, code)
      @reset_streams.push(id)
      @reset_streams.shift if @reset_streams.size > 2 * @config.max_concurrent_streams
    end

    private def remove(stream : Stream, failure : String?) : Nil
      return unless @streams.delete(stream.id)
      @finished -= 1 if stream.left?
      if @streams.empty?
        @idle_since = Time.instant
        # see `wait_until_finished`
        @room.give if @peer_ended
      end
      @ready.delete(stream) if stream.queued?
      stream.queued = false
      stream.state = Stream::State::Closed
      stream.failure = failure
      unread = stream.received.size
      stream.received.clear
      account(stream) { stream.outgoing.clear }
      stream.lent = Bytes.empty
      reclaim(unread)
      stream.notify_readable
      stream.notify_writable
    end

    # How large the connection's window may become. A client is told of more once
    # a quarter of a window is used, and hears of it a round trip later. When the
    # rest does not last that long it has to wait, and distance, not the line or
    # the handler, holds its upload back. *stream* may use three quarters of the
    # window, and three of those can be on their way: a quarter of the whole has
    # to last for 4/9 of a round trip, and a little more to be sure.
    private def widest_for_all(stream : Stream?) : Int32
      return 0 unless stream && stream.waited? && @round_trip > NEARBY
      Time.instant - @topped_up_at < @round_trip * 0.6 ? @config.max_connection_window_size : 0
    end

    # How large the window of a stream may become. A handler that had to wait for
    # the client gets more ahead of it, so that distance does not hold an upload
    # back. A quarter of the connection's window stays for the others.
    private def widest(stream : Stream) : Int32
      # until it has the settings, the client counts from another window
      return 0 unless @settings_acknowledged && stream.waited?
      @receive_window.size // 4 * 3
    end

    # Gives the client back what was received and dealt with.
    private def reclaim(size : Int32, stream : Stream? = nil) : Nil
      return if size == 0
      if (increment = @receive_window.reclaim(size) { widest_for_all(stream) }) > 0
        @topped_up_at = Time.instant
        Frame.write_window_update(@control, 0_u32, increment)
        wake
      end
      return unless stream && stream.state.receiving?

      if (increment = stream.receive_window.reclaim(size) { widest(stream) }) > 0
        stream.waited = false
        Frame.write_window_update(@control, stream.id, increment)
        wake
      end
    end
  end
end
