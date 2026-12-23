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
end
