require "../spec_helper"
require "../../src/http2/connection"

private alias Encoder = HTTP2::HPACK::Encoder

private def fields(headers : HTTP::Headers, status = HTTP::Status::OK)
  HTTP2::Message::ResponseFields.new(status, headers)
end

private def encode(encoder : Encoder, fields : HTTP2::Message::ResponseFields) : Bytes
  io = IO::Memory.new
  fields.encode(encoder, io)
  io.to_slice
end

describe HTTP2::Message::ResponseFields do
  it "is encoded as any list of fields, whatever was sent before" do
    random = Random.new(7)
    names = %w(Content-Type content-type X-A X-B X-C Cache-Control Set-Cookie Authorization Connection Content-Length Date ETag)
    # some push others out of the table, or never get into it
    values = ["a", "b", " a ", "", "text/plain", "GET", "0", "no-cache", "x" * 40, "y" * 1500, "z" * 5000]
    ours, plain, decoder = Encoder.new, Encoder.new, HTTP2::HPACK::Decoder.new
    headers = HTTP::Headers.new
    20_000.times do
      # half of the time, what was sent last is sent again
      case random.rand(16)
      when 0, 1, 2 then headers[names.sample(random)] = values.sample(random)
      when 3       then headers.add(names.sample(random), values.sample(random))
      when 4       then headers[names.sample(random)] = String.new(values.sample(random).to_slice)
      when 5       then headers.delete(names.sample(random))
      when 6       then headers = HTTP::Headers.new if random.rand(4) == 0
      when 7       then ours.rest if random.rand(4) == 0
      when 8
        limit = {0_u32, 60_u32, 300_u32, 4096_u32}.sample(random)
        ours.limit = limit
        plain.limit = limit
      end
      fields = fields(headers, HTTP::Status.new({200, 404, 299}.sample(random)))
      block = encode(ours, fields)
      block.should eq(plain.encode(fields))
      decoder.decode(block).fields.should eq(fields.to_a)
    end
  end

  it "makes little for headers that a handler sets each time" do
    headers = HTTP::Headers.new
    30.times { |i| headers["X-Field-#{i}"] = "value #{i}" }
    ours, plain, io = Encoder.new, Encoder.new, IO::Memory.new(4096)
    # nor anything at all for a connection with a few responses
    8.times { fields(headers).encode(ours, io) }
    ours.@seen.should be_nil
    both = {-> { fields(headers).encode(ours, io) }, -> { plain.encode(io, fields(headers)) }}.map do |encode|
      10.times { encode.call }
      before = GC.stats.total_bytes
      100.times { io.clear; encode.call }
      GC.stats.total_bytes - before
    end
    # nothing but for those few that share a place
    both[0].should be < both[1] // 2

    # and keeps nothing while the connection is quiet
    ours.@seen.should_not be_nil
    ours.rest
    8.times { fields(headers).encode(ours, io) }
    ours.@seen.should be_nil
  end
end
