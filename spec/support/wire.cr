# A frame as the specs see it.
record Wire, type : UInt8, flags : UInt8, stream_id : UInt32, payload : Bytes do
  NAMES = %w(DATA HEADERS PRIORITY RST_STREAM SETTINGS PUSH_PROMISE PING GOAWAY WINDOW_UPDATE CONTINUATION)

  def self.read?(io : IO) : Wire?
    bytes = Bytes.new(9)
    return unless io.read_fully?(bytes)
    header = HTTP2::Frame::Header.parse(bytes)
    payload = Bytes.new(header.length)
    io.read_fully(payload)
    new(header.type, header.flags, header.stream_id, payload)
  end

  def name : String
    NAMES[type]? || "UNKNOWN"
  end

  def end_stream? : Bool
    type <= 1 && flags & 1 != 0
  end

  def ack? : Bool
    flags & 1 != 0
  end

  # The error code of RST_STREAM and GOAWAY.
  def code : HTTP2::ErrorCode
    offset = type == HTTP2::Frame::Type::GOAWAY ? 4 : 0
    HTTP2::ErrorCode.new(HTTP2::Frame.uint32(payload + offset))
  end

  # The increment of WINDOW_UPDATE, the last stream of GOAWAY.
  def number : UInt32
    HTTP2::Frame.uint31(payload)
  end
end
