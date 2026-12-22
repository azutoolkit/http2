require "../spec_helper"
require "../../src/http2/byte_queue"

describe HTTP2::ByteQueue do
  it "gives back what was written, whatever the sizes" do
    random = Random.new(7)
    queue = HTTP2::ByteQueue.new
    expected = Deque(UInt8).new
    5000.times do
      case random.rand(10)
      when 0..4
        bytes = random.random_bytes(random.rand(300))
        queue.write(bytes)
        bytes.each { |byte| expected.push(byte) }
      when 5..6
        slice = Bytes.new(random.rand(400))
        count = queue.read(slice)
        count.should eq(Math.min(slice.size, expected.size))
        slice[0, count].to_a.should eq(Array.new(count) { expected.shift })
      when 7..8
        bytes = queue.peek(random.rand(400))
        bytes.empty?.should be_true if queue.empty?
        bytes.to_a.should eq(Array.new(bytes.size) { expected.shift })
        queue.skip(bytes.size)
      else
        next unless random.rand(50) == 0
        queue.clear
        expected.clear
      end
      queue.size.should eq(expected.size)
    end
  end

  it "shows something when there is something" do
    queue = HTTP2::ByteQueue.new
    queue.write(Bytes.new(10, 1_u8))
    queue.skip(8)
    # goes on at the beginning
    queue.write(Bytes.new(8, 2_u8))
    queue.peek(100).should eq(Bytes[1, 1])
    queue.skip(2)
    queue.peek(100).should eq(Bytes.new(8, 2_u8))
  end
end
