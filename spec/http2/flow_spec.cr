require "../spec_helper"

describe HTTP2::Flow do
  describe HTTP2::Flow::SendWindow do
    it "refuses to grow above the maximum, and may be negative" do
      window = HTTP2::Flow::SendWindow.new(10_i64)
      window.grow(HTTP2::Flow::MAX_WINDOW - 10).should be_true
      window.grow(1).should be_false
      window.available.should eq(HTTP2::Flow::MAX_WINDOW)
      window = HTTP2::Flow::SendWindow.new(10_i64)
      window.spend(8)
      window.grow(-10).should be_true
      window.available.should eq(-8)
    end
  end

  describe HTTP2::Flow::ReceiveWindow do
    it "gives the peer what was dealt with, once it is a quarter of the window" do
      window = HTTP2::Flow::ReceiveWindow.new(100)
      window.receive(100).should be_true
      window.receive(1).should be_false
      window.reclaim(24) { 0 }.should eq(0)
      window.reclaim(1) { 0 }.should eq(25)
      window.available.should eq(25)
      window.reclaim(75) { 0 }.should eq(75)
      window.available.should eq(100)
    end

    it "doubles up to a limit" do
      window = HTTP2::Flow::ReceiveWindow.new(100)
      window.receive(100)
      window.reclaim(20) { 300 }.should eq(0)
      window.reclaim(80) { 300 }.should eq(200)
      window.receive(200)
      window.reclaim(200) { 300 }.should eq(300)
      window.receive(300)
      window.reclaim(300) { 300 }.should eq(300)
    end

    it "sends no update of zero" do
      HTTP2::Flow::ReceiveWindow.new(1).reclaim(0) { 0 }.should eq(0)
    end

    it "changes with the initial window size" do
      window = HTTP2::Flow::ReceiveWindow.new(100)
      window.receive(80)
      window.resize(50)
      window.available.should eq(-30)
      window.receive(1).should be_false
      window.reclaim(80) { 0 }.should eq(80)
      window.available.should eq(50)
    end
  end

  describe HTTP2::PeerSettings do
    it "refuses values out of range" do
      settings = HTTP2::PeerSettings.new
      { {2_u16, 2_u32, HTTP2::ErrorCode::PROTOCOL_ERROR},
       {4_u16, 0x8000_0000_u32, HTTP2::ErrorCode::FLOW_CONTROL_ERROR},
       {5_u16, 16_383_u32, HTTP2::ErrorCode::PROTOCOL_ERROR},
       {5_u16, 0x100_0000_u32, HTTP2::ErrorCode::PROTOCOL_ERROR},
      }.each do |id, value, code|
        expect_raises(HTTP2::ConnectionError) { settings.apply(id, value) }.code.should eq(code)
      end
    end

    it "takes values in range and ignores unknown settings" do
      settings = HTTP2::PeerSettings.new
      settings.apply(4_u16, 0x7fff_ffff_u32)
      settings.apply(5_u16, 0xff_ffff_u32)
      settings.apply(1_u16, 0_u32)
      settings.apply(0xffff_u16, 1_u32)
      {settings.initial_window_size, settings.max_frame_size, settings.header_table_size}.should eq({0x7fff_ffff, 0xff_ffff, 0})
    end
  end

  describe HTTP2::RateLimit do
    it "allows a burst, then a rate, and gives back" do
      limit = HTTP2::RateLimit.new(3, 100)
      3.times { limit.spend?.should be_true }
      limit.spend?.should be_false
      limit.earn
      limit.spend?.should be_true
      sleep 25.milliseconds
      limit.spend?.should be_true
      5.times { limit.earn }
      Array.new(4) { limit.spend? }.should eq([true, true, true, false])
    end
  end

  describe HTTP2::ByteQueue do
    it "gives back what was written, in order, whatever the sizes" do
      random = Random.new(5)
      queue = HTTP2::ByteQueue.new
      written = IO::Memory.new
      read = IO::Memory.new
      2000.times do
        bytes = random.random_bytes(random.rand(0..200))
        queue.write(bytes)
        written.write(bytes)
        slice = Bytes.new(random.rand(0..220))
        read.write(slice[0, queue.read(slice)])
      end
      rest = Bytes.new(queue.size)
      queue.read(rest)
      read.write(rest)
      read.to_slice.should eq(written.to_slice)
      queue.empty?.should be_true
    end
  end

  describe HTTP2::Stream::State do
    it "follows RFC 9113, section 5.1" do
      open = HTTP2::Stream::State::Open
      open.remote_ended.should eq(HTTP2::Stream::State::HalfClosedRemote)
      open.local_ended.should eq(HTTP2::Stream::State::HalfClosedLocal)
      open.remote_ended.local_ended.should eq(HTTP2::Stream::State::Closed)
      open.local_ended.remote_ended.should eq(HTTP2::Stream::State::Closed)
      {open.receiving?, open.remote_ended.receiving?, open.local_ended.receiving?}.should eq({true, false, true})
      {open.sending?, open.remote_ended.sending?, open.local_ended.sending?}.should eq({true, true, false})
    end
  end
end
