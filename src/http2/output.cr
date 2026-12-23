module HTTP2
  # What there is to send next: whole frames. The data of large ones can stay
  # where the handler has it, which saves copying it.
  # :nodoc:
  class Output
    # *bytes* go after the first *position* bytes of `head`, and after the pieces
    # before.
    record Piece, position : Int32, bytes : Bytes

    # Less is copied: a client whose windows are tiny must not make many pieces.
    SMALLEST_PIECE = 4096

    # All but the pieces.
    getter head = IO::Memory.new
    getter pieces = [] of Piece
    # The size of the pieces.
    @lent = 0

    # Without *pieces*, everything is copied.
    def initialize(@takes_pieces : Bool = false)
    end

    def size : Int32
      @head.size + @lent
    end

    # Adds *bytes*. True when they have to stay as they are until this was sent.
    def add(bytes : Bytes) : Bool
      unless @takes_pieces && bytes.size >= SMALLEST_PIECE
        @head.write(bytes)
        return false
      end
      @pieces << Piece.new(@head.size, bytes)
      @lent += bytes.size
      true
    end

    def clear : Nil
      @head.clear
      @pieces.clear
      @lent = 0
    end

    # Yields what to send, in order.
    def each(& : Bytes ->) : Nil
      head = @head.to_slice
      position = 0
      @pieces.each do |piece|
        yield head[position...piece.position] if piece.position > position
        yield piece.bytes
        position = piece.position
      end
      yield head + position if head.size > position
    end
  end
end
