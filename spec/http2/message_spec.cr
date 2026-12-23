require "../spec_helper"

private GET = [{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/a?b=c"}]

private def malformed(reason : String, fields : Array({String, String}))
  expect_raises(HTTP2::Message::Malformed, reason) { HTTP2::Message.request(fields) }
end

private def without(name : String)
  GET.reject { |field| field[0] == name }
end

describe HTTP2::Message do
  describe ".request" do
    it "makes a method, a resource and headers of the fields" do
      request = HTTP2::Message.request(GET + [{"accept", "a"}, {"accept", "b"}, {"content-length", "12"}])
      request.method.should eq("GET")
      request.resource.should eq("/a?b=c")
      request.headers.should eq(HTTP::Headers{"Host" => "example.com", "Accept" => ["a", "b"], "Content-Length" => "12"})
      request.content_length.should eq(12)
    end

    it "joins cookies that were split" do
      HTTP2::Message.request(GET + [{"cookie", "a=1"}, {"x", "y"}, {"cookie", "b=2"}]).headers["Cookie"].should eq("a=1; b=2")
    end

    it "takes the authority from Host" do
      HTTP2::Message.request(without(":authority") + [{"host", "h"}]).headers["Host"].should eq("h")
      HTTP2::Message.request(GET + [{"host", "EXAMPLE.com"}]).headers["Host"].should eq("example.com")
    end

    it "takes OPTIONS * and CONNECT" do
      HTTP2::Message.request([{":method", "OPTIONS"}, {":scheme", "https"}, {":authority", "e"}, {":path", "*"}]).resource.should eq("*")
      HTTP2::Message.request([{":method", "CONNECT"}, {":authority", "e:443"}]).resource.should eq("e:443")
    end

    it "takes te: trailers and the same content-length twice" do
      HTTP2::Message.request(GET + [{"te", "trailers"}]).headers["TE"].should eq("trailers")
      HTTP2::Message.request(GET + [{"content-length", "3"}, {"content-length", "3"}]).content_length.should eq(3)
    end

    [
      {"no :method", without(":method")},
      {"no :scheme", without(":scheme")},
      {"no :path", without(":path")},
      {"neither :authority nor Host", without(":authority")},
      {":method given twice", [{":method", "GET"}] + GET},
      {":authority given twice", [{":authority", "example.com"}] + GET},
      {"empty :path", without(":path") + [{":path", ""}]},
      {"empty :authority", without(":authority") + [{":authority", ""}]},
      {"invalid :path", without(":path") + [{":path", "a"}]},
      {"invalid :authority", without(":authority") + [{":authority", "user@example.com"}]},
      {"invalid :method", without(":method") + [{":method", "G ET"}]},
      {"pseudo-header field after", [{"accept", "a"}] + GET},
      {"unknown pseudo-header field", GET + [{":status", "200"}]},
      {"Host differs from :authority", GET + [{"host", "other"}]},
      {"Host given twice", GET + [{"host", "example.com"}, {"host", "example.com"}]},
      {"te other than trailers", GET + [{"te", "gzip"}]},
      {"CONNECT with :scheme or :path", without(":method") + [{":method", "CONNECT"}]},
      {"neither :authority nor Host", [{":method", "CONNECT"}]},
      {"field value with a space", GET + [{"x", " a"}]},
      {"field value with a space at an", GET + [{"x", "a\t"}]},
      {"invalid field value", GET + [{"x", "a\r\nb: c"}]},
      {"invalid field value", GET + [{"x", "a\0"}]},
    ].each do |reason, fields|
      it "refuses a request: #{reason}" do
        malformed(reason, fields)
      end
    end

    it "refuses a path that would split an HTTP/1 request line" do
      {"/a b", "/a\tb", "/ HTTP/1.1"}.each { |path| malformed("invalid", without(":path") + [{":path", path}]) }
      malformed("invalid :path", without(":path") + [{":path", "*"}])
    end

    it "takes every character it may take in a name or value, at each place, and no other" do
      token = "!#$%&'*+-.^_`|~".bytes + ('0'..'9').map(&.ord) + ('a'..'z').map(&.ord)
      256.times do |byte|
        20.times do |place|
          text = String.new(Bytes.new(20, 'a'.ord.to_u8).tap { |bytes| bytes[place] = byte.to_u8 })
          {
            { {text, "x"}, token.includes?(byte) },
            { {"x", text}, byte >= 0x20 && byte != 0x7f && !(byte == 0x20 && place.in?(0, 19)) || (byte == 0x09 && !place.in?(0, 19)) },
          }.each do |field, allowed|
            taken = begin
              HTTP2::Message.request(GET + [field]).headers[field[0]]? == field[1]
            rescue HTTP2::Message::Malformed
              false
            end
            fail "#{field.inspect}: #{taken}" if taken != allowed
          end
        end
      end
    end

    it "refuses control characters and spaces in pseudo-header fields" do
      {":method", ":scheme", ":authority", ":path"}.each do |name|
        [0x00, 0x09, 0x0d, 0x1f, 0x20, 0x7f].each do |byte|
          malformed("invalid #{name}", without(name) + [{name, "/a#{byte.chr}b"}])
        end
      end
    end

    it "refuses the fields of an HTTP/1 connection" do
      {"connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade"}.each do |name|
        malformed("HTTP/1 connection", GET + [{name, "x"}])
      end
    end

    it "refuses names with uppercase letters and other invalid ones" do
      {"Accept", "a b", "", "a:b", "a\n", "é"}.each { |name| malformed("invalid field name", GET + [{name, "x"}]) }
      # a copy of a field that is fine
      malformed("invalid field name", GET + [{"accept", "x"}, {"Accept", "x"}])
    end

    it "refuses a content-length that is not one number" do
      {"", "-1", "+1", "1a", "1, 1", "99999999999999999999"}.each { |value| malformed("invalid content-length", GET + [{"content-length", value}]) }
      malformed("invalid content-length", GET + [{"content-length", "1"}, {"content-length", "2"}])
    end
  end

  it "refuses pseudo-header fields and bad names in trailers" do
    HTTP2::Message.trailers([{"x-sum", "1"}]).should eq(HTTP::Headers{"X-Sum" => "1"})
    { {":path", "/"}, {"X", "1"}, {"connection", "x"}, {"x", "\n"} }.each do |field|
      expect_raises(HTTP2::Message::Malformed) { HTTP2::Message.trailers([field]) }
    end
  end

  it "makes nothing of response headers but the list of them, and their names in lower case" do
    headers = HTTP::Headers.new
    30.times { |i| headers["x-field-#{i}"] = "value #{i}" }
    HTTP2::Message.response(HTTP::Status::OK, headers)
    before = GC.stats.total_bytes
    100.times { HTTP2::Message.response(HTTP::Status::OK, headers) }
    ((GC.stats.total_bytes - before) // 100).should be < 1000
  end

  it "goes through the fields of a response without a list" do
    headers = HTTP::Headers{"Content-Type" => "text/plain", "x-one" => ["1", " 2 "]}
    fields = HTTP2::Message::ResponseFields.new(HTTP::Status::OK, headers)
    fields.to_a.should eq([{":status", "200"}, {"content-type", "text/plain"}, {"x-one", "1"}, {"x-one", "2"}])
    fields.to_a.should eq(HTTP2::Message.response(HTTP::Status::OK, headers))
    HTTP2::Message::ResponseFields.new(HTTP::Status.new(799), headers).first.should eq({":status", "799"})

    plain = HTTP2::Message::ResponseFields.new(HTTP::Status::OK, HTTP::Headers{"Content-Type" => "a", "x-one" => "1"})
    size = 0
    before = GC.stats.total_bytes
    1000.times { plain.each { |name, value| size += name.bytesize + value.bytesize } }
    (GC.stats.total_bytes - before).should be < 1000
  end

  it "makes lowercase response fields without those of a connection" do
    headers = HTTP::Headers{"Content-Type" => "text/plain", "Connection" => "close", "Transfer-Encoding" => "chunked", "Set-Cookie" => ["a=1", "b=2"]}
    HTTP2::Message.response(HTTP::Status::NOT_FOUND, headers).should eq(
      [{":status", "404"}, {"content-type", "text/plain"}, {"set-cookie", "a=1"}, {"set-cookie", "b=2"}])
  end
end
