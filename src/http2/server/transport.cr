require "openssl"
require "socket"
require "./tls"

{% if flag?(:linux) %}
  lib LibC
    HTTP2_TCP_NOTSENT_LOWAT = 25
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

      @tls : Tls?

      def initialize(@io : IO)
        disable_delay
        limit_unsent
      end

      # From here on, two fibers may use the connection at once.
      def take_over : Nil
        io = @io
        @tls = Tls.new?(io) if io.is_a?(OpenSSL::SSL::Socket)
        # what is written comes in large pieces already
        io.sync = true if io.is_a?(IO::Buffered)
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
        io = @io
        io.write_timeout = span if io.responds_to?(:write_timeout=)
      end

      # Fills *slice* before *deadline*. False when the client is gone.
      def read(slice : Bytes, deadline : Time::Instant) : Bool
        until slice.empty?
          left = deadline - Time.instant
          raise IO::TimeoutError.new("read timed out") unless left.positive?
          self.read_timeout = left
          count = (@tls || @io).read(slice)
          return false if count == 0
          slice += count
        end
        true
      end

      # Sends *slice*.
      def write(slice : Bytes) : Nil
        io = @tls || @io
        io.write(slice)
        io.flush
      end

      # Gives up memory that is only there to be used again.
      def rest : Nil
        @tls.try(&.rest)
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
