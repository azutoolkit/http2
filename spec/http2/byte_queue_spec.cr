require "../spec_helper"
require "../../src/http2/byte_queue"

describe HTTP2::ByteQueue do
  it "gives back what was written, whatever the sizes" do
    random = Random.new(7)
    queue = HTTP2::ByteQueue.new(HTTP2::ByteQueue::Spare.new(100_000))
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
        # large enough for memory that is used again
        queue.write(Bytes.new(20_000)) if random.next_bool
        queue.clear
        expected.clear
      end
      queue.size.should eq(expected.size)
    end
  end

  it "keeps its memory while it is in use, and no more than wanted after" do
    queue = HTTP2::ByteQueue.new
    queue.write(Bytes.new(1000))
    queue.trim
    queue.capacity.should eq(1024)
    queue.skip(1000)
    queue.trim(1024)
    queue.capacity.should eq(1024)
    queue.trim(1023)
    queue.capacity.should eq(0)
    queue.write(Bytes[1, 2])
    queue.peek(2).should eq(Bytes[1, 2])
  end

  it "leaves its memory to the next one of the same size, up to a limit" do
    spare = HTTP2::ByteQueue::Spare.new(100_000)
    fill = ->(size : Int32) do
      queue = HTTP2::ByteQueue.new(spare)
      queue.write(Bytes.new(size))
      queue
    end
    first, second = fill.call(65_536), fill.call(60_000)
    memory = [first, second].map(&.peek(1).to_unsafe)
    [first, second].each(&.clear)
    # there was no room for the second
    third, fourth = fill.call(65_536), fill.call(65_536)
    third.peek(1).to_unsafe.should eq(memory[0])
    memory.should_not contain(fourth.peek(1).to_unsafe)
    # too small for what was kept, and what is small is not kept
    third.clear
    fill.call(20_000).peek(1).to_unsafe.should_not eq(memory[0])
    spare.take(65_536).should_not be_nil
    spare.take(65_536).should be_nil
    fill.call(100).clear
    spare.take(128).should be_nil
    third.write(Bytes.new(65_536))
    third.clear
    spare.clear
    spare.take(65_536).should be_nil
  end

  it "shows something when there is something" do
    queue = HTTP2::ByteQueue.new
    queue.write(Bytes.new(16, 1_u8))
    queue.skip(14)
    # goes on at the beginning
    queue.write(Bytes.new(8, 2_u8))
    queue.peek(100).should eq(Bytes[1, 1])
    queue.skip(2)
    queue.peek(100).should eq(Bytes.new(8, 2_u8))
  end
end
