require "http/server/response"
require "./buffers"

module HTTP2
  class Server
    # The standard library's response, sent on a stream.
    class Response < HTTP::Server::Response
      # The standard library's response wants an `IO` to write HTTP/1.1 to.
      private class Nowhere < IO
        def read(slice : Bytes) : NoReturn
          raise IO::Error.new("not an HTTP/1.1 connection")
        end

        def write(slice : Bytes) : NoReturn
          raise IO::Error.new("not an HTTP/1.1 connection")
        end
      end

      private NOWHERE = Nowhere.new
      # Nothing uses it: `Output` below takes its place.
      private UNUSED = HTTP::Server::Response::Output.new(NOWHERE)

      # Values of `Content-Length`, made once.
      private LENGTHS = Array.new(256, &.to_s)

      # From this size on, what a handler writes at once is sent from where it is,
      # and the handler waits for that. Copying less costs less than the wait.
      SMALLEST_LOAN = Frame::DEFAULT_MAX_SIZE

      @stream_output : Output

      private LENGTH   = HTTP::Headers::Key.new("Content-Length")
      private PRIORITY = HTTP::Headers::Key.new("Priority")

      # What the client is told about the body and about the response, set with
      # its head.
      @length : String?
      @priority : String?

      # :nodoc:
      def initialize(@connection : Connection, @stream : Stream, @body : Body?, @config : Config, @buffers : Buffers)
        @io = NOWHERE
        @version = "HTTP/2.0"
        @headers = HTTP::Headers.new
        @status = :ok
        @wrote_headers = false
        # `super` would make one for each response
        @output = @original_output = UNUSED
        @stream_output = uninitialized Output
        @output = @stream_output = Output.new(self)
      end

      # A stream can't be taken over: HTTP/2 has no `Upgrade`.
      def upgrade(&block : IO ->) : Nil
        # the block must stay a captured one, as in the method this overrides
        _ = block
        raise NotImplementedError.new("HTTP/2 streams can't be upgraded")
      end

      # Forgets what was set and buffered, as long as nothing was sent.
      def reset : Nil
        raise IO::Error.new("Headers already sent") if started?
        @headers.clear
        @cookies = nil
        @status = :ok
        @status_message = nil
        @output = @stream_output
        @stream_output.reset
      end

      # :nodoc:
      def started? : Bool
        @wrote_headers
      end

      # Cuts the response short, or answers with an error if nothing was sent.
      # :nodoc:
      def abort : Nil
        if started? || closed?
          @connection.cancel(@stream, ErrorCode::INTERNAL_ERROR)
        else
          respond_with_status(:internal_server_error)
        end
      end

      protected def take_buffer : UInt8*
        @buffers.take
      end

      # Gives back the memory of a response that has ended: nothing can be
      # written to it any more.
      # :nodoc:
      def release : Nil
        @stream_output.release.try { |buffer| @buffers.give(buffer) }
      end

      # Behind all fibers that can run now. `Fiber.yield` waits for the event loop
      # as well, which is not asked while there is something to run: under load,
      # thousands of finished responses would pile up there.
      # :nodoc:
      def self.let_others_run : Nil
        Fiber.current.enqueue
        Fiber.suspend
      end

      # Sends *headers* before the response, in one with status 103 (RFC 8297):
      # `Link` fields, for what the client can load while the handler works.
      # It may be done several times, until the response begins.
      def early_hints(headers : HTTP::Headers) : Nil
        raise IO::Error.new("Headers already sent") if started? || closed?
        @connection.respond(@stream, Message::ResponseFields.new(HTTP::Status::EARLY_HINTS, headers), end_stream: false)
      end

      private def wait_for_client : Nil
        pace = @stream.pace ||= @config.pace
        pace.moved(@connection.progress(@stream))
        begin
          pace.wait { |left| @stream.wait_writable(left) }
        rescue ex : IO::TimeoutError
          # it may have waited for its turn
          pace.moved(@connection.progress(@stream))
          raise ex if pace.over?
        end
      end

      # HEAD, 204 and 304 have none, whatever the handler writes.
      protected def body? : Bool
        !(@stream.request.method == "HEAD" || status.no_content? || status.not_modified? || status.informational?)
      end

      # :nodoc:
      def write_headers : Nil
        send_headers(end_stream: false)
      end

      protected def send_headers(end_stream : Bool) : Nil
        look
        @connection.respond(@stream, head, end_stream, @priority)
      end

      # All there is of a response in one go, or only the head. Returns whether
      # the *body* was sent too. `say_length` comes before it.
      protected def send_whole?(body : Bytes) : Bool
        @connection.respond(@stream, head, body, @priority)
      end

      # Finds the two in one pass, which costs less than to look up one.
      private def look : Nil
        @length = @priority = nil
        headers.@hash.each_key do |key|
          case key.name.bytesize
          when 14 then @length = headers["Content-Length"] if key == LENGTH
          when  8 then @priority = headers["Priority"] if key == PRIORITY
          end
        end
      end

      private def head : Message::ResponseFields
        raise IO::Error.new("#{status.code} is not a final status") if status.informational?
        cookies.add_response_headers(headers) if has_cookies?
        @body.try(&.answered)
        @wrote_headers = true
        Message::ResponseFields.new(status, headers)
      end

      # Says how long the body is, if the handler did not. Whether *size* is right.
      protected def say_length(size : Int32) : Bool
        look
        if length = @length
          return length == size.to_s
        end
        headers.@hash[LENGTH] = @length = LENGTHS[size]? || size.to_s
        true
      end

      # Whether it said that there is no body.
      protected def empty? : Bool
        @length == "0"
      end

      # After it, the body has *size* bytes.
      protected def send_data(slice : Bytes, size : Int64) : Nil
        return if slice.size >= SMALLEST_LOAN && lend(slice, last: @length == size.to_s)
        until slice.empty?
          count = @connection.write(@stream, slice)
          slice += count
          wait_for_client if count == 0
        end
      end

      # Does not return, nor raise, while *slice* may still be read: the handler may
      # use its memory for another client next.
      private def lend(slice : Bytes, last : Bool) : Bool
        return false unless @connection.lend(@stream, slice, last)
        Response.let_others_run
        # to take turns costs less than to wait with a time limit
        while @connection.gathering?
          Response.let_others_run
        end
        begin
          until @connection.returned?(@stream)
            wait_for_client
          end
        rescue ex : IO::TimeoutError
          @connection.cancel(@stream, ErrorCode::CANCEL)
          wait_for_return
          raise ex
        end
        true
      end

      # What is being written now ends within the time limits for that.
      private def wait_for_return : Nil
        until @connection.returned?(@stream)
          @stream.wait_writable
        end
      rescue IO::Error
        # it was returned, and not sent
      end

      # The *size* of the body has to be what a handler said, if it did.
      protected def send_end(size : Int64) : Nil
        # it went with the last of the body
        return if @stream.ending?
        if body? && (expected = @length) && expected != size.to_s
          # the client must not take it for a whole response
          @connection.cancel(@stream, ErrorCode::INTERNAL_ERROR)
          raise IO::Error.new("response of #{size} bytes with a content-length of #{expected}")
        end
        @connection.finish(@stream)
      end

      # :nodoc:
      class Output < IO
        include IO::Buffered

        getter? closed = false
        # Bytes of the body sent.
        @size = 0_i64

        def initialize(@response : Response)
        end

        def reset : Nil
          @out_count = 0
        end

        def close : Nil
          return if closed?
          begin
            @response.started? ? super : close_unstarted
          rescue ex : IO::Error
            raise HTTP::Server::ClientError.new("Error while ending the response", ex)
          ensure
            @closed = true
          end
        end

        # Returns the buffer, if one was used.
        def release : UInt8*?
          @closed = true
          @out_count = 0
          buffer, @out_buffer = @out_buffer, Pointer(UInt8).null
          buffer unless buffer.null?
        end

        private def out_buffer
          @out_buffer ||= @response.take_buffer
        end

        # The whole response is here: its length is known.
        private def close_unstarted : Nil
          status = @response.status
          right = !(status.no_content? || status.not_modified?) && @response.say_length(@out_count)
          @out_count = 0 unless @response.body?

          if @out_count > 0
            return if right && @response.send_whole?(Slice.new(out_buffer, @out_count))
            flush
            @response.send_end(@size)
          elsif !@response.body? || @response.empty?
            @response.send_headers(end_stream: true)
          else
            # the handler gave the length of a body it did not write
            @response.send_end(0)
          end
        end

        private def unbuffered_read(slice : Bytes) : NoReturn
          raise IO::Error.new("Can't read from HTTP2::Server::Response")
        end

        private def unbuffered_write(slice : Bytes) : Nil
          return if slice.empty?
          @response.send_headers(end_stream: false) unless @response.started?
          return unless @response.body?
          @response.send_data(slice, @size + slice.size)
          @size += slice.size
        rescue ex : IO::Error
          @closed = true
          raise HTTP::Server::ClientError.new("Error while writing data to the client", ex)
        end

        # What was written is sent as soon as the client allows it.
        private def unbuffered_flush : Nil
        end

        private def unbuffered_rewind : Nil
          raise IO::Error.new("Can't rewind HTTP2::Server::Response")
        end

        private def unbuffered_close : Nil
          @response.send_end(@size)
        end
      end
    end
  end
end
