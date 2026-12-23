require "./huffman_code"

# The static Huffman code of HPACK (RFC 7541, section 5.2), which QPACK uses too.
module HTTP2::HPACK::Huffman
  EOS = 256

  # The decoder reads four bits at a time. Its states are the inner nodes of
  # the code's tree; a code is at least five bits long, so four bits complete
  # one symbol at most.
  private record Step, state : UInt16, symbol : Int16

  # No code: the input went through the end-of-string code.
  private INVALID = -2_i16
  private NONE    = -1_i16

  # Steps by state and nibble, and whether input may end in each state: only
  # after less than a byte of ones (padding).
  private TABLE = build_table

  private def self.build_table : {Slice(Step), Slice(Bool)}
    # inner nodes: positive values are nodes, negative ones are symbols
    nodes = [{0, 0}]
    padding = [true]
    CODES.each_with_index do |(code, length), symbol|
      node = 0
      (length.to_i - 1).downto(0) do |shift|
        bit = (code >> shift) & 1
        if shift == 0
          child = -(symbol + 1)
        else
          child = bit == 0 ? nodes[node][0] : nodes[node][1]
          if child == 0
            child = nodes.size
            nodes << {0, 0}
            depth = length.to_i - shift
            padding << (depth < 8 && (code >> shift) == (1_u32 << depth) - 1)
          end
        end
        nodes[node] = bit == 0 ? {child, nodes[node][1]} : {nodes[node][0], child}
        node = child
      end
    end

    steps = Slice(Step).new(nodes.size * 16) do |index|
      node = index // 16
      symbol = NONE
      3.downto(0) do |shift|
        child = nodes[node][index.bit(shift)]
        if child < 0
          symbol = child == -(EOS + 1) ? INVALID : (-child - 1).to_i16
          break if symbol == INVALID
          node = 0
        else
          node = child
        end
      end
      Step.new(node.to_u16, symbol)
    end
    {steps, Slice(Bool).new(padding.size) { |i| padding[i] }}
  end

  # The size of *text* once encoded, in bytes.
  def self.encoded_size(text : String) : Int32
    bits = 0_i64
    text.each_byte { |byte| bits += CODES.unsafe_fetch(byte)[1] }
    ((bits + 7) // 8).to_i
  end

  def self.encode(io : IO, text : String) : Nil
    chunk = uninitialized UInt8[64]
    size = 0
    # the last *count* bits are still to be written: less than 32, to which the
    # longest code adds 30
    pending = 0_u64
    count = 0
    text.each_byte do |byte|
      code, length = CODES.unsafe_fetch(byte)
      pending = (pending << length) | code
      count += length
      next if count < 32

      count -= 32
      IO::ByteFormat::BigEndian.encode((pending >> count).to_u32!, chunk.to_slice[size, 4])
      size += 4
      if size == chunk.size
        io.write(chunk.to_slice)
        size = 0
      end
    end

    if count > 0
      # padded with the first bits of the end-of-string code: ones
      last = (pending << (32 - count)) | (UInt32::MAX >> count)
      IO::ByteFormat::BigEndian.encode(last.to_u32!, chunk.to_slice[size, 4])
      size += (count + 7) // 8
    end
    io.write(chunk.to_slice[0, size])
  end

  # Raises `HPACK::Error` when *bytes* is not the encoding of a string.
  def self.decode(bytes : Bytes) : String
    steps, padding = TABLE
    state = 0
    # the shortest code has five bits
    String.new(bytes.size * 8 // 5) do |buffer|
      size = 0
      bytes.each do |byte|
        {byte >> 4, byte & 0x0f}.each do |nibble|
          step = steps.unsafe_fetch(state * 16 + nibble)
          if step.symbol >= 0
            buffer[size] = step.symbol.to_u8!
            size += 1
          elsif step.symbol == INVALID
            raise Error.new("end-of-string code in a Huffman string")
          end
          state = step.state.to_i
        end
      end
      raise Error.new("invalid Huffman padding") unless padding[state]
      {size, 0}
    end
  end
end
