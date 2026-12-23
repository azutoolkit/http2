require "./memory"
require "./transport"

module HTTP2
  class Server
    # What came from the client. Frames are looked at where they are: one read
    # may bring many of them, and none is copied to be parsed.
    # :nodoc:
    class Input
      # Room for a frame behind one that is only half there, in one read. A
      # socket reads into the memory it is given, without a copy, when that is
      # half of `IO::DEFAULT_BUFFER_SIZE` or more.
      LARGEST  = 2 * (Frame::HEADER_SIZE + Frame::DEFAULT_MAX_SIZE)
      SMALLEST = 1024

      @start = 0
      # How much there is that was not taken.
      getter size = 0

      def initialize(@transport : Transport)
        @buffer = Bytes.empty
      end

      def empty? : Bool
        @size == 0
      end

      # Waits until there are *count* bytes, `LARGEST` at most. The block says
      # until when, and is only asked if they are not there yet. False when the
      # client is gone.
      def fetch(count : Int32, & : -> Time::Instant) : Bool
        while @size < count
          deadline = yield
          if @buffer.empty?
            @buffer, @size = Memory.after_read(SMALLEST) { |first| @transport.read(first, deadline) }
            return false if @size == 0
            @start = 0
            next
          end
          make_room(count)
          free = @buffer + @size
          read = @transport.read(free, deadline)
          return false if read == 0
          @size += read
          # there may be more than it can hold
          resize(Math.min(@buffer.size * 2, LARGEST)) if read == free.size && @buffer.size < LARGEST
        end
        true
      end

      # The next *count* bytes, which must be there. They stay until the next
      # `fetch`.
      def take(count : Int32) : Bytes
        bytes = @buffer[@start, Math.min(count, @size)]
        @start += bytes.size
        @size -= bytes.size
        bytes
      end

      # Gives up memory that is only there to be used again.
      def rest : Nil
        return unless empty?
        @buffer = Bytes.empty
        @start = 0
      end

      # Moves what there is to the beginning.
      private def make_room(count : Int32) : Nil
        if count > @buffer.size
          resize(Math.pw2ceil(count).clamp(SMALLEST, LARGEST))
        elsif @start > 0
          @buffer[@start, @size].move_to(@buffer)
          @start = 0
        end
      end

      private def resize(size : Int32) : Nil
        buffer = Memory.bytes(size)
        @buffer[@start, @size].copy_to(buffer)
        @buffer = buffer
        @start = 0
      end
    end
  end
end
