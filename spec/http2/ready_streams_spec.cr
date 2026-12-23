require "../spec_helper"
require "../../src/http2/ready_streams"

private def stream(id : Int32, priority : HTTP2::Priority) : HTTP2::Stream
  stream = HTTP2::Stream.new(id.to_u32, nil, HTTP2::Flow::SendWindow.new)
  stream.priority = priority
  stream
end

describe HTTP2::ReadyStreams do
  it "gives the most urgent, and lets those sent whole take turns with those that share" do
    ready = HTTP2::ReadyStreams.new
    ready.empty?.should be_true
    { {5, true}, {2, true}, {2, false}, {2, true}, {2, false}, {0, false}, {7, false} }.each_with_index do |(urgency, share), i|
      ready.push(stream(i, HTTP2::Priority.new(urgency, share)))
    end
    order = [] of UInt32
    while ready.take { |queue| order << queue.shift.id; true }
    end
    order.should eq([5, 1, 2, 3, 4, 0, 6])
    ready.empty?.should be_true
  end

  it "goes on to the next queue when nothing in one can be sent" do
    ready = HTTP2::ReadyStreams.new
    random = Random.new(3)
    streams = Array.new(30) { |i| stream(i, HTTP2::Priority.new(random.rand(8), random.next_bool)) }
    streams.each { |stream| ready.push(stream) }
    streams.sample(10, random).each do |stream|
      ready.delete(stream)
      streams.delete(stream)
    end

    seen = [] of HTTP2::Stream
    ready.take { |queue| seen.concat(queue); false }.should be_false
    seen.map(&.priority.urgency).should eq(streams.map(&.priority.urgency).sort!)
    seen.to_set.should eq(streams.to_set)
    streams.each { |stream| ready.delete(stream) }
    ready.take { true }.should be_false
  end
end
