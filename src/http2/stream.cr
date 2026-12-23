require "./byte_queue"
require "./error"
require "./flow"
require "./message"
require "./pace"
require "./priority"
require "./signal"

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
    # When its response is sent, among others.
    property priority = Priority.new
    # What the response says about it (RFC 9218, section 8): it counts for more
    # than what the client says, before or after.
    property own_priority : String?

    # Whether a proxy sent it, maybe for one of several clients. The headers of
    # `request` are the handler's, who may change them.
    property? forwarded = false

    # What came and was not read, and what the client may still send.
    # Without a body, that is nothing and no window.
    getter received : ByteQueue = ByteQueue::NONE
    getter! receive_window : Flow::ReceiveWindow
    # The size of the body so far, to compare with content-length.
    property received_size = 0_u64

    # What the response has and the client did not get.
    getter outgoing : ByteQueue = ByteQueue::NONE
    # What comes after it, in the memory of a handler that waits until it was
    # sent, and whether some of it is being sent.
    property lent = Bytes.empty
    property? in_flight = false
    getter send_window : Flow::SendWindow
    # Whether the handler found nothing to read since its window last grew.
    property? waited = false
    # Bytes of the response sent, and what `Connection#progress` saw last of
    # them and of the connection's.
    property sent = 0_u64
    property sent_seen = 0_u64
    property data_sent_seen = 0_u64
    # The response ends after `outgoing` and `lent`.
    property? ending = false
    # Its handler wrote the end and does not wait for the client any more.
    property? left = false
    # The patience left with the client that takes it: made for the first wait,
    # most responses never do. And when a finished one was last looked at.
    property pace : Pace?
    property looked_at : Time::Instant?
    # In the connection's queue of streams with something to send.
    property? queued = false

    # Why the stream can't be read or written any more.
    property failure : String?

    # Few streams ever wait: these are made for the first who does.
    @readable : Signal?
    @writable : Signal?

    def initialize(@id : UInt32, @receive_window : Flow::ReceiveWindow?, @send_window : Flow::SendWindow, @spare : ByteQueue::Spare? = nil)
      return unless @receive_window
      @received = ByteQueue.new
    end

    # Whether the header section left the stream open for a body. The state
    # can't tell: the body may have come, whole, before the handler asks.
    def body? : Bool
      !@receive_window.nil?
    end

    # The same to write to: most responses are sent without.
    def outgoing! : ByteQueue
      @outgoing = ByteQueue.new(@spare) if @outgoing.same?(ByteQueue::NONE)
      @outgoing
    end

    # Bytes of the response that were not sent.
    def pending : Int32
      @outgoing.size + @lent.size
    end

    # The first of them, *limit* at most. There may be more after them.
    def peek(limit : Int32) : Bytes
      @outgoing.empty? ? @lent[0, Math.min(limit, @lent.size)] : @outgoing.peek(limit)
    end

    # To be called before `wait_readable`, under the lock that was held to find
    # nothing to read: `notify_readable` needs it too, so that no change is missed.
    def expect_readable : Nil
      @readable ||= Signal.new
    end

    # The same for `wait_writable`.
    def expect_writable : Nil
      @writable ||= Signal.new
    end

    def notify_readable : Nil
      @readable.try(&.give)
    end

    def notify_writable : Nil
      @writable.try(&.give)
    end

    def wait_readable(timeout : Time::Span) : Nil
      (@readable || raise "BUG: `expect_readable` comes first").wait(timeout, "read timed out")
    end

    # Without a time limit.
    def wait_writable : Nil
      (@writable || raise "BUG: `expect_writable` comes first").wait
    end

    def wait_writable(timeout : Time::Span) : Nil
      (@writable || raise "BUG: `expect_writable` comes first").wait(timeout, "write timed out")
    end
  end
end
