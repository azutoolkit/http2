# HTTP/2 in the standard library's server: clients that ask for it during the
# TLS handshake get it, the others get HTTP/1.1, on the same port and with the
# same handlers.
class HTTP::Server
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

  # Takes no more connections. HTTP/2 clients are told, and served for
  # `HTTP2::Server::Config#drain_timeout` at most; `HTTP2::Server#shutdown`
  # waits for that.
  def close : Nil
    previous_def
    if server = @http2_server
      spawn server.shutdown
    end
  end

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
