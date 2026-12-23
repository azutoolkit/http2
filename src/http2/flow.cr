module HTTP2
  # Flow control windows (RFC 9113, section 5.2 and 6.9).
  module Flow
    DEFAULT_WINDOW =        65_535
    MAX_WINDOW     = 2_147_483_647

    # What the peer lets this endpoint send. Negative after the peer lowered
    # its initial window size below what was sent already.
    class SendWindow
      getter available : Int64

      def initialize(@available : Int64 = DEFAULT_WINDOW.to_i64)
      end

      # Adds *amount*, which may be negative. False when the window would be
      # larger than the protocol allows.
      def grow(amount : Int) : Bool
        return false if @available + amount > MAX_WINDOW
        @available += amount
        true
      end

      def spend(size : Int32) : Nil
        @available -= size
      end
    end

    # What this endpoint lets the peer send: what the peer may still send, and
    # what was received and dealt with since the peer was last told. The peer
    # is told once that makes a quarter of the window: from far away, the other
    # three can be on their way meanwhile.
    class ReceiveWindow
      # What the peer may still send.
      getter available : Int64
      getter size : Int32

      def initialize(@size : Int32)
        @available = @size.to_i64
        @reclaimed = 0
      end

      # Counts data received. False when the peer had no right to send it.
      def receive(size : Int32) : Bool
        return false if size > @available
        @available -= size
        true
      end

      # Counts data dealt with. Returns the increment to send to the peer, or 0.
      # It doubles the window as well, while that is under what the block says.
      def reclaim(size : Int32, & : -> Int32) : Int32
        @reclaimed += size
        return 0 if @reclaimed == 0 || @reclaimed < @size // 4
        increment = @reclaimed
        if (limit = yield) > @size
          wider = Math.min(@size.to_i64 * 2, limit).to_i
          increment += wider - @size
          @size = wider
        end
        @reclaimed = 0
        @available += increment
        increment
      end

      # The peer took a new window size.
      def resize(size : Int32) : Nil
        @available += size - @size
        @size = size
      end
    end
  end
end
