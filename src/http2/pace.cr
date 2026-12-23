module HTTP2
  # The patience left with a peer something waits for. Waiting uses it up, and
  # what the peer moves gives it back, at *rate* bytes for a second: one that is
  # silent for *patience*, or slower than *rate* for long, runs out of it.
  # :nodoc:
  class Pace
    @left : Time::Span

    # With a *rate* of 0, any byte gives it all back.
    def initialize(@patience : Time::Span, @rate : Int32)
      @left = @patience
    end

    # Yields how long to wait at most.
    def wait(& : Time::Span ->) : Nil
      raise IO::TimeoutError.new("the client is too slow") if over?
      started = Time.instant
      begin
        yield @left
      ensure
        waited(Time.instant - started)
      end
    end

    getter left

    def waited(time : Time::Span) : Nil
      @left -= time
    end

    def moved(size : Int) : Nil
      return if size == 0
      @left = @rate == 0 ? @patience : Math.min(@patience, @left + (size / @rate).seconds)
    end

    def over? : Bool
      !@left.positive?
    end
  end
end
