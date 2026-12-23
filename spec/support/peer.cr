require "./wire"

# The client's side of a connection without a socket.
class Peer
  alias Type = HTTP2::Frame::Type
  alias Flag = HTTP2::Frame::Flag

  GET  = [{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}]
  POST = [{":method", "POST"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}]

  getter connection : HTTP2::Connection
  getter encoder = HTTP2::HPACK::Encoder.new
  getter decoder = HTTP2::HPACK::Decoder.new

  # Gives the connection to be, after the exchange of settings.
  def self.ready(**options) : Peer
    peer = new(**options)
    peer.settings
    peer.settings_ack
    peer.output
    peer
  end

  def initialize(**options)
    config = HTTP2::Server::Config.new
    {% for name in %w(max_concurrent_streams max_header_list_size stream_window_size connection_window_size max_connection_window_size send_buffer_size connection_send_buffer_size
                     reset_burst reset_rate control_burst control_rate max_queued_replies min_transfer_rate) %}
      options[:{{name.id}}]?.try { |value| config.{{name.id}} = value.as(Int32) }
    {% end %}
    options[:stall_timeout]?.try { |time| config.stall_timeout = time.as(Time::Span) }
    @connection = HTTP2::Connection.new(config)
    @connection.start
  end

  def send(type : UInt8, flags : UInt8 = 0_u8, id : Int = 0, payload : Bytes = Bytes.empty) : HTTP2::Stream?
    header = HTTP2::Frame::Header.new(payload.size, type, flags, id.to_u32)
    @connection.check(header)
    @connection.receive(header, payload)
  end

  def settings(*values) : Nil
    io = IO::Memory.new
    values.each do |id, value|
      io.write_bytes(id.to_u16, IO::ByteFormat::BigEndian)
      io.write_bytes(value.to_u32, IO::ByteFormat::BigEndian)
    end
    send(Type::SETTINGS, payload: io.to_slice)
  end

  def settings_ack : Nil
    send(Type::SETTINGS, Flag::ACK)
  end

  # Sends a request, and returns its stream when it is one to serve.
  def request(id : Int, fields = GET, end_stream = true) : HTTP2::Stream?
    flags = Flag::END_HEADERS | (end_stream ? Flag::END_STREAM : 0_u8)
    send(Type::HEADERS, flags, id, @encoder.encode(fields))
  end

  def request!(id : Int, fields = GET, end_stream = true) : HTTP2::Stream
    request(id, fields, end_stream) || raise "stream #{id} is not to be served"
  end

  def data(id : Int, bytes : Bytes | String, end_stream = false) : Nil
    send(Type::DATA, end_stream ? Flag::END_STREAM : 0_u8, id, bytes.to_slice)
  end

  def window_update(id : Int, increment : Int) : Nil
    send(Type::WINDOW_UPDATE, 0_u8, id, uint32(increment))
  end

  def reset(id : Int) : Nil
    send(Type::RST_STREAM, 0_u8, id, uint32(8))
  end

  def priority_update(id : Int, value : String, on : Int = 0) : Nil
    send(Type::PRIORITY_UPDATE, 0_u8, on, Bytes.new(4 + value.bytesize).tap { |bytes|
      uint32(id).copy_to(bytes)
      value.to_slice.copy_to(bytes + 4)
    })
  end

  def ping(ack = false, data = Bytes.new(8)) : Nil
    send(Type::PING, ack ? Flag::ACK : 0_u8, 0, data)
  end

  def uint32(value : Int) : Bytes
    Bytes.new(4).tap { |bytes| IO::ByteFormat::BigEndian.encode(value.to_u32, bytes) }
  end

  # The frames the server has to send now.
  def output(room = 1_000_000) : Array(Wire)
    output(room) { }
  end

  # The same, but yields while the system still reads what was lent.
  def output(room = 1_000_000, &) : Array(Wire)
    output = HTTP2::Output.new(takes_pieces: true)
    @connection.take(output, room)
    yield
    io = IO::Memory.new
    output.each { |bytes| io.write(bytes) }
    @connection.give_back
    io.rewind
    frames = [] of Wire
    while frame = Wire.read?(io)
      frames << frame
    end
    frames
  end

  # The same as strings: `HEADERS 1`, `RST_STREAM 3 CANCEL`...
  def said : Array(String)
    output.map do |frame|
      case frame.name
      when "RST_STREAM", "GOAWAY" then "#{frame.name} #{frame.stream_id} #{frame.code}"
      when "WINDOW_UPDATE"        then "WINDOW_UPDATE #{frame.stream_id} +#{frame.number}"
      when "DATA"                 then "DATA #{frame.stream_id} #{frame.payload.size}#{" END" if frame.end_stream?}"
      when "HEADERS"              then "HEADERS #{frame.stream_id}#{" END" if frame.end_stream?}"
      else                             "#{frame.name}#{" ACK" if frame.ack?}"
      end
    end
  end

  def respond(stream : HTTP2::Stream, end_stream = false) : Nil
    @connection.respond(stream, [{":status", "200"}], end_stream)
  end
end

def expect_connection_error(code : HTTP2::ErrorCode, message : String? = nil, &) : Nil
  error = expect_raises(HTTP2::ConnectionError, message) { yield }
  error.code.should eq(code)
end
