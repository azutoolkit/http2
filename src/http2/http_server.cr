# HTTP/2 in the standard library's server: clients that ask for it during the
# TLS handshake get it, the others get HTTP/1.1, on the same port and with the
# same handlers.
class HTTP::Server
  # The threads that serve connections, over HTTP/1.1 as well: each connection
  # stays on one. With 1, they are served where the server listens. With more,
  # handlers of several connections run at the same time. Set it before the server
  # listens. Two help; more do not where responses are small, as all threads share
  # one garbage collector: several processes with `reuse_port` use all cores.
  getter threads : Int32 = 1
  @lanes : Array(HTTP2::Server::Lane)?

  def threads=(@threads : Int32) : Int32
    raise ArgumentError.new("a server needs a thread") if threads < 1
    raise ArgumentError.new("this program was built without threads") if threads > 1 && !HTTP2::Server::Lane::POSSIBLE
    threads
  end

  # What HTTP/2 clients are allowed. Set it before the server listens.
  property http2 : HTTP2::Server::Config = HTTP2::Server::Config.new

  # Whether clients may speak HTTP/2 without TLS, by starting with its
  # connection preface. Meant for a server behind a proxy.
  property? http2_cleartext : Bool = false

  # The part of this server that speaks HTTP/2.
  getter http2_server : HTTP2::Server { HTTP2::Server.new(@processor.@handler, http2) }

  def bind_tls(host : String, port : Int32, context : OpenSSL::SSL::Context::Server, reuse_port : Bool = false) : Socket::IPAddress
    context.alpn_protocol = "h2"
    previous_def
  end

  def listen : Nil
    # not for the first connections to make, which may come on several threads
    http2_server
    @lanes = threads > 1 ? HTTP2::Server::Lane.first(threads) : nil
    previous_def
  end

  protected def dispatch(io)
    if lanes = @lanes
      HTTP2::Server::Lane.run(lanes) { begin_client(io) }
    else
      spawn { begin_client(io) }
    end
  end

  # Takes no more connections. HTTP/2 clients are told, and served for
  # `HTTP2::Server::Config#drain_timeout` at most; `HTTP2::Server#shutdown`
  # waits for that.
  def close : Nil
    previous_def
    if server = @http2_server
      spawn server.shutdown
    end
  end

  private def begin_client(io : IO) : Nil
    HTTP2::Server::Memory.clear_stack
    handle_client(io)
  end

  # Not inlined: its frame has to be on the stack that was cleared.
  @[NoInline]
  private def handle_client(io : IO)
    io.sync = false if io.is_a?(IO::Buffered)
    if io.is_a?(OpenSSL::SSL::Socket::Server)
      # the socket's 32 KB are for HTTP/1: HTTP/2 brings its own memory
      socket = io.@bio.to_reference.io.as?(Socket)
      begin
        socket.try &.read_buffering = false
        within_handshake_timeout(io) { io.accept }
      rescue ex
        Log.debug(exception: ex) { "Error during SSL handshake" }
        return
      end
      return serve_http2(io) if io.alpn_protocol == "h2"
      socket.try &.read_buffering = true
    elsif http2_cleartext? && http2_preface?(io)
      return serve_http2(io)
    end
    serve_http1(io)
  ensure
    begin
      io.close
    rescue IO::Error | OpenSSL::SSL::Error
    end
  end

  # A client may take its time for each byte: only a clock of its own bounds the
  # whole handshake.
  private def within_handshake_timeout(io : OpenSSL::SSL::Socket::Server, &) : Nil
    done = Channel(Nil).new
    spawn do
      select
      when done.receive?
      when timeout(http2.handshake_timeout)
        HTTP2::Server::Transport.new(io).abort unless done.closed?
      end
    end
    yield
  ensure
    done.try(&.close)
  end

  # Not inlined, like the next: it needs 32 KB on the stack, which an HTTP/2
  # connection would hold too.
  @[NoInline]
  private def serve_http1(io : IO) : Nil
    @processor.process(io)
  end

  # No HTTP/1 request begins like this: the method PRI is reserved.
  private def http2_preface?(io : IO) : Bool
    first = uninitialized UInt8[4]
    bytes = io.is_a?(Socket) ? HTTP2::Server::Transport.peek(io, first.to_slice) : io.peek
    return false unless bytes && bytes.size >= 4
    HTTP2::PREFACE.to_slice[0, 4] == bytes[0, 4]
  rescue IO::Error
    false
  end

  private def serve_http2(io : IO) : Nil
    http2_server.serve(io)
  end
end
