module HTTP2
  # Bytes on their way through: written at one end, read at the other. Holds no
  # memory while it is empty.
  # :nodoc:
  class ByteQueue
    getter size = 0

    @buffer = Bytes.empty
    @start = 0

    def empty? : Bool
      @size == 0
    end

    def write(bytes : Bytes) : Nil
      return if bytes.empty?
      make_room(bytes.size)
      bytes.copy_to(@buffer + (@start + @size))
      @size += bytes.size
    end

    def read(slice : Bytes) : Int32
      count = Math.min(slice.size, @size)
      peek(count).copy_to(slice)
      skip(count)
      count
    end

    # The first *count* bytes, valid until the next call.
    def peek(count : Int32) : Bytes
      @buffer[@start, count]
    end

    def skip(count : Int32) : Nil
      @size -= count
      @start += count
      clear if @size == 0
    end

    def clear : Nil
      @buffer = Bytes.empty
      @start = 0
      @size = 0
    end

    private def make_room(count : Int32) : Nil
      return if @start + @size + count <= @buffer.size

      needed = @size + count
      # moving is worth it when it frees half of the buffer
      target = needed <= @buffer.size // 2 ? @buffer : Bytes.new(Math.max(needed, @buffer.size * 2))
      @buffer[@start, @size].move_to(target)
      @buffer = target
      @start = 0
    end
  end
end
