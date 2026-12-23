require "../spec_helper"
require "../../src/http2/server"

private alias Input = HTTP2::Server::Input

# Gives *step* more bytes with each read, which never waits: 0, 1, 2 and so on.
private class Drip < IO
  getter reads = [] of Int32
  @next = 0_u8

  def initialize(@step : Int32, @left : Int32 = Int32::MAX)
  end

  def read(slice : Bytes) : Int32
    count = {slice.size, @step, @left}.min
    @left -= count
    slice[0, count].map! { @next.tap { @next &+= 1 } }
    @reads << count
    count
  end

  def write(slice : Bytes) : Nil
  end
end

private def input(io : IO) : Input
  Input.new(HTTP2::Server::Transport.new(io))
end

private def soon : Time::Instant
  Time.instant + 10.seconds
end

describe HTTP2::Server::Input do
  it "gives what came in any sizes, whatever the sizes it came in" do
    random = Random.new(1)
    100.times do
      input = input(Drip.new(random.rand(1..40_000)))
      expected = 0_u8
      50.times do
        count = random.rand(4) == 0 ? random.rand(0..Input::LARGEST) : random.rand(0..100)
        input.fetch(count) { soon }.should be_true
        bytes = input.take(count)
        bytes.size.should eq(count)
        bytes.each do |byte|
          fail "#{byte} instead of #{expected}" unless byte == expected
          expected &+= 1
        end
        input.rest if random.rand(4) == 0
      end
    end
  end

  it "takes what there is with one read, and asks for no deadline when it has enough" do
    io = Drip.new(900)
    input = input(io)
    # the first few bytes come alone, before there is memory for more
    input.fetch(900) { soon }.should be_true
    113.times do
      input.take(9).size.should eq(9)
      input.fetch(0) { fail "asked" }.should be_true
    end
    io.reads.should eq([HTTP2::Server::Memory::FIRST_READ, 1024 - HTTP2::Server::Memory::FIRST_READ])
    input.size.should eq(7)
  end

  it "makes room only for clients that send much, and gives it up" do
    input = input(Drip.new(100))
    20.times { input.fetch(100) { soon }; input.take(100) }
    input.@buffer.size.should eq(Input::SMALLEST)
    input = input(Drip.new(100_000))
    10.times { input.fetch(1) { soon }; input.take(input.size) }
    input.@buffer.size.should eq(Input::LARGEST)
    input.rest
    input.@buffer.size.should eq(0)
  end

  it "keeps what it has at rest" do
    input = input(Drip.new(3))
    input.fetch(3) { soon }
    input.take(1)
    input.rest
    input.take(2).should eq(Bytes[1, 2])
  end

  it "reads until the deadline, though no read has to wait" do
    input(Drip.new(1)).fetch(10) { soon }.should be_true
    expect_raises(IO::TimeoutError) { input(Drip.new(1)).fetch(10) { Time.instant - 1.second } }
  end

  it "says when the client is gone before all of it came" do
    input(Drip.new(5, 9)).fetch(10) { soon }.should be_false
  end
end
