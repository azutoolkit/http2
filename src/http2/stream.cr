require "./byte_queue"
require "./error"
require "./flow"
require "./message"
require "./priority"

module HTTP2
  # One request and its response, as the connection sees them. The
  # connection's lock guards everything but the waiting.
  # :nodoc:
  class Stream
    # RFC 9113, section 5.1, without the states of server push. A stream is
    # idle before it exists here.
    enum State
      Open
      # The client ended its side.
      HalfClosedRemote
      # This server ended its side.
      HalfClosedLocal
      Closed

      def remote_ended : State
        case self
        in .open?, .half_closed_remote?  then HalfClosedRemote
        in .half_closed_local?, .closed? then Closed
        end
      end

      def local_ended : State
        case self
        in .open?, .half_closed_local?    then HalfClosedLocal
        in .half_closed_remote?, .closed? then Closed
        end
      end

      # Whether the client may still send DATA and trailers.
      def receiving? : Bool
        open? || half_closed_local?
      end

      def sending? : Bool
        open? || half_closed_remote?
      end
    end

    getter id : UInt32
    property state : State = State::Open
    property! request : Message::Request
    # Whether the header section left the stream open for a body. The state
    # can't tell: the body may have come, whole, before the handler asks.
    property? body = false

    # When its response is sent, among others.
    property priority = Priority.new
    # Whether it came through a proxy, so that its priority does not count.
    property? forwarded = false

    # What came and was not read, and what the client may still send.
    getter received = ByteQueue.new
    getter receive_window : Flow::ReceiveWindow
    # The size of the body so far, to compare with content-length.
    property received_size = 0_u64

    # What the response has and the client did not get.
    getter outgoing = ByteQueue.new
    getter send_window : Flow::SendWindow
    # Whether the handler found nothing to read since its window last grew.
    property? waited = false
    # Bytes of the response sent, and what `Connection#progress` saw last of
    # them and of the connection's.
    property sent = 0_u64
    property sent_seen = 0_u64
    property data_sent_seen = 0_u64
    # The response ends after `outgoing`.
    property? ending = false
    # In the connection's queue of streams with something to send.
    property? queued = false

    # The client was sent the whole response.
    property? answered = false
    # Why the stream can't be read or written any more.
    property failure : String?

    @readable = Channel(Nil).new(1)
    @writable = Channel(Nil).new(1)

    def initialize(@id : UInt32, @receive_window : Flow::ReceiveWindow, @send_window : Flow::SendWindow)
    end

    def notify_readable : Nil
      signal(@readable)
    end

    def notify_writable : Nil
      signal(@writable)
    end

    def wait_readable(timeout : Time::Span) : Nil
      wait(@readable, timeout, "read")
    end

    def wait_writable(timeout : Time::Span) : Nil
      wait(@writable, timeout, "write")
    end

    private def signal(channel : Channel(Nil)) : Nil
      select
      when channel.send(nil)
      else
        # one is waiting to be seen already
      end
    end

    private def wait(channel : Channel(Nil), timeout : Time::Span, operation : String) : Nil
      select
      when channel.receive
      when timeout(timeout)
        raise IO::TimeoutError.new("#{operation} timed out")
      end
    end
  end
end
