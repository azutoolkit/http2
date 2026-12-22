module HTTP2
  class Server
    # The body of a request.
    # :nodoc:
    class Body < IO
      def initialize(@connection : Connection, @stream : Stream, @pace : Pace, @expects_continue : Bool)
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        loop do
          if count = @connection.read(@stream, slice)
            @pace.moved(count)
            return count
          end
          continue if @expects_continue
          @pace.wait { |left| @stream.wait_readable(left) }
        end
      end

      def write(slice : Bytes) : NoReturn
        raise IO::Error.new("can't write to a request body")
      end

      # The response has begun: the client needs no other answer.
      def answered : Nil
        @expects_continue = false
      end

      # Tells a client that asked first to send the body (RFC 9110, section 10.1.1).
      private def continue : Nil
        @expects_continue = false
        @connection.respond(@stream, [{":status", "100"}], end_stream: false)
      end
    end
  end
end
