module HTTP2
  # Bytes on their way through: written at one end, read at the other. An empty
  # one keeps its memory until `trim`, as what comes in parts would ask for it
  # again and again.
  # :nodoc:
  class ByteQueue
    getter size = 0

    # Used in a circle: what does not fit at its end goes on at its beginning.
    @buffer = Bytes.empty
    @start = 0

    # The memory one takes that has to hold *size* bytes.
    def self.capacity_for(size : Int32) : Int32
      Math.pw2ceil(size)
    end

    # The memory it holds.
    def capacity : Int32
      @buffer.size
    end

    def empty? : Bool
      @size == 0
    end

    def write(bytes : Bytes) : Nil
      return if bytes.empty?
      grow(@size + bytes.size) if @size + bytes.size > @buffer.size
      position = @start + @size
      position -= @buffer.size if position >= @buffer.size
      first = Math.min(bytes.size, @buffer.size - position)
      bytes[0, first].copy_to(@buffer + position)
      (bytes + first).copy_to(@buffer)
      @size += bytes.size
    end

    def read(slice : Bytes) : Int32
      count = 0
      until slice.empty? || empty?
        bytes = peek(slice.size)
        bytes.copy_to(slice)
        slice += bytes.size
        count += bytes.size
        skip(bytes.size)
      end
      count
    end

    # The first bytes, *limit* at most, valid until the next call. There may be
    # more after them.
    def peek(limit : Int32) : Bytes
      @buffer[@start, Math.min(Math.min(limit, @size), @buffer.size - @start)]
    end

    def skip(count : Int32) : Nil
      @size -= count
      @start += count
      @start -= @buffer.size if @start >= @buffer.size
      # what comes next is in one piece
      @start = 0 if @size == 0
    end

    # Gives up its memory if it is empty and holds more than *limit*.
    def trim(limit : Int32 = 0) : Nil
      @buffer = Bytes.empty if @size == 0 && @buffer.size > limit
    end

    def clear : Nil
      @buffer = Bytes.empty
      @start = 0
      @size = 0
    end

    private def grow(needed : Int32) : Nil
      size = ByteQueue.capacity_for(needed)
      # not set to zero: no more is read from it than was written
      buffer = Bytes.new(GC.malloc_atomic(size).as(UInt8*), size)
      first = peek(@size)
      first.copy_to(buffer)
      @buffer[0, @size - first.size].copy_to(buffer + first.size)
      @buffer = buffer
      @start = 0
    end
  end
end
