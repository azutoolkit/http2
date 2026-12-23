require "http/server/context"
require "log"
require "../pace"
require "./body"
require "./request"
require "./response"
require "./stats"
require "./transport"

module HTTP2
  class Server
    # Serves one connection: a fiber reads, a fiber writes, and each request
    # has a fiber of its own.
    # :nodoc:
    class Session
      # About how much is written to the socket at once.
      OUTPUT_SIZE = 65_536
      # How long the client may be quiet before the memory that only makes it
      # faster is given up.
      QUIET_TIME = 1.second
      # How long the client gets to answer that it knows this server is leaving.
      NOTICE_TIMEOUT = 1.second

      @transport : Transport
      @remote_address : Socket::Address?
      @local_address : Socket::Address?
      # Requests that wait for a handler to return.
      @waiting = Deque(Stream).new
      @running = 0
      # Whether it was given up, and nothing came since.
      @resting = false
      # Why the connection ended: the first reason there was.
      @ending : Ending?
      @written = Channel(Nil).new
      @done = Channel(Nil).new

      def initialize(io : IO, @handler : HTTP::Handler | HTTP::Handler::HandlerProc, @config : Config, @counters : Counters = Counters.new)
        @transport = Transport.new(io)
        begin
          @remote_address = io.remote_address if io.responds_to?(:remote_address)
          @local_address = io.local_address if io.responds_to?(:local_address)
        rescue Socket::Error
          # the client has left already: reading will tell
        end
        @connection = Connection.new(@config)
        @buffers = Buffers.new
        @mutex = Mutex.new
        @started = Time.instant
      end

      # Returns when the connection has ended. The socket is still open.
      def run : Nil
        @counters.connection
        @transport.take_over
        @transport.write_timeout = @config.write_timeout
        @connection.start
        spawn write
        begin
          read
          ends(:client_left)
        rescue ex : ConnectionError
          Log.debug { "HTTP/2 connection error: #{ex.code}: #{ex.message}" }
          @counters.flood(@remote_address, ex.message) if ends(ex.code.enhance_your_calm? ? Ending::Flood : Ending::ProtocolError).flood?
          @connection.fail(ex)
        rescue ex : IO::Error | OpenSSL::Error
          Log.debug(exception: ex) { "HTTP/2 connection lost" }
          lost(ex)
        rescue ex
          Log.error(exception: ex) { "Unhandled exception while reading from an HTTP/2 connection" }
          ends(:internal_error)
          @connection.close(ErrorCode::INTERNAL_ERROR)
        end
        @connection.close
        wait_for_writer
        @transport.linger(@config.linger_timeout)
      ensure
        @counters.ended(ends(:internal_error))
        @connection.close
        @done.close
      end

      # Notes why the connection ends, unless there was a reason already, which
      # may have caused this one. Returns the first.
      private def ends(ending : Ending) : Ending
        @mutex.synchronize { @ending ||= ending }
      end

      private def lost(error : Exception) : Nil
        ends(error.is_a?(IO::TimeoutError) ? Ending::Timeout : Ending::ClientLeft)
      end

      # Once the connection has ended, a client may not take what is left of it
      # as slowly as it likes.
      private def wait_for_writer : Nil
        select
        when @written.receive?
        when timeout(@config.write_timeout)
          @transport.abort
          @written.receive?
        end
      end

      # Lets the client finish what it began, for *timeout* at most.
      def shutdown(timeout : Time::Span) : Nil
        deadline = Time.instant + timeout
        ends(:shutdown)
        @connection.prepare_to_leave
        return if ended?(within: Math.min(timeout, NOTICE_TIMEOUT))

        @connection.leave
        @transport.stop_reading if @connection.finished?
        return if ended?(within: deadline - Time.instant)

        @connection.close
        @transport.stop_reading
        return if ended?(within: @config.linger_timeout)
        @transport.abort
        @done.receive?
      end

      private def ended?(within timeout : Time::Span) : Bool
        select
        when @done.receive?
          true
        when timeout(Math.max(timeout, Time::Span.zero))
          false
        end
      end

      # --------------------------------------------------------- reading

      private def read : Nil
        if @config.require_adequate_tls? && !@transport.adequate?
          raise ConnectionError.new(ErrorCode::INADEQUATE_SECURITY, "TLS version or cipher suite")
        end

        preface = Bytes.new(PREFACE.bytesize)
        return unless @transport.read(preface, @started + @config.handshake_timeout)
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "invalid connection preface") unless preface == PREFACE.to_slice

        bytes = Bytes.new(Frame::HEADER_SIZE)
        buffer = Bytes.empty
        until @connection.finished?
          return unless wait_for_frame(bytes)
          deadline = Time.instant + @config.read_timeout
          return unless @transport.read(bytes + 1, deadline)
          header = Frame::Header.parse(bytes)
          @connection.check(header)
          buffer = Bytes.new(Math.max(header.length, 1024)) if header.length > buffer.size
          payload = buffer[0, header.length]
          return unless @transport.read(payload, deadline)

          if stream = @connection.receive(header, payload)
            dispatch(stream)
          end
          @connection.wait_for_room
        end
      end

      # Reads the first byte of a frame. False when the connection should end.
      private def wait_for_frame(bytes : Bytes) : Bool
        block_deadline = Time.instant + @config.read_timeout if @connection.in_header_block?
        loop do
          idle_since = @connection.idle_since
          deadline = block_deadline
          deadline ||= @started + @config.handshake_timeout unless @connection.ready?
          deadline ||= idle_since + @config.idle_timeout if idle_since
          deadline ||= Time.instant + @config.stall_timeout
          rest_at = Time.instant + QUIET_TIME unless @resting
          begin
            read = @transport.read(bytes[0, 1], rest_at ? Math.min(rest_at, deadline) : deadline)
            @resting = false
            return read
          rescue IO::TimeoutError
            if rest_at && rest_at < deadline
              rest
              next
            end
            too_late(ErrorCode::PROTOCOL_ERROR, "unfinished header block") if block_deadline
            too_late(ErrorCode::SETTINGS_TIMEOUT, "no SETTINGS") unless @connection.ready?
            # requests may have ended, or begun, during the wait
            next if @connection.idle_since != idle_since
            if idle_since
              ends(:idle)
              return false
            end
            # the client may just be waiting for its response, or be gone
            unless @connection.ping
              ends(:timeout)
              return false
            end
          end
        end
      end

      private def too_late(code : ErrorCode, message : String) : NoReturn
        ends(:timeout)
        raise ConnectionError.new(code, message)
      end

      private def rest : Nil
        @resting = true
        @buffers.clear
        @connection.rest
      end

      # --------------------------------------------------------- writing

      private def write : Nil
        buffer = IO::Memory.new
        loop do
          closed = @connection.closed?
          @connection.take(buffer, OUTPUT_SIZE)
          if buffer.size > 0
            @transport.write(buffer.to_slice)
            buffer.clear
          elsif closed
            break
          else
            if @resting
              buffer = IO::Memory.new
              @transport.rest
            end
            @connection.output.wait
          end
        end
      rescue ex : IO::Error | OpenSSL::Error
        Log.debug(exception: ex) { "HTTP/2 connection lost" }
        lost(ex)
        give_up
      rescue ex
        Log.error(exception: ex) { "Unhandled exception while writing to an HTTP/2 connection" }
        ends(:internal_error)
        give_up
      ensure
        @written.close
      end

      # Nothing can be sent any more: ends the fibers that wait for it.
      private def give_up : Nil
        @connection.close
        @transport.abort
      end

      # -------------------------------------------------------- handling

      private def dispatch(stream : Stream) : Nil
        @counters.request
        @mutex.synchronize do
          if @running >= @config.max_concurrent_streams
            # those cancelled while they waited will never run
            @waiting.reject! { |waiting| !@connection.open?(waiting) }
            @waiting.push(stream)
            return
          end
          @running += 1
        end
        start(stream)
      end

      private def dispatch_waiting : Nil
        stream = @mutex.synchronize do
          loop do
            waiting = @waiting.shift?
            break waiting if waiting.nil? || @connection.open?(waiting)
          end.tap { |found| @running -= 1 unless found }
        end
        start(stream) if stream
      end

      private def start(stream : Stream) : Nil
        spawn handle(stream)
      end

      private def handle(stream : Stream) : Nil
        head = stream.request
        if stream.body?
          expects_continue = head.headers["Expect"]?.try(&.compare("100-continue", case_insensitive: true)) == 0
          body = Body.new(@connection, stream, pace, expects_continue)
        end
        request = Request.new(head, body, @remote_address, @local_address)
        response = Response.new(@connection, stream, body, pace, @buffers)
        context = HTTP::Server::Context.new(request, response, remote_address: @remote_address, local_address: @local_address)
        Log.with_context { call(context, response, stream) }
        response.wait
      rescue ex : IO::Error
        Log.debug(exception: ex) { "HTTP/2 response not sent" }
        @connection.cancel(stream, ErrorCode::CANCEL)
      rescue ex
        Log.error(exception: ex) { "Unhandled exception" }
        @connection.cancel(stream, ErrorCode::INTERNAL_ERROR)
      ensure
        dispatch_waiting
      end

      private def pace : Pace
        Pace.new(@config.stall_timeout, @config.min_transfer_rate)
      end

      private def call(context : HTTP::Server::Context, response : Response, stream : Stream) : Nil
        @handler.call(context)
        response.output.close
      rescue ex : HTTP::Server::ClientError
        Log.debug(exception: ex.cause) { ex.message }
        raise IO::Error.new(ex.message, ex)
      rescue ex
        # a client that goes away is not a fault of the handler
        raise ex if ex.is_a?(IO::Error) && !@connection.open?(stream)
        Log.error(exception: ex) { "Unhandled exception on HTTP::Handler" }
        begin
          response.abort
        rescue ex : HTTP::Server::ClientError
          raise IO::Error.new(ex.message, ex)
        end
      ensure
        response.release
      end
    end
  end
end
