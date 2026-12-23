module HTTP2
  class Server
    # A thread's worth of connections: all fibers of a connection run in the
    # lane it was given to, one at a time, whatever the other lanes do.
    #
    # The alternative, one context with several threads, hardly uses the second as
    # of Crystal 1.22: its threads mostly take turns.
    # :nodoc:
    class Lane
      # An execution context is never given back, so all servers of the process
      # share the same ones, also those started later.
      @@all = [] of Lane
      @@mutex = Mutex.new

      def self.first(count : Int32) : Array(Lane)
        @@mutex.synchronize do
          (@@all.size...count).each { |index| @@all << Lane.new("http-#{index}") }
          @@all.first(count)
        end
      end

      # Runs the block in the lane of *lanes* with the least to do.
      def self.run(lanes : Array(Lane), &block : ->) : Nil
        lanes.min_by(&.connections).run(&block)
      end

      @connections = Atomic(Int32).new(0)

      {% if flag?(:execution_context) || !(flag?(:without_mt) || flag?(:preview_mt)) %}
        # Whether the program was built with threads for it: not with
        # `-Dwithout_mt`, nor with the older `-Dpreview_mt`.
        POSSIBLE = true

        def initialize(name : String)
          @context = Fiber::ExecutionContext::Concurrent.new(name)
        end

        private def start(&block : ->) : Nil
          @context.spawn(&block)
        end
      {% else %}
        POSSIBLE = false

        def initialize(name : String)
        end

        private def start(&block : ->) : Nil
          ::spawn(&block)
        end
      {% end %}

      # Connections open now.
      def connections : Int32
        @connections.get(:relaxed)
      end

      def run(&block : ->) : Nil
        # counted here, not in the fiber: the next connection may come before it runs
        @connections.add(1, :relaxed)
        start do
          block.call
        ensure
          @connections.sub(1, :relaxed)
        end
      end
    end
  end
end
