require "../spec_helper"

private GET = [{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}, {"accept", "a"}]

private def having(name : String, value : String)
  GET.map { |field| field[0] == name ? {name, value} : field }
end

private def path(value : String)
  having(":path", value)
end

# What is made of *fields*, or why nothing is.
private def result(&)
  yield
rescue ex : HTTP2::Message::Malformed
  ex.message
end

describe HTTP2::Heads do
  it "makes those that differ in the path only once" do
    heads = HTTP2::Heads.new
    first = heads.of(GET)
    # as a client's next request comes: the same strings from the table, or others
    [GET, path("/a?b=c"), path("/a?b=c").map { |name, value| {name.dup, String.new(value.to_slice)} }].each do |fields|
      head = heads.of(fields)
      head.request.should eq(HTTP2::Message.request(fields))
      head.request.headers.same?(first.request.headers).should be_true
    end
  end

  it "never takes one for another" do
    heads = HTTP2::Heads.new
    random = Random.new(11)
    fields = [
      {":method", "GET"}, {":method", "OPTIONS"}, {":method", "CONNECT"}, {":scheme", "https"}, {":authority", "a"},
      {":authority", "b"}, {":path", "/"}, {":path", "/a"}, {":path", "*"}, {":path", "a"}, {":path", "/a b"}, {":path", ""},
      {"cookie", "a=1"}, {"cookie", "a=2"}, {"accept", "a"}, {"accept", "b"}, {"x-a", "b"}, {"x-ab", ""}, {"content-length", "1"},
      {"priority", "u=1"}, {"priority", "u=2, i"}, {"via", "a"}, {"Upper", "a"}, {"x-a", " "},
    ]
    good = again = 0
    list = fields.first(0)
    20_000.times do
      case random.rand(6)
      when 0    then list = GET.dup
      when 1    then list << fields.sample(random)
      when 2, 3 then list[random.rand(list.size)] = fields.sample(random) unless list.empty?
      when 4    then list.delete_at(random.rand(list.size)) unless list.empty?
      else           again += 1
      end
      result { heads.of(list).request }.should eq(result { HTTP2::Message.request(list) })
      next unless head = result { heads.of(list) }.as?(HTTP2::Heads::Head)
      good += 1
      head.priority.should eq(head.request.headers["Priority"]?.try { |value| HTTP2::Priority.parse(value) })
      head.forwarded.should eq(list.any? { |name, _| name == "via" })
    end
    good.should be > 3_000
    again.should be > 3_000
  end

  it "checks every path, also after a good one" do
    heads = HTTP2::Heads.new
    heads.of(GET)
    {"", "a", "*", "/a b", " /", "/ ", "/\t", "/\u{0}", "/\u{7f}", "/\n"}.each do |value|
      expect_raises(HTTP2::Message::Malformed) { heads.of(path(value)) }
    end
    options = having(":method", "OPTIONS")
    heads.of(options)
    heads.of(options.map { |name, value| {name, name == ":path" ? "*" : value} }).request.resource.should eq("*")
    connect = [{":method", "CONNECT"}, {":authority", "example.com:443"}]
    2.times { heads.of(connect).request.resource.should eq("example.com:443") }
  end

  it "keeps a few, none of them large" do
    heads = HTTP2::Heads.new
    kept = ->(fields : HTTP2::Message::Fields) { heads.of(fields).request.headers.same?(heads.of(fields).request.headers) }
    kept.call(having("accept", "x" * HTTP2::Heads::LARGEST)).should be_false
    first = heads.of(GET).request.headers
    50.times { |i| kept.call(having("accept", i.to_s)).should be_true }
    heads.@known.size.should eq(HTTP2::Heads::SIZE)
    heads.of(GET).request.headers.same?(first).should be_false
    heads.clear
    heads.@known.should be_empty
  end
end

describe HTTP2::Message do
  describe ".copy" do
    it "shares nothing that can be changed" do
      headers = HTTP::Headers{"A" => "1", "B" => ["1", "2"]}
      20.times { |i| headers["X-#{i}"] = i.to_s }
      before = headers.dup
      copy = HTTP2::Message.copy(headers)
      copy.should eq(headers)
      copy.get("B") << "3"
      copy.add("A", "2")
      copy.delete("X-7")
      copy["New"] = "1"
      headers.should eq(before)
      headers.get("B").should eq(["1", "2"])
      copy.get("B").should eq(["1", "2", "3"])
    end
  end
end
