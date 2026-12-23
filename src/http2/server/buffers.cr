require "../lock"

module HTTP2
  class Server
    # The buffers of the responses of one connection, used again by the next
    # ones. They never go to another connection, whose client could be sent
    # what was left in them.
    # :nodoc:
    class Buffers
      # What is kept while the connection is in use.
      LIMIT = 4

      def initialize
        @mutex = HTTP2.lock
        @free = Array(UInt8*).new(LIMIT)
      end

      # A buffer of `IO::DEFAULT_BUFFER_SIZE` bytes.
      def take : UInt8*
        @mutex.synchronize { @free.pop? } || GC.malloc_atomic(IO::DEFAULT_BUFFER_SIZE).as(UInt8*)
      end

      # Takes back a buffer nobody will use any more.
      def give(buffer : UInt8*) : Nil
        @mutex.synchronize { @free.push(buffer) if @free.size < LIMIT }
      end

      def clear : Nil
        @mutex.synchronize { @free.clear }
      end

      def size : Int32
        @mutex.synchronize { @free.size }
      end
    end
  end
end
