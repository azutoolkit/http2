require "spec"
require "../../../src/http2/hpack"
require "../../support/rfc7541"

private alias HPACK = HTTP2::HPACK

private def decode(hex : String, decoder = HPACK::Decoder.new, max_size = Int32::MAX)
  decoder.decode(hex.delete(' ').hexbytes, max_size)
end

private def encode_integer(value, prefix)
  io = IO::Memory.new
  HPACK.write_integer(io, 0_u8, prefix, value)
  io.to_slice
end

private def fail_with(text : String, &)
  expect_raises(HPACK::Error, text) { yield }
end

describe HTTP2::HPACK do
  describe "integers (RFC 7541, C.1)" do
    it "writes and reads the examples" do
      { {10, 5, "0a"}, {1337, 5, "1f9a0a"}, {42, 8, "2a"} }.each do |value, prefix, hex|
        encode_integer(value, prefix).hexstring.should eq(hex)
        HPACK::Reader.new(hex.hexbytes).integer(prefix).should eq(value)
      end
    end

    it "reads what it writes, around every boundary" do
      {4, 5, 6, 7}.each do |prefix|
        {0, 1, (1 << prefix) - 2, (1 << prefix) - 1, 1 << prefix, 127, 128, 255, 16_383, 16_384, HPACK::Reader::MAX_INTEGER}.each do |value|
          HPACK::Reader.new(encode_integer(value, prefix)).integer(prefix).should eq(value)
        end
      end
    end

    it "refuses integers that are too large, too long or cut short" do
      fail_with("integer too large") { HPACK::Reader.new("1fffffffff7f".hexbytes).integer(5) }
      fail_with("integer too large") { HPACK::Reader.new("1f8080808000".hexbytes).integer(5) }
      fail_with("integer too large") { HPACK::Reader.new("1fffffff7f".hexbytes).integer(5) }
      fail_with("truncated") { HPACK::Reader.new("1f80".hexbytes).integer(5) }
    end
  end

  describe "literal and indexed fields (RFC 7541, C.2)" do
    {
      {"400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572", {"custom-key", "custom-header"}, 1},
      {"040c 2f73 616d 706c 652f 7061 7468", {":path", "/sample/path"}, 0},
      {"1008 7061 7373 776f 7264 0673 6563 7265 74", {"password", "secret"}, 0},
      {"82", {":method", "GET"}, 0},
    }.each do |hex, field, entries|
      it "decodes #{field[0]}" do
        decoder = HPACK::Decoder.new
        decode(hex, decoder).fields.should eq([field])
        decoder.table.size.should eq(entries)
      end
    end
  end

  {
    "C.3 requests"               => {RFC7541::REQUESTS, 4096, false},
    "C.4 requests with Huffman"  => {RFC7541::REQUESTS_HUFFMAN, 4096, true},
    "C.5 responses"              => {RFC7541::RESPONSES, 256, false},
    "C.6 responses with Huffman" => {RFC7541::RESPONSES_HUFFMAN, 256, true},
  }.each do |name, (examples, table_size, huffman)|
    it "decodes the examples of RFC 7541, #{name}" do
      decoder = HPACK::Decoder.new(table_size)
      examples.each do |example|
        decode(example.block, decoder).fields.should eq(example.fields)
        decoder.table.to_a.should eq(example.table)
        decoder.table.bytesize.should eq(example.table_size)
      end
    end

    it "encodes the examples of RFC 7541, #{name}, byte for byte" do
      none = Set(String).new
      encoder = HPACK::Encoder.new(table_size, huffman, sensitive: none, volatile: none)
      examples.each do |example|
        encoder.encode(example.fields).hexstring.should eq(example.block)
        encoder.table.to_a.should eq(example.table)
      end
    end
  end

  describe HTTP2::HPACK::Huffman do
    it "decodes what it encodes, for every byte and length" do
      random = Random.new(1)
      256.times do |byte|
        text = String.new(Bytes[byte])
        HPACK::Huffman.decode(huffman(text)).should eq(text)
      end
      300.times do |size|
        text = String.new(random.random_bytes(size))
        encoded = huffman(text)
        encoded.size.should eq(HPACK::Huffman.encoded_size(text))
        HPACK::Huffman.decode(encoded).should eq(text)
      end
    end

    it "refuses the end-of-string code, padding that is not ones, and a byte of padding" do
      fail_with("end-of-string") { HPACK::Huffman.decode("ffffffff".hexbytes) }
      # '0' is 00000: the three bits left must be ones
      HPACK::Huffman.decode("07".hexbytes).should eq("0")
      fail_with("padding") { HPACK::Huffman.decode("06".hexbytes) }
      fail_with("padding") { HPACK::Huffman.decode("07ff".hexbytes) }
    end
  end

  describe HTTP2::HPACK::Decoder do
    it "refuses indexes outside the tables" do
      fail_with("index 0") { decode("80") }
      fail_with("neither table") { decode("be") }
      fail_with("neither table") { decode("7f00 0161") }
      fail_with("neither table") { decode("ffff ffff 7e") }
    end

    it "refuses truncated blocks and strings" do
      fail_with("truncated") { decode("40") }
      fail_with("truncated") { decode("400a 6375") }
      fail_with("truncated") { decode("4001 61") }
    end

    it "takes table size updates at the start of a block only, up to the limit" do
      decoder = HPACK::Decoder.new(4096)
      decode(RFC7541::REQUESTS[0].block, decoder)
      decoder.table.size.should eq(1)
      # 0, then 4096
      decode("20 3fe11f 82", decoder).fields.should eq([{":method", "GET"}])
      decoder.table.size.should eq(0)
      decoder.table.max_size.should eq(4096)
      fail_with("after a field") { decode("82 20", decoder) }
      fail_with("above the limit") { decode("3fe21f", decoder) }
    end

    it "keeps the table in step with the encoder when the fields are over the limit" do
      encoder = HPACK::Encoder.new
      decoder = HPACK::Decoder.new
      large = [{"x-one", "a" * 100}, {"x-two", "b" * 100}, {"x-three", "c"}]
      block = decoder.decode(encoder.encode(large), 200)
      block.too_large?.should be_true
      block.fields.should be_empty
      decoder.table.to_a.should eq(encoder.table.to_a)
      decoder.decode(encoder.encode([{"x-three", "c"}]), 200).fields.should eq([{"x-three", "c"}])
    end

    it "counts 32 bytes for each field, and takes a list of exactly the limit" do
      # :method GET counts 42
      decode("82 82", max_size: 84).too_large?.should be_false
      decode("82 82", max_size: 83).too_large?.should be_true
    end

    it "empties the table for a field larger than it" do
      decoder = HPACK::Decoder.new(64)
      decode("4001 61 01 62", decoder)
      decoder.table.size.should eq(1)
      decoder.decode(HPACK::Encoder.new(4096, false).encode([{"x", "y" * 64}])).fields.size.should eq(1)
      decode("4001 61 7f00 #{"62" * 127}", decoder).fields.size.should eq(1)
      decoder.table.size.should eq(0)
    end
  end

  describe HTTP2::HPACK::Encoder do
    it "finds a field though another with its name was added after it" do
      fields = [{"x-a", "1"}, {"x-a", "2"}, {"server", "3"}, {"server", "4"}]
      encoder = HPACK::Encoder.new
      encoder.encode(fields)
      encoder.encode(fields).should eq(Bytes[0x80 | 65, 0x80 | 64, 0x80 | 63, 0x80 | 62])
    end

    it "never indexes sensitive fields, and says so" do
      encoder = HPACK::Encoder.new(huffman: false)
      block = encoder.encode([{"set-cookie", "a=b"}, {"authorization", "x"}])
      encoder.table.size.should eq(0)
      # set-cookie is 55 and authorization 23 in the static table, above the 4-bit prefix
      block.hexstring.should eq("1f28" + "03613d62" + "1f08" + "0178")
    end

    it "leaves out of the table what changes in every message" do
      encoder = HPACK::Encoder.new
      encoder.encode([{"content-length", "12"}, {"etag", "x"}, {"server", "azu"}])
      encoder.table.to_a.should eq([{"server", "azu"}])
    end

    it "announces the smallest and the last of the sizes the peer allowed" do
      encoder = HPACK::Encoder.new
      decoder = HPACK::Decoder.new
      decoder.decode(encoder.encode([{"x-a", "1"}]))
      encoder.limit = 0_u32
      encoder.limit = 100_u32
      block = encoder.encode([{"x-a", "1"}])
      block.hexstring.should start_with("203f45")
      decoder.decode(block).fields.should eq([{"x-a", "1"}])
      decoder.table.max_size.should eq(100)
      # announced once
      (encoder.encode([{"x-a", "1"}])[0] & 0xe0).should_not eq(0x20)
      # never above what this encoder keeps
      encoder.limit = 1_000_000_u32
      encoder.table.max_size.should eq(4096)
    end

    it "stays in step with a decoder over many random lists" do
      random = Random.new(7)
      encoder = HPACK::Encoder.new(512)
      decoder = HPACK::Decoder.new(512)
      names = Array.new(20) { |i| "x-name-#{i}" } + ["cookie", "etag", ":path", "date"]
      2000.times do |round|
        encoder.limit = random.rand(0_u32..600_u32) if round % 50 == 0
        fields = Array.new(random.rand(1..12)) { {names.sample(random), random.rand(5).to_s * random.rand(0..60)} }
        decoder.decode(encoder.encode(fields)).fields.should eq(fields)
        decoder.table.to_a.should eq(encoder.table.to_a)
      end
    end

    it "decodes random bytes or refuses them, and nothing else" do
      random = Random.new(3)
      20_000.times do
        HPACK::Decoder.new.decode(random.random_bytes(random.rand(1..40)), 1000)
      rescue HPACK::Error
      end
    end
  end
end

private def huffman(text : String) : Bytes
  io = IO::Memory.new
  HPACK::Huffman.encode(io, text)
  io.to_slice
end
