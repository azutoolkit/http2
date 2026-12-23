require "http/server/context"
require "log"
require "./body"
require "./input"
require "./request"
require "./response"
require "./stats"
require "./transport"

module HTTP2
  class Server
    # Serves one connection: a fiber reads, a fiber writes while there may be
    # something to send, and requests share others: as many as there are handlers
    # that block, and one more.
    # :nodoc:
    class Session
      # About how much is written to the socket at once.
      OUTPUT_SIZE = 65_536
      # How long the client may be quiet before the memory that only makes it
      # faster is given up.
      QUIET_TIME = 1.second
      # How long handlers are called one after the other before other connections
      # have their turn.
      TURN = 1.millisecond
      # How many of them may begin before the first response is sent.
      GATHERED = 8
      # How much of request bodies comes before the handlers get to read it.
      BODY_TURN = 65_536
      # How long the client gets to answer that it knows this server is leaving.
      NOTICE_TIMEOUT = 1.second

      @transport : Transport
      @remote_address : Socket::Address?
      @local_address : Socket::Address?
      # Requests no handler was called for yet.
      @waiting = Deque(Stream).new
      # Fibers that call handlers, and whether one of them is yet to begin.
      @running = 0
      @coming = false
      # Since when this connection lets nobody else run, if more requests wait, and
      # whether it has to now.
      @turn_began : Time::Instant?
      @turn_over = false
      # Whether it was given up, and nothing came since.
      @resting = false
      # How much of request bodies came since the handlers had their turn.
      @body_size = 0
      # Why the connection ended: the first reason there was.
      @ending : Ending?
      @written = Channel(Nil).new
      @done = Channel(Nil).new

      def initialize(io : IO, @handler : HTTP::Handler | HTTP::Handler::HandlerProc, @config : Config, @counters : Counters = Counters.new)
        @transport = Transport.new(io)
        @input = Input.new(@transport)
        begin
          @remote_address = io.remote_address if io.responds_to?(:remote_address)
          @local_address = io.local_address if io.responds_to?(:local_address)
        rescue Socket::Error
          # the client has left already: reading will tell
        end
        @connection = Connection.new(@config)
        @buffers = Buffers.new
        @mutex = HTTP2.lock
        @started = Time.instant
      end

      # Returns when the connection has ended. The socket is still open. Not
      # inlined: see `Memory.clear_stack`.
      @[NoInline]
      def run : Nil
        @counters.connection
        @transport.take_over
        @transport.write_timeout = @config.write_timeout
        @transport.write_rate = @config.min_transfer_rate
        @connection.start
        spawn write
        begin
          read
          ends(:client_left)
          serve_the_rest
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

      # The client sends nothing more. It may still read, as TCP ends each direction
      # by itself, and gets the answers to all it asked for. One that is gone looks
      # just the same until something is sent to it.
      private def serve_the_rest : Nil
        @connection.receive_end
        until @connection.wait_until_finished(@config.stall_timeout)
          @connection.probe
        end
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

        return if !read_preface || @connection.finished?
        while wait_for_frame && read_frame
          return unless @connection.wait_for_room
        end
      end

      @[NoInline]
      private def read_preface : Bool
        return false unless @input.fetch(PREFACE.bytesize) { @started + @config.handshake_timeout }
        return true if @input.take(PREFACE.bytesize) == PREFACE.to_slice
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "invalid connection preface")
      end

      # False when the client is gone. Not inlined: what is on the stack during
      # the wait for the next frame, such as this one, keeps memory in use.
      @[NoInline]
      private def read_frame : Bool
        deadline = nil
        return false unless @input.fetch(Frame::HEADER_SIZE) { deadline ||= Time.instant + @config.read_timeout }
        header = Frame::Header.parse(@input.take(Frame::HEADER_SIZE))
        @connection.check(header)
        return false unless @input.fetch(header.length) { deadline ||= Time.instant + @config.read_timeout }

        if stream = @connection.receive(header, @input.take(header.length))
          dispatch(stream)
        end
        let_handlers_read(header.length) if header.type == Frame::Type::DATA
        true
      end

      # As long as there is more to read, this fiber does not wait, and on its thread
      # no handler runs: a body would pile up, as much of it as the windows allow, in
      # memory that has to grow for it.
      private def let_handlers_read(size : Int32) : Nil
        @body_size += size
        return if @body_size < BODY_TURN
        @body_size = 0
        Response.let_others_run
      end

      # Waits for the first byte of a frame. False when the connection should end.
      private def wait_for_frame : Bool
        return true unless @input.empty?
        block_deadline = Time.instant + @config.read_timeout if @connection.in_header_block?
        loop do
          idle_since = @connection.idle_since
          deadline = block_deadline
          deadline ||= @started + @config.handshake_timeout unless @connection.ready?
          deadline ||= idle_since + @config.idle_timeout if idle_since
          deadline ||= Time.instant + @config.stall_timeout
          rest_at = Time.instant + QUIET_TIME unless @resting
          begin
            read = @input.fetch(1) { rest_at ? Math.min(rest_at, deadline) : deadline }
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
              # it won't read what its handlers have to say
              @connection.close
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
        @input.rest
        @transport.rest_reading
        @connection.rest
        Memory.clear_stack
        Memory.trim_stack
      end

      # --------------------------------------------------------- writing

      private def write : Nil
        output = Output.new(@transport.takes_pieces?)
        loop do
          let_requests_begin
          closed = @connection.take(output, OUTPUT_SIZE)
          if output.size > 0
            send(output)
            @connection.give_up_slow if @connection.slow_ones_due?
          elsif closed
            return @written.close
          elsif left = @connection.give_up_slow
            # until then nobody else watches the client
            @connection.output.wait?(left)
          else
            if @resting
              output = Output.new(@transport.takes_pieces?)
              @transport.rest_writing
              # an idle connection has no fiber for this
              return if @connection.leave_output { spawn write }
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
      end

      # What several handlers write goes out together. One after the other, fibers
      # begin with the requests that came: those that are next go first.
      private def let_requests_begin : Nil
        GATHERED.times do
          # without the lock: nothing depends on it
          break unless @coming && !@turn_over
          @connection.gathering = true
          Response.let_others_run
        end
        @connection.gathering = false
      end

      private def send(output : Output) : Nil
        @transport.write(output)
        output.clear
      ensure
        # also what can't be sent
        @connection.give_back
      end

      # Nothing can be sent any more: ends the fibers that wait for it.
      private def give_up : Nil
        @connection.close
        @transport.abort
        @written.close
      end

      # -------------------------------------------------------- handling

      private def dispatch(stream : Stream) : Nil
        @counters.request
        help = @mutex.synchronize do
          # those cancelled while they waited will never run
          @waiting.reject! { |waiting| !@connection.open?(waiting) } if @waiting.size >= @config.max_concurrent_streams
          @waiting.push(stream)
          needs_fiber?
        end
        start_fiber if help
      end

      private def start_fiber : Nil
        spawn { handle_waiting }
      end

      # Whether to start another fiber for the requests that wait: the next one is
      # on its way before a handler runs, which may block. Called with the lock held.
      private def needs_fiber? : Bool
        return false if @coming || @waiting.empty? || @running >= @config.max_concurrent_streams
        @coming = true
        @running += 1
        true
      end

      # Handles one request after the other, as long as there are any and it is
      # this connection's turn.
      private def handle_waiting : Nil
        # As long as fibers can run, nobody asks the event loop what came for other
        # connections. This does, and no other fiber starts meanwhile.
        Fiber.yield if @mutex.synchronize { @turn_over }
        @mutex.synchronize do
          @coming = @turn_over = false
          # that this one runs means that others could
          @turn_began = nil
        end
        while stream = next_waiting
          handle(stream)
        end
      rescue ex
        # a fault of the log, or of this server: others go on
        leave
        raise ex
      end

      private def next_waiting : Stream?
        help = false
        stream = @mutex.synchronize do
          @turn_over ||= turn_over?
          until @turn_over
            waiting = @waiting.shift?
            break if waiting.nil? || @connection.open?(waiting)
          end
          help = needs_fiber? if waiting
          waiting
        end
        start_fiber if help
        leave unless stream
        stream
      end

      private def turn_over? : Bool
        if @waiting.size < 2
          @turn_began = nil
          return false
        end
        now = Time.instant
        now - (@turn_began ||= now) > TURN
      end

      # Leaves what waits to another fiber.
      private def leave : Nil
        help = @mutex.synchronize do
          @running -= 1
          needs_fiber?
        end
        start_fiber if help
      end

      private def handle(stream : Stream) : Nil
        head = stream.request
        if stream.body?
          expects_continue = head.headers["Expect"]?.try(&.compare("100-continue", case_insensitive: true)) == 0
          body = Body.new(@connection, stream, @config.pace, expects_continue)
        end
        request = Request.new(head, body, @remote_address, @local_address)
        response = Response.new(@connection, stream, body, @config, @buffers)
        context = HTTP::Server::Context.new(request, response, remote_address: @remote_address, local_address: @local_address)
        Log.with_context { call(context, response, stream) }
      rescue ex : IO::Error
        Log.debug(exception: ex) { "HTTP/2 response not sent" }
        @connection.cancel(stream, ErrorCode::CANCEL)
      rescue ex
        Log.error(exception: ex) { "Unhandled exception" }
        @connection.cancel(stream, ErrorCode::INTERNAL_ERROR)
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
