module HTTP2::HPACK
  # Writes *value* with a *prefix*-bit prefix after *flags* (RFC 7541, section 5.1).
  # :nodoc:
  def self.write_integer(io : IO, flags : UInt8, prefix : Int32, value : Int) : Nil
    mask = (1 << prefix) - 1
    if value < mask
      io.write_byte(flags | value.to_u8)
      return
    end

    io.write_byte(flags | mask.to_u8)
    rest = value - mask
    while rest >= 0x80
      io.write_byte(((rest & 0x7f) | 0x80).to_u8)
      rest >>= 7
    end
    io.write_byte(rest.to_u8)
  end

  # Reads the representations of a header block.
  # :nodoc:
  struct Reader
    # No index or length of a block that fits a connection's limits is larger.
    MAX_INTEGER = (1 << 28) - 1

    def initialize(@bytes : Bytes)
      @position = 0
    end

    def done? : Bool
      @position >= @bytes.size
    end

    def peek : UInt8
      raise Error.new("truncated header block") if done?
      @bytes.unsafe_fetch(@position)
    end

    def byte : UInt8
      value = peek
      @position += 1
      value
    end

    def integer(prefix : Int32) : Int32
      mask = (1 << prefix) - 1
      value = byte.to_i & mask
      return value if value < mask

      # four more bytes hold 28 bits
      {0, 7, 14, 21}.each do |shift|
        octet = byte
        value += (octet & 0x7f).to_i << shift
        if octet & 0x80 == 0
          raise Error.new("integer too large") if value > MAX_INTEGER
          return value
        end
      end
      raise Error.new("integer too large")
    end

    def string : String
      huffman = peek & 0x80 != 0
      length = integer(7)
      raise Error.new("truncated string") if length > @bytes.size - @position
      raw = @bytes[@position, length]
      @position += length
      huffman ? Huffman.decode(raw) : String.new(raw)
    end
  end
end
