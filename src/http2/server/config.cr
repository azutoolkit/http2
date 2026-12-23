require "../pace"

module HTTP2
  class Server
    # What a server allows its clients. The defaults are safe for a server
    # exposed to the Internet.
    class Config
      # Requests a client may have in flight on one connection. Handlers of
      # requests the client cancelled count until they return: what comes above
      # waits for them.
      property max_concurrent_streams : Int32 = 100

      # Largest header section accepted, in bytes: each field counts for its
      # name, its value and 32 bytes. A larger one is answered with 431.
      property max_header_list_size : Int32 = 16_384

      # Bytes of a request body received ahead of the handler, for one request
      # and for the whole connection. While its handler keeps up, one request
      # may come to use three quarters of the connection's.
      property stream_window_size : Int32 = 262_144
      property connection_window_size : Int32 = 1_048_576

      # Bytes of a response a handler may write ahead of the client. Writes wait
      # once there are more, and those of 16 KiB or more always do.
      property send_buffer_size : Int32 = 65_536

      # What `connection_window_size` may grow to for an upload from far away,
      # which gets no more than one window through in each round trip. This much
      # is kept in memory when its handler stops reading.
      property max_connection_window_size : Int32 = 4_194_304

      # Memory all responses of a connection may use for that. Once it is used
      # up, each may still write one frame (16 KiB) ahead.
      property connection_send_buffer_size : Int32 = 524_288

      # Time for the client's preface and its first SETTINGS frame. In an
      # `HTTP::Server`, also for the TLS handshake, whatever comes after it.
      property handshake_timeout : Time::Span = 10.seconds

      # Time for the rest of a frame, or of a header section, that has begun.
      property read_timeout : Time::Span = 30.seconds

      # Time one write to the socket may take, and all that is left to send once
      # the connection has ended. A large write may take longer, as long as the
      # client keeps to `min_transfer_rate`.
      property write_timeout : Time::Span = 30.seconds

      # Time a handler waits for the client: for more of a request body, or for
      # room to send more of the response. Also how long the connection may be
      # silent with requests in flight before the client is asked if it is
      # still there. One that said it sends nothing more can't answer: it is asked
      # until its requests are served or a write fails.
      property stall_timeout : Time::Span = 30.seconds

      # Bytes a second a client must send of a request body a handler waits for,
      # or take of a response, once `stall_timeout` is used up: every wait counts
      # against it, and what moves gives time back. A response that waits only
      # because others are sent first is not slow. 0: any byte is enough.
      property min_transfer_rate : Int32 = 1024

      # Time a connection may stay without a request in flight.
      property idle_timeout : Time::Span = 60.seconds

      # Time `Server#shutdown` gives the requests in flight.
      property drain_timeout : Time::Span = 30.seconds

      # Time spent reading what a client still sends after the connection was
      # ended, so that it gets to read why.
      property linger_timeout : Time::Span = 1.second

      # Requests that end in a reset, asked for by the client or caused by its
      # errors, a client may have at once, and each second after that. A request
      # served gives one back.
      property reset_burst : Int32 = 200
      property reset_rate : Int32 = 10

      # Frames that cost the server work without moving a request forward (PING,
      # SETTINGS, PRIORITY, unknown and empty ones, needless WINDOW_UPDATEs) a
      # client may send at once, and each second after that.
      property control_burst : Int32 = 1000
      property control_rate : Int32 = 33

      # Answers to such frames that may wait for a client that doesn't read.
      property max_queued_replies : Int32 = 1000

      # Whether to refuse TLS connections RFC 9113, section 9.2, calls inadequate:
      # below TLS 1.2, or with a cipher suite of its appendix A.
      property? require_adequate_tls : Bool = true

      # The patience of these limits with one client.
      protected def pace : Pace
        Pace.new(@stall_timeout, @min_transfer_rate)
      end
    end
  end
end
