module HTTP2
  # Tells the one fiber that waits for it that something changed. It is kept
  # until then, and no more than once. What changed is to be looked at after the
  # wait, under a lock that was held during the change.
  # :nodoc:
  class Signal
    @channel = Channel(Nil).new(1)
    # Whether it was given and not taken yet.
    @given = Atomic(Bool).new(false)

    # Never waits: the channel is empty when it was not given.
    def give : Nil
      @channel.send(nil) unless @given.swap(true)
    end

    # Whether what it was given for is still to be looked at.
    def given? : Bool
      @given.get
    end

    def wait : Nil
      @channel.receive
      @given.set(false)
    end

    # Raises `IO::TimeoutError` with *message* when it takes too long.
    def wait(timeout : Time::Span, message : String) : Nil
      raise IO::TimeoutError.new(message) unless wait?(timeout)
    end

    # False when it takes too long.
    def wait?(timeout : Time::Span) : Bool
      select
      when @channel.receive
        @given.set(false)
        true
      when timeout(timeout)
        false
      end
    end
  end
end
