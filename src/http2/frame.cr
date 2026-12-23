require "./error"

module HTTP2
  # What a client sends first (RFC 9113, section 3.4).
  PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # Frames (RFC 9113, sections 4 and 6). `parse` methods check what can be
  # checked by looking at the frame alone: its size, its padding, its stream
  # identifier and its values.
  module Frame
    HEADER_SIZE = 9
    # The size every endpoint accepts; this one never announces more.
    DEFAULT_MAX_SIZE = 16_384

    module Type
      DATA            =  0x0_u8
      HEADERS         =  0x1_u8
      PRIORITY        =  0x2_u8
      RST_STREAM      =  0x3_u8
      SETTINGS        =  0x4_u8
      PUSH_PROMISE    =  0x5_u8
      PING            =  0x6_u8
      GOAWAY          =  0x7_u8
      WINDOW_UPDATE   =  0x8_u8
      CONTINUATION    =  0x9_u8
      PRIORITY_UPDATE = 0x10_u8
    end

    module Flag
      NONE        =  0x0_u8
      ACK         =  0x1_u8
      END_STREAM  =  0x1_u8
      END_HEADERS =  0x4_u8
      PADDED      =  0x8_u8
      PRIORITY    = 0x20_u8
    end

    record Header, length : Int32, type : UInt8, flags : UInt8, stream_id : UInt32 do
      def self.parse(bytes : Bytes) : Header
        length = bytes[0].to_i << 16 | bytes[1].to_i << 8 | bytes[2]
        new(length, bytes[3], bytes[4], Frame.uint31(bytes[5, 4]))
      end

      def flag?(flag : UInt8) : Bool
        flags & flag != 0
      end

      def write(io : IO) : Nil
        bytes = uninitialized UInt8[HEADER_SIZE]
        IO::ByteFormat::BigEndian.encode(length << 8 | type, bytes.to_slice[0, 4])
        bytes[4] = flags
        IO::ByteFormat::BigEndian.encode(stream_id, bytes.to_slice[5, 4])
        io.write(bytes.to_slice)
      end
    end

    # *padding* is what the frame holds beyond its data: it counts for flow
    # control all the same.
    record Data, data : Bytes, padding : Int32, end_stream : Bool do
      def self.parse(header : Header, payload : Bytes) : Data
        Frame.on_stream(header)
        data = Frame.unpad(header, payload)
        new(data, payload.size - data.size, header.flag?(Flag::END_STREAM))
      end
    end

    record Headers, fragment : Bytes, end_stream : Bool, end_headers : Bool, dependency : UInt32? do
      def self.parse(header : Header, payload : Bytes) : Headers
        Frame.on_stream(header)
        fragment = Frame.unpad(header, payload)
        dependency = nil
        if header.flag?(Flag::PRIORITY)
          raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "HEADERS frame too short for its priority") if fragment.size < 5
          dependency = Frame.uint31(fragment)
          fragment += 5
        end
        new(fragment, header.flag?(Flag::END_STREAM), header.flag?(Flag::END_HEADERS), dependency)
      end
    end

    # Prioritization by dependencies is obsolete (RFC 9113, section 5.3): the
    # frame is checked, then ignored.
    record Priority, dependency : UInt32 do
      def self.parse(header : Header, payload : Bytes) : Priority
        Frame.on_stream(header)
        raise StreamError.new(header.stream_id, ErrorCode::FRAME_SIZE_ERROR, "PRIORITY frame of #{payload.size} bytes") unless payload.size == 5
        new(Frame.uint31(payload))
      end
    end

    # What a client wants of a response now (RFC 9218, section 7.1).
    record PriorityUpdate, stream_id : UInt32, value : String do
      def self.parse(header : Header, payload : Bytes) : PriorityUpdate
        Frame.on_connection(header)
        raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "PRIORITY_UPDATE frame of #{payload.size} bytes") if payload.size < 4
        new(Frame.uint31(payload), String.new(payload + 4))
      end
    end

    record RstStream, code : UInt32 do
      def self.parse(header : Header, payload : Bytes) : RstStream
        Frame.on_stream(header)
        Frame.sized(payload, 4, "RST_STREAM")
        new(Frame.uint32(payload))
      end
    end

    record Settings, values : Array({UInt16, UInt32}), ack : Bool do
      def self.parse(header : Header, payload : Bytes) : Settings
        Frame.on_connection(header)
        ack = header.flag?(Flag::ACK)
        if (ack && !payload.empty?) || !payload.size.divisible_by?(6)
          raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "SETTINGS frame of #{payload.size} bytes")
        end
        values = Array.new(payload.size // 6) do |i|
          entry = payload[i * 6, 6]
          {IO::ByteFormat::BigEndian.decode(UInt16, entry[0, 2]), Frame.uint32(entry + 2)}
        end
        new(values, ack)
      end
    end

    record Ping, data : UInt64, ack : Bool do
      def self.parse(header : Header, payload : Bytes) : Ping
        Frame.on_connection(header)
        Frame.sized(payload, 8, "PING")
        new(IO::ByteFormat::BigEndian.decode(UInt64, payload), header.flag?(Flag::ACK))
      end
    end

    record GoAway, last_stream_id : UInt32, code : UInt32, debug : Bytes do
      def self.parse(header : Header, payload : Bytes) : GoAway
        Frame.on_connection(header)
        raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "GOAWAY frame of #{payload.size} bytes") if payload.size < 8
        new(Frame.uint31(payload), Frame.uint32(payload + 4), payload + 8)
      end
    end

    record WindowUpdate, increment : UInt32 do
      def self.parse(header : Header, payload : Bytes) : WindowUpdate
        Frame.sized(payload, 4, "WINDOW_UPDATE")
        increment = Frame.uint31(payload)
        if increment == 0
          raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "WINDOW_UPDATE of 0") if header.stream_id == 0
          raise StreamError.new(header.stream_id, ErrorCode::PROTOCOL_ERROR, "WINDOW_UPDATE of 0")
        end
        new(increment)
      end
    end

    # ----------------------------------------------------------- writing

    def self.write(io : IO, type : UInt8, flags : UInt8, stream_id : UInt32, payload : Bytes = Bytes.empty) : Nil
      Header.new(payload.size, type, flags, stream_id).write(io)
      io.write(payload)
    end

    # A header block as a HEADERS frame and the CONTINUATION frames it needs.
    def self.write_headers(io : IO, stream_id : UInt32, block : Bytes, end_stream : Bool, max_size : Int32) : Nil
      flags = end_stream ? Flag::END_STREAM : Flag::NONE
      type = Type::HEADERS
      loop do
        fragment = block[0, Math.min(block.size, max_size)]
        block += fragment.size
        flags |= Flag::END_HEADERS if block.empty?
        write(io, type, flags, stream_id, fragment)
        break if block.empty?
        type = Type::CONTINUATION
        flags = Flag::NONE
      end
    end

    def self.write_rst_stream(io : IO, stream_id : UInt32, code : ErrorCode) : Nil
      Header.new(4, Type::RST_STREAM, Flag::NONE, stream_id).write(io)
      io.write_bytes(code.value, IO::ByteFormat::BigEndian)
    end

    def self.write_settings(io : IO, values : Enumerable({UInt16, UInt32})) : Nil
      Header.new(values.size * 6, Type::SETTINGS, Flag::NONE, 0_u32).write(io)
      values.each do |id, value|
        io.write_bytes(id, IO::ByteFormat::BigEndian)
        io.write_bytes(value, IO::ByteFormat::BigEndian)
      end
    end

    def self.write_settings_ack(io : IO) : Nil
      write(io, Type::SETTINGS, Flag::ACK, 0_u32)
    end

    def self.write_ping(io : IO, data : UInt64, ack : Bool) : Nil
      Header.new(8, Type::PING, ack ? Flag::ACK : Flag::NONE, 0_u32).write(io)
      io.write_bytes(data, IO::ByteFormat::BigEndian)
    end

    def self.write_goaway(io : IO, last_stream_id : UInt32, code : ErrorCode, debug : String = "") : Nil
      Header.new(8 + debug.bytesize, Type::GOAWAY, Flag::NONE, 0_u32).write(io)
      io.write_bytes(last_stream_id, IO::ByteFormat::BigEndian)
      io.write_bytes(code.value, IO::ByteFormat::BigEndian)
      io << debug
    end

    def self.write_window_update(io : IO, stream_id : UInt32, increment : Int32) : Nil
      Header.new(4, Type::WINDOW_UPDATE, Flag::NONE, stream_id).write(io)
      io.write_bytes(increment.to_u32, IO::ByteFormat::BigEndian)
    end

    # ------------------------------------------------------------ checks

    # :nodoc:
    def self.on_stream(header : Header) : Nil
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "frame type #{header.type} on stream 0") if header.stream_id == 0
    end

    # :nodoc:
    def self.on_connection(header : Header) : Nil
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "frame type #{header.type} on stream #{header.stream_id}") unless header.stream_id == 0
    end

    # :nodoc:
    def self.sized(payload : Bytes, size : Int32, name : String) : Nil
      raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "#{name} frame of #{payload.size} bytes") unless payload.size == size
    end

    # :nodoc:
    def self.unpad(header : Header, payload : Bytes) : Bytes
      return payload unless header.flag?(Flag::PADDED)
      raise ConnectionError.new(ErrorCode::FRAME_SIZE_ERROR, "padded frame without a padding length") if payload.empty?
      size = payload.size - 1 - payload[0]
      raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "padding larger than the frame") if size < 0
      payload[1, size]
    end

    # :nodoc:
    def self.uint32(bytes : Bytes) : UInt32
      IO::ByteFormat::BigEndian.decode(UInt32, bytes[0, 4])
    end

    # Without the reserved bit, which receivers ignore.
    # :nodoc:
    def self.uint31(bytes : Bytes) : UInt32
      uint32(bytes) & 0x7fff_ffff_u32
    end
  end
end
