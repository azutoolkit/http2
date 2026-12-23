require "../spec_helper"
require "../../src/http2/signal"

describe HTTP2::Signal do
  it "is kept until someone waits, once" do
    signal = HTTP2::Signal.new
    3.times { signal.give }
    signal.wait
    expect_raises(IO::TimeoutError, "nobody came") { signal.wait(1.millisecond, "nobody came") }
    signal.give
    signal.wait(1.second, "nobody came")
  end

  it "loses none between threads" do
    threads = Fiber::ExecutionContext::Parallel.new("signal", 4)
    signal, mutex, count, seen = HTTP2::Signal.new, Mutex.new, 0, 0
    4.times do
      threads.spawn do
        5000.times do
          mutex.synchronize { count += 1 }
          signal.give
        end
      end
    end
    done = Channel(Nil).new
    threads.spawn do
      while seen < 20_000
        signal.wait
        seen = mutex.synchronize { count }
      end
      done.send(nil)
    end
    select
    when done.receive
    when timeout(10.seconds)
      fail "stopped at #{seen} of #{count}"
    end
  end
end
