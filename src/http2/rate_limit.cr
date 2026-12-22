module HTTP2
  # How often a peer may do something that costs this endpoint work and the
  # peer nothing: *burst* times at once, *rate* times a second after that.
  class RateLimit
    def initialize(@burst : Int32, @rate : Int32)
      @left = @burst.to_f
      @at = Time.instant
    end

    # Counts one more. False once there were too many.
    def spend? : Bool
      now = Time.instant
      add((now - @at).total_seconds * @rate)
      @at = now
      return false if @left < 1
      @left -= 1
      true
    end

    # Gives one back, for useful work the peer asked for.
    def earn : Nil
      add(1.0)
    end

    private def add(amount : Float64) : Nil
      @left = Math.min(@left + amount, @burst.to_f)
    end
  end
end
