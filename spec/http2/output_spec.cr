require "../spec_helper"
require "../../src/http2/server"

private alias Output = HTTP2::Output

private def filled(size : Int32, byte : Int) : Bytes
  Bytes.new(size, byte.to_u8)
end

private def sent(output : Output) : Bytes
  IO::Memory.new.tap { |io| output.each { |bytes| io.write(bytes) } }.to_slice
end

# An end that sends, whose system takes little at once, and one that reads.
private def with_pair(&) : Nil
  left, right = UNIXSocket.pair
  left.send_buffer_size = 4096
  begin
    yield left, right
  ensure
    left.close
    right.close
  end
end

describe HTTP2::Output do
  it "sends pieces between the frames they belong to" do
    output = Output.new(takes_pieces: true)
    expected = IO::Memory.new
    3.times do |i|
      output.head << "head #{i}"
      expected << "head #{i}"
      output.add(filled(5000, i)).should be_true
      expected.write(filled(5000, i))
    end
    output.size.should eq(expected.size)
    sent(output).should eq(expected.to_slice)
    output.head << "end"
    expected << "end"
    sent(output).should eq(expected.to_slice)

    output.clear
    output.size.should eq(0)
    sent(output).should be_empty
  end

  it "copies small ones, and all of them if it has to" do
    small = filled(Output::SMALLEST_PIECE - 1, 1)
    output = Output.new(takes_pieces: true)
    output.add(small).should be_false
    output.pieces.should be_empty
    output = Output.new
    output.add(filled(20_000, 1)).should be_false
    output.size.should eq(20_000)
    output.pieces.should be_empty
  end
end

describe HTTP2::Server::Transport do
  it "sends any number of pieces, though the system takes only parts of them" do
    with_pair do |left, right|
      transport = HTTP2::Server::Transport.new(left)
      transport.takes_pieces?.should be_true
      output = Output.new(takes_pieces: true)
      random = Random.new(1)
      150.times do |i|
        output.head.write(filled(random.rand(1..20), i))
        output.add(filled(random.rand(4096..9000), i))
      end
      expected = sent(output)
      done = Channel(Exception?).new
      spawn do
        transport.write(output)
        done.send(nil)
      rescue ex
        done.send(ex)
      end
      received = Bytes.new(expected.size)
      right.read_timeout = 5.seconds
      right.read_fully(received)
      done.receive.should be_nil
      received.should eq(expected)
    end
  end

  it "gives up a client that takes them too slowly, or not at all" do
    {0, 1}.each do |bytes_at_once|
      with_pair do |left, right|
        transport = HTTP2::Server::Transport.new(left)
        transport.write_timeout = 100.milliseconds
        transport.write_rate = 1_000_000
        output = Output.new(takes_pieces: true)
        output.add(filled(1_000_000, 1))
        spawn do
          buffer = Bytes.new(4096)
          while bytes_at_once > 0 && right.read(buffer) > 0
            sleep 20.milliseconds
          end
        rescue IO::Error
        end
        started = Time.instant
        expect_raises(IO::TimeoutError) { transport.write(output) }
        (Time.instant - started).should be_close(150.milliseconds, 100.milliseconds)
      end
    end
  end

  it "says when the client is gone" do
    with_pair do |left, right|
      right.close
      output = Output.new(takes_pieces: true)
      output.add(filled(10_000, 1))
      expect_raises(IO::Error) { HTTP2::Server::Transport.new(left).write(output) }
    end
  end

  it "has no pieces over TLS, where each would be a record" do
    HTTP2::Server::Transport.new(IO::Memory.new).takes_pieces?.should be_false
  end
end
