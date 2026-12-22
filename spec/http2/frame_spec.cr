require "../spec_helper"

private alias Frame = HTTP2::Frame
private alias Code = HTTP2::ErrorCode

private def header(type : UInt8, payload : Bytes, flags = 0_u8, stream = 1_u32)
  Frame::Header.new(payload.size, type, flags, stream)
end

private def expect_connection_error(code : Code, &)
  error = expect_raises(HTTP2::ConnectionError) { yield }
  error.code.should eq(code)
end

private def expect_stream_error(code : Code, stream : UInt32, &)
  error = expect_raises(HTTP2::StreamError) { yield }
  error.code.should eq(code)
  error.stream_id.should eq(stream)
end

private macro parse(type, payload, flags = 0_u8, stream = 1_u32)
  Frame::{{type}}.parse(header(Frame::Type::{{type.stringify.underscore.upcase.gsub(/GO_AWAY/, "GOAWAY").id}}, {{payload}}, {{flags}}, {{stream}}), {{payload}})
end

describe HTTP2::Frame do
  it "writes and reads a frame header, and ignores the reserved bit" do
    io = IO::Memory.new
    Frame::Header.new(0x01_0203, 0x9_u8, 0x4_u8, 0x7fff_ffff_u32).write(io)
    io.to_slice.hexstring.should eq("01020309047fffffff")
    Frame::Header.parse(io.to_slice).should eq(Frame::Header.new(0x01_0203, 0x9_u8, 0x4_u8, 0x7fff_ffff_u32))
    Frame::Header.parse("000000000080000005".hexbytes).stream_id.should eq(5)
  end

  it "takes padding off, and counts it" do
    data = parse(Data, "0261620000".hexbytes, Frame::Flag::PADDED | Frame::Flag::END_STREAM)
    String.new(data.data).should eq("ab")
    data.padding.should eq(3)
    data.end_stream.should be_true
    # nothing but padding
    parse(Data, "020000".hexbytes, Frame::Flag::PADDED).data.should be_empty
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Data, "030000".hexbytes, Frame::Flag::PADDED) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(Data, Bytes.empty, Frame::Flag::PADDED) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Headers, "ff00".hexbytes, Frame::Flag::PADDED) }
  end

  it "reads the priority of HEADERS" do
    headers = parse(Headers, "800000051082".hexbytes, Frame::Flag::PRIORITY | Frame::Flag::END_HEADERS)
    headers.dependency.should eq(5)
    headers.fragment.should eq(Bytes[0x82])
    headers.end_headers.should be_true
    headers.end_stream.should be_false
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(Headers, "80000005".hexbytes, Frame::Flag::PRIORITY) }
  end

  it "refuses frames on the wrong kind of stream" do
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Data, Bytes.empty, stream: 0_u32) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Headers, Bytes.empty, stream: 0_u32) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Priority, Bytes.new(5), stream: 0_u32) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(RstStream, Bytes.new(4), stream: 0_u32) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Settings, Bytes.empty) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(Ping, Bytes.new(8)) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(GoAway, Bytes.new(8)) }
  end

  it "refuses frames of the wrong size" do
    expect_stream_error(Code::FRAME_SIZE_ERROR, 1_u32) { parse(Priority, Bytes.new(4)) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(RstStream, Bytes.new(5)) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(Settings, Bytes.new(7), stream: 0_u32) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(Settings, Bytes.new(6), Frame::Flag::ACK, 0_u32) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(Ping, Bytes.new(7), stream: 0_u32) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(GoAway, Bytes.new(7), stream: 0_u32) }
    expect_connection_error(Code::FRAME_SIZE_ERROR) { parse(WindowUpdate, Bytes.new(3)) }
  end

  it "refuses a window update of zero, on the stream or the connection it is for" do
    expect_stream_error(Code::PROTOCOL_ERROR, 3_u32) { parse(WindowUpdate, Bytes.new(4), stream: 3_u32) }
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(WindowUpdate, Bytes.new(4), stream: 0_u32) }
    # the reserved bit is not part of the value
    expect_connection_error(Code::PROTOCOL_ERROR) { parse(WindowUpdate, "80000000".hexbytes, stream: 0_u32) }
  end

  it "splits a header block over CONTINUATION frames" do
    io = IO::Memory.new
    Frame.write_headers(io, 1_u32, "abcde".to_slice, true, 2)
    io.to_slice.hexstring.should eq("0000020101000000016162" + "0000020900000000016364" + "00000109040000000165")
    io.clear
    Frame.write_headers(io, 1_u32, "ab".to_slice, false, 2)
    io.to_slice.hexstring.should eq("0000020104000000016162")
  end

  it "reads the control frames it writes" do
    io = IO::Memory.new
    Frame.write_goaway(io, 7_u32, Code::ENHANCE_YOUR_CALM, "slow")
    goaway = parse(GoAway, io.to_slice[9..], stream: 0_u32)
    {goaway.last_stream_id, goaway.code, String.new(goaway.debug)}.should eq({7, 0xb, "slow"})
    io.clear
    Frame.write_settings(io, { {3_u16, 100_u32}, {4_u16, 7_u32} })
    parse(Settings, io.to_slice[9..], stream: 0_u32).values.should eq([{3, 100}, {4, 7}])
  end
end
