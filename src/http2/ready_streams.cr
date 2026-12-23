require "./stream"

module HTTP2
  # The streams that have something to send, in the order of their priorities:
  # the most urgent first, and among those as urgent, the ones that share the
  # connection take turns with the ones sent whole.
  # :nodoc:
  class ReadyStreams
    private QUEUES = Priority::LEVELS * 2

    # Two for each urgency: those that share, then those sent whole.
    # Most connections need one or two of them.
    @queues = StaticArray(Deque(Stream)?, QUEUES).new(nil)
    # A bit for each queue that has something, the first one lowest.
    @filled = 0_u32
    # Which of the two comes next.
    @whole_next = true

    def empty? : Bool
      @filled == 0
    end

    def push(stream : Stream, first : Bool = false) : Nil
      index = index(stream)
      queue = @queues[index] ||= Deque(Stream).new
      first ? queue.unshift(stream) : queue.push(stream)
      @filled |= 1_u32 << index
    end

    def delete(stream : Stream) : Nil
      index = index(stream)
      return unless queue = @queues[index]
      queue.delete(stream)
      update(index, queue)
    end

    # Yields the queues in their order, until the block says that it took a
    # stream. False when it took none.
    def take(& : Deque(Stream) -> Bool) : Bool
      left = @filled
      while left != 0
        index = left.trailing_zeros_count.to_i
        # when both have something
        index += 1 if index.even? && @whole_next && left.bit(index + 1) == 1

        queue = @queues.unsafe_fetch(index).not_nil!
        taken = yield queue
        update(index, queue)
        if taken
          @whole_next = index.even?
          return true
        end
        left &= ~(1_u32 << index)
      end
      false
    end

    private def index(stream : Stream) : Int32
      stream.priority.urgency * 2 + (stream.priority.whole? ? 1 : 0)
    end

    private def update(index : Int32, queue : Deque(Stream)) : Nil
      queue.empty? ? (@filled &= ~(1_u32 << index)) : (@filled |= 1_u32 << index)
    end
  end
end
