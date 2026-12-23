require "openssl"
require "socket"
require "../output"
require "../pace"
require "./tls"

{% if flag?(:linux) %}
  lib LibC
    HTTP2_TCP_NOTSENT_LOWAT = 25
  end
{% end %}

{% if flag?(:linux) || flag?(:darwin) || flag?(:bsd) %}
  lib LibC
    struct HTTP2Vector
      base : UInt8*
      size : SizeT
    end

    fun http2_writev = writev(fd : Int, vectors : HTTP2Vector*, count : Int) : SSizeT

    HTTP2_MSG_PEEK     = 0x2
    HTTP2_MSG_DONTWAIT = {{ flag?(:linux) ? 0x40 : 0x80 }}
  end
{% end %}

module HTTP2
  class Server
    # The socket of a connection, or whatever else it is made of.
    # :nodoc:
    class Transport
      # How much the system takes that it can't send yet. What it has is out of
      # reach: a more urgent response waits until all of it was sent.
      UNSENT_SIZE = 131_072

      # Pieces for one call: as many as the output of a connection has.
      VECTORS = 64

      @tls : Tls?
      @write_timeout = 30.seconds
      # Whether the last read took all there was.
      @drained = false
      # What the client has to take in a second while something large is sent.
      property write_rate = 0

      def initialize(@io : IO)
        disable_delay
        limit_unsent
      end

      # Waits for the first bytes of *socket*, and leaves them there: a socket's
      # own `peek` would give it a buffer of 32 KB for as long as it is open.
      def self.peek(socket : Socket, slice : Bytes) : Bytes?
        {% if flag?(:linux) || flag?(:darwin) || flag?(:bsd) %}
          loop do
            count = LibC.recv(socket.fd, slice, slice.size, LibC::HTTP2_MSG_PEEK | LibC::HTTP2_MSG_DONTWAIT)
            return slice[0, count] if count >= 0
            raise IO::Error.from_errno("recv", target: socket) unless Errno.value.in?(Errno::EAGAIN, Errno::EWOULDBLOCK, Errno::EINTR)
            Crystal::EventLoop.current.wait_readable(socket)
          end
        {% else %}
          socket.peek
        {% end %}
      end

      # From here on, two fibers may use the connection at once.
      def take_over : Nil
        io = @io
        @tls = Tls.new?(io) if io.is_a?(OpenSSL::SSL::Socket)
        # what is written comes in large pieces already, and what is read goes to
        # memory that is given up when the connection is idle
        {io, socket}.each do |io|
          next unless io.is_a?(IO::Buffered)
          io.sync = true
          io.read_buffering = false
          Transport.drop_buffers(io) if io.is_a?(Socket)
        end
      end

      # The standard library keeps a socket's buffers, 32 KB each, until it is
      # closed, and has no use for them from here on.
      protected def self.drop_buffers(io : Socket) : Nil
        left = io.@in_buffer_rem
        # what was read already will be read from this
        pointerof(io.@in_buffer_rem).value = left.empty? ? Bytes.empty : left.dup
        pointerof(io.@in_buffer).value = Pointer(UInt8).null
        pointerof(io.@out_buffer).value = Pointer(UInt8).null if io.@out_count == 0
      end

      # Many frames are small, and must not wait until the client has
      # acknowledged the ones before.
      private def disable_delay : Nil
        socket.as?(TCPSocket).try(&.tcp_nodelay=(true))
      rescue IO::Error
        # the client is gone already
      end

      # Only makes a difference to how soon urgent responses arrive: if the
      # system can't, the rest works all the same.
      private def limit_unsent : Nil
        {% if flag?(:linux) %}
          return unless socket = self.socket.as?(TCPSocket)
          size = LibC::Int.new(UNSENT_SIZE)
          LibC.setsockopt(socket.fd, LibC::IPPROTO_TCP, LibC::HTTP2_TCP_NOTSENT_LOWAT, pointerof(size).as(Void*), sizeof(LibC::Int))
        {% end %}
      end

      # The socket below TLS.
      private def socket : Socket?
        io = @io
        io = io.@bio.to_reference.io if io.is_a?(OpenSSL::SSL::Socket)
        io.as?(Socket)
      end

      # Whether RFC 9113, section 9.2, allows what TLS negotiated: TLS 1.2 with
      # an ephemeral key exchange and an AEAD cipher, or anything newer.
      def adequate? : Bool
        return true unless (tls = @io).is_a?(OpenSSL::SSL::Socket)
        case tls.tls_version
        when "TLSv1.3" then true
        when "TLSv1.2" then Transport.adequate_cipher?(tls.cipher)
        else                false
        end
      end

      def self.adequate_cipher?(name : String) : Bool
        name.starts_with?(/(EC)?DHE-/) && name.matches?(/GCM|CCM|CHACHA20/)
      end

      def read_timeout=(span : Time::Span) : Nil
        io = @io
        io.read_timeout = span if io.responds_to?(:read_timeout=)
      end

      def write_timeout=(span : Time::Span) : Nil
        @write_timeout = span
        io = @io
        io.write_timeout = span if io.responds_to?(:write_timeout=)
      end

      # Reads what there is, and waits until *deadline* when there is nothing.
      # Returns 0 when the client is gone.
      def read(slice : Bytes, deadline : Time::Instant) : Int32
        left = deadline - Time.instant
        raise IO::TimeoutError.new("read timed out") unless left.positive?
        self.read_timeout = left
        wait_for_more if @drained
        read = (@tls || @io).read(slice)
        @drained = read < slice.size
        read
      end

      # The next read would find nothing: it is not even tried. What comes after a
      # read is told by `epoll` in any case, the end of the connection too. That a
      # read which does not fill the memory took all there was is only true of TCP.
      private def wait_for_more : Nil
        {% if Crystal::EventLoop.has_constant?(:Epoll) %}
          return unless (socket = @io).is_a?(TCPSocket)
          Crystal::EventLoop.current.as?(Crystal::EventLoop::Epoll).try(&.wait_readable(socket))
        {% end %}
      end

      # Sends *slice*.
      def write(slice : Bytes) : Nil
        io = @tls || @io
        io.write(slice)
        io.flush
      end

      # Sends *output*.
      def write(output : Output) : Nil
        return write(output.head.to_slice) if output.pieces.empty?
        {% if LibC.has_method?(:http2_writev) %}
          if socket = @io.as?(Socket)
            return write_vectors(socket, output)
          end
        {% end %}
        output.each { |bytes| write(bytes) }
      end

      # Whether it can send what is in several places at once. TLS can't: each
      # would become a record of its own.
      def takes_pieces? : Bool
        {% if LibC.has_method?(:http2_writev) %}
          @io.is_a?(Socket)
        {% else %}
          false
        {% end %}
      end

      {% if LibC.has_method?(:http2_writev) %}
        private def write_vectors(socket : Socket, output : Output) : Nil
          memory = uninitialized LibC::HTTP2Vector[VECTORS]
          vectors = memory.to_slice
          count = 0
          output.each do |bytes|
            if count == VECTORS
              write_vectors(socket, vectors)
              count = 0
            end
            vectors[count] = LibC::HTTP2Vector.new(base: bytes.to_unsafe, size: LibC::SizeT.new(bytes.size))
            count += 1
          end
          write_vectors(socket, vectors[0, count])
        end

        private def write_vectors(socket : Socket, vectors : Slice(LibC::HTTP2Vector)) : Nil
          # made for the first wait: most need none
          pace = nil
          until vectors.empty?
            sent = LibC.http2_writev(socket.fd, vectors, vectors.size)
            if sent >= 0
              pace.try(&.moved(sent))
              vectors = Transport.skip(vectors, sent.to_u64)
            elsif Errno.value.in?(Errno::EAGAIN, Errno::EWOULDBLOCK)
              pace ||= Pace.new(@write_timeout, @write_rate)
              pace.wait do |left|
                socket.write_timeout = left
                Crystal::EventLoop.current.wait_writable(socket)
              end
            elsif Errno.value != Errno::EINTR
              raise IO::Error.from_errno("writev", target: socket)
            end
          end
        ensure
          socket.write_timeout = @write_timeout if pace
        end

        # What is left of *vectors* after *size* bytes.
        protected def self.skip(vectors : Slice(LibC::HTTP2Vector), size : UInt64) : Slice(LibC::HTTP2Vector)
          until vectors.empty? || size < vectors[0].size
            size -= vectors[0].size
            vectors += 1
          end
          if size > 0
            first = vectors[0]
            vectors[0] = LibC::HTTP2Vector.new(base: first.base + size, size: first.size - size)
          end
          vectors
        end
      {% end %}

      # Gives up memory that is only there to be used again. For the fiber that
      # reads.
      def rest_reading : Nil
        @tls.try(&.rest_reading)
      end

      # The same for the fiber that writes.
      def rest_writing : Nil
        @tls.try(&.rest_writing)
      end

      # Ends the wait of the fiber that reads.
      def stop_reading : Nil
        socket.try(&.close_read)
      rescue IO::Error
      end

      # Fails whatever a fiber is doing with the socket.
      def abort : Nil
        socket.try do |socket|
          begin
            socket.close_write
          rescue IO::Error
          end
        end
        stop_reading
      end

      # Ends TLS, if there is any: the socket below is still open.
      def finish : Nil
        @tls.try(&.finish)
      end

      # Says that nothing more will be sent, then throws away what the client
      # still sends, until it closes its side or *timeout* has passed. A socket
      # closed with data unread would be reset, and the client could lose the
      # GOAWAY that says why.
      def linger(timeout : Time::Span) : Nil
        return unless socket = self.socket
        deadline = Time.instant + timeout
        self.write_timeout = timeout
        finish
        socket.flush
        socket.close_write

        scratch = Bytes.new(4096)
        while (left = deadline - Time.instant).positive?
          socket.read_timeout = left
          break if socket.read(scratch) == 0
        end
      rescue IO::Error | OpenSSL::Error
      end
    end
  end
end
