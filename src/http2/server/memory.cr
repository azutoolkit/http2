{% unless flag?(:gc_none) || flag?(:wasm32) %}
  lib LibGC
    fun http2_collect_and_unmap = GC_gcollect_and_unmap
  end
{% end %}

{% if flag?(:linux) && flag?(:gnu) %}
  lib LibC
    fun http2_malloc_trim = malloc_trim(pad : SizeT) : Int
  end
{% end %}

module HTTP2
  class Server
    # The garbage collector gives back what it found free the time before.
    private COLLECTIONS = 4

    # Gives the system the memory that this process holds and does not use, for
    # example after many clients came at once: the garbage collector keeps it
    # for later, and has no reason to run in a server with nothing to do.
    #
    # Everything stands still while it collects: a few times, for 10 to 20
    # milliseconds with 1000 connections. In between, requests are served. So it
    # is for a quiet moment, not for every one.
    def self.give_memory_back : Nil
      {% unless flag?(:gc_none) || flag?(:wasm32) %}
        COLLECTIONS.times do
          LibGC.http2_collect_and_unmap
          stats = GC.prof_stats
          break if stats.unmapped_bytes >= stats.free_bytes
          Fiber.yield
        end
      {% end %}
      {% if flag?(:linux) && flag?(:gnu) %}
        # what OpenSSL gave up
        LibC.http2_malloc_trim(0)
      {% end %}
    end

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

      # The part of a stack that is in use while a connection is idle, and more.
      private WAITING_SIZE = 4096

      # Clears the stack ahead of this fiber. Another fiber had it before, and what
      # that one left, or the garbage collector itself, may be the address of
      # memory nobody uses: it would be kept for as long as this fiber waits.
      @[NoInline]
      def self.clear_stack : Nil
        ahead = uninitialized UInt8[WAITING_SIZE]
        # volatile, or it would be left out: nobody reads it
        Intrinsics.memset(ahead.to_unsafe, 0_u8, WAITING_SIZE, true)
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
