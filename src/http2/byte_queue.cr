module HTTP2
  # Bytes on their way through: written at one end, read at the other. An empty
  # one keeps its memory until `trim`, as what comes in parts would ask for it
  # again and again.
  # :nodoc:
  class ByteQueue
    # The memory of queues that needed it no longer, for the next ones of the
    # same connection. It never goes to another one, whose client could be sent
    # what was left in it. Not for more than one fiber at a time.
    class Spare
      # Less is cheap to get.
      SMALLEST = 16_384

      # Keeps no more than *limit* bytes.
      def initialize(@limit : Int32)
        @buffers = [] of Bytes
        @size = 0
      end

      def take(size : Int32) : Bytes?
        return if size < SMALLEST
        return unless index = @buffers.rindex { |buffer| buffer.size == size }
        @size -= size
        @buffers.delete_at(index)
      end

      def give(buffer : Bytes) : Nil
        return if buffer.size < SMALLEST || @size + buffer.size > @limit
        @size += buffer.size
        @buffers.push(buffer)
      end

      def clear : Nil
        @buffers = [] of Bytes
        @size = 0
      end
    end

    # One that stays empty, for all who need no other: it is never written to.
    NONE = ByteQueue.new

    getter size = 0

    # Used in a circle: what does not fit at its end goes on at its beginning.
    @buffer = Bytes.empty
    @start = 0

    def initialize(@spare : Spare? = nil)
    end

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
      release if @size == 0 && @buffer.size > limit
    end

    def clear : Nil
      return if @buffer.empty?
      release
      @start = 0
      @size = 0
    end

    private def grow(needed : Int32) : Nil
      size = ByteQueue.capacity_for(needed)
      # not set to zero: no more is read from it than was written
      buffer = @spare.try(&.take(size)) || Bytes.new(GC.malloc_atomic(size).as(UInt8*), size)
      first = peek(@size)
      first.copy_to(buffer)
      @buffer[0, @size - first.size].copy_to(buffer + first.size)
      release
      @buffer = buffer
      @start = 0
    end

    private def release : Nil
      @spare.try(&.give(@buffer))
      @buffer = Bytes.empty
    end
  end
end
