module HTTP2
  class Server
    # Memory for what is read from a client, which an idle connection waits
    # without.
    # :nodoc:
    module Memory
      # What is read onto the stack first: most requests fit.
      FIRST_READ = 512

      private PAGE_SIZE = LibC.sysconf(LibC::SC_PAGESIZE).to_u64

      # Not set to zero: no more is to be read from it than came.
      def self.bytes(size : Int32) : Bytes
        Bytes.new(GC.malloc_atomic(size).as(UInt8*), size)
      end

      # Yields a few bytes to read into, and only then gets *size* bytes, which
      # begin with what was read. Returns them and how much that is.
      def self.after_read(size : Int32, & : Bytes -> Int32) : {Bytes, Int32}
        first = uninitialized UInt8[FIRST_READ]
        count = yield first.to_slice
        return {Bytes.empty, 0} if count == 0
        buffer = bytes(size)
        first.to_slice[0, count].copy_to(buffer)
        {buffer, count}
      end

      # Gives the system the part of this fiber's stack that was used once, by a
      # TLS handshake for example, and is not now.
      @[NoInline]
      def self.trim_stack : Nil
        {% if flag?(:linux) %}
          stack = Fiber.current.@stack
          return unless stack.reusable?
          here = 0
          # what the call below needs, and far more
          used = pointerof(here).address - 1024
          size = (used & ~(PAGE_SIZE - 1)) - stack.pointer.address
          LibC.madvise(stack.pointer, size, LibC::MADV_DONTNEED)
        {% end %}
      end
    end
  end
end
