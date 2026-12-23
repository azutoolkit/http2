module HTTP2
  class Server
    # Why a connection ended.
    enum Ending
      # The client closed it, or was gone.
      ClientLeft
      # This server is leaving: see `Server#shutdown`.
      Shutdown
      # No request came for `Config#idle_timeout`.
      Idle
      # The client did not send or take what it had to in time.
      Timeout
      # The client broke the rules of HTTP/2.
      ProtocolError
      # The client sent more than `Config` allows of what costs it nothing.
      Flood
      # A bug in this server, which is in the log.
      InternalError
    end

    # What a server did since it was made: see `Server#stats`.
    #
    # *open* connections are served now, out of all *connections* so far. *ended*
    # has the others by reason, those that did not occur included.
    record Stats, open : Int32, connections : Int64, requests : Int64, ended : Hash(Ending, Int64)

    # :nodoc:
    class Counters
      # How often floods are logged: whoever causes them must not fill the log.
      FLOOD_LOG_INTERVAL = 10.seconds

      @connections = Atomic(Int64).new(0)
      @requests = Atomic(Int64).new(0)
      @ended = Hash(Ending, Int64).new
      @flood_logged : Time::Instant?
      @floods_unlogged = 0

      def initialize
        @mutex = Mutex.new
        Ending.each { |ending| @ended[ending] = 0 }
      end

      def connection : Nil
        @connections.add(1, :relaxed)
      end

      def request : Nil
        @requests.add(1, :relaxed)
      end

      def ended(ending : Ending) : Nil
        @mutex.synchronize { @ended[ending] += 1 }
      end

      # Logs that *client* was disconnected for a flood, if none was lately.
      def flood(client : Socket::Address?, what : String?, now : Time::Instant = Time.instant) : Nil
        unlogged = @mutex.synchronize do
          if (last = @flood_logged) && now - last < FLOOD_LOG_INTERVAL
            @floods_unlogged += 1
            return
          end
          @flood_logged = now
          @floods_unlogged.tap { @floods_unlogged = 0 }
        end
        Log.warn do
          more = " (and #{unlogged} more since the last time)" if unlogged > 0
          "Disconnected #{client || "an HTTP/2 client"} for a flood: #{what}#{more}"
        end
      end

      def stats(open : Int32) : Stats
        ended = @mutex.synchronize { @ended.dup }
        Stats.new(open, @connections.get(:relaxed), @requests.get(:relaxed), ended)
      end
    end
  end
end
