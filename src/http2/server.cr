require "../http2"
require "http/server"
require "./server/config"
require "./server/lane"
require "./server/session"
require "./server/stats"

module HTTP2
  # Serves HTTP/2 connections with a handler of the standard library's
  # `HTTP::Server`: see `HTTP::Server#http2` for the usual way to run one.
  #
  # ```
  # server = HTTP2::Server.new { |context| context.response.print "Hello" }
  # server.serve(socket)
  # ```
  class Server
    # :nodoc:
    Log = ::Log.for("http2.server")

    getter config : Config

    @handler : HTTP::Handler | HTTP::Handler::HandlerProc
    @sessions = Set(Session).new
    @counters = Counters.new
    @leaving = false

    def initialize(@handler : HTTP::Handler | HTTP::Handler::HandlerProc, @config : Config = Config.new)
      @mutex = Mutex.new
    end

    def self.new(config : Config = Config.new, &handler : HTTP::Handler::HandlerProc) : Server
      new(handler, config)
    end

    # Serves a client that speaks HTTP/2 on *io*, from the connection preface to
    # the end. *io* is left open.
    def serve(io : IO) : Nil
      session = Session.new(io, @handler, @config, @counters)
      leaving = @mutex.synchronize do
        @sessions << session
        @leaving
      end
      spawn session.shutdown(@config.drain_timeout) if leaving
      begin
        # what was called until here has left something there again
        Memory.clear_stack
        session.run
      ensure
        @mutex.synchronize { @sessions.delete(session) }
      end
    end

    # Connections being served.
    def connections : Int32
      @mutex.synchronize { @sessions.size }
    end

    # What this server did so far, and why connections ended: for a page or a
    # log that shows how it is doing.
    def stats : Stats
      @counters.stats(connections)
    end

    # Tells every client to send no more requests, and returns once those in
    # flight are answered or *timeout* has passed.
    def shutdown(timeout : Time::Span = @config.drain_timeout) : Nil
      sessions = @mutex.synchronize do
        @leaving = true
        @sessions.to_a
      end
      done = Channel(Nil).new(sessions.size)
      sessions.each do |session|
        spawn do
          session.shutdown(timeout)
        ensure
          done.send(nil)
        end
      end
      sessions.size.times { done.receive }
    end
  end
end

require "./http_server"
