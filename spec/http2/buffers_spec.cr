require "../spec_helper"
require "../../src/http2/server"

describe HTTP2::Server::Buffers do
  it "gives a buffer to one response at a time, and keeps a few" do
    buffers = HTTP2::Server::Buffers.new
    taken = Array.new(10) { buffers.take }
    taken.uniq.size.should eq(10)
    taken.each { |buffer| buffers.give(buffer) }
    buffers.size.should eq(HTTP2::Server::Buffers::LIMIT)
    again = Array.new(10) { buffers.take }
    again.uniq.size.should eq(10)
    (again & taken).size.should eq(HTTP2::Server::Buffers::LIMIT)
    buffers.give(again[0])
    buffers.clear
    buffers.size.should eq(0)
  end
end
