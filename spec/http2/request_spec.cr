require "../spec_helper"
require "../../src/http2/server"

private def request(target : String) : HTTP2::Server::Request
  head = HTTP2::Message::Request.new("GET", target, HTTP::Headers.new, nil)
  HTTP2::Server::Request.new(head, nil, nil, nil)
end

describe HTTP2::Server::Request do
  it "has the path that HTTP/1.1 gives the same target" do
    {"/", "/a/b", "/a?b=c", "/a#b", "/?", "//a/b", "//", "/a//b", "/%41%2f", "/a:b", "/a;b=c", "/a@b:1", "/http://b/c", "*", "http://b/c?d", "b:443"}.each do |target|
      {target, request(target).path}.should eq({target, HTTP::Request.new("GET", target).path})
    end
  end

  it "has the path and query that a handler gives it" do
    request = request("/a")
    request.path.should eq("/a")
    request.path = "/b"
    request.query_params["c"] = "d"
    request.path.should eq("/b")
    request.resource.should eq("/b?c=d")
  end
  it "has headers of its own" do
    head = HTTP2::Message::Request.new("GET", "/", HTTP::Headers{"A" => ["1", "2"], "Cookie" => "a=1"}, nil)
    requests = Array.new(4) { HTTP2::Server::Request.new(head, nil, nil, nil) }
    requests[0].headers["A"] = "3"
    requests[1].headers.get("A") << "3"
    requests[1].headers["A"].should eq("1,2,3")
    requests[2].cookies["b"] = "2"
    requests[2].headers.delete("Cookie")
    requests[2].headers.has_key?("Cookie").should be_false
    requests[3].headers = HTTP::Headers{"B" => "1"}
    requests[3].headers.should eq(HTTP::Headers{"B" => "1"})
    head.headers.should eq(HTTP::Headers{"A" => ["1", "2"], "Cookie" => "a=1"})
    # and the same ones each time
    requests[0].headers.same?(requests[0].headers).should be_true
  end
end
