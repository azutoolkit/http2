require "../spec_helper"
require "../../src/http2/server"

# Always has one more byte: no read of it ever waits, so none times out.
private class Drip < IO
  def read(slice : Bytes) : Int32
    slice[0] = 1_u8
    1
  end

  def write(slice : Bytes) : Nil
  end
end

describe HTTP2::Server::Transport do
  it "reads until the deadline, though no read has to wait" do
    transport = HTTP2::Server::Transport.new(Drip.new)
    transport.read(Bytes.new(10), Time.instant + 10.seconds).should be_true
    expect_raises(IO::TimeoutError) { transport.read(Bytes.new(10), Time.instant - 1.second) }
  end
end
