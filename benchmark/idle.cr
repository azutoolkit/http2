# Opens connections, makes a request on each, and prints how many bytes of
# memory each one costs the server while it is idle.
#
#     idle PORT PID CONNECTIONS [tls]
require "../src/http2/server"

port, pid, count = ARGV[0].to_i, ARGV[1], ARGV[2].to_i

def memory(pid : String) : Int64
  File.read_lines("/proc/#{pid}/status").find!(&.starts_with?("VmRSS")).split[1].to_i64 * 1024
end

if ARGV[3]?
  context = OpenSSL::SSL::Context::Client.insecure
  context.alpn_protocol = "h2"
end

before = memory(pid)
# kept open
connections = Array.new(count) do
  socket = TCPSocket.new("127.0.0.1", port)
  io = context ? OpenSSL::SSL::Socket::Client.new(socket, context) : socket
  io << HTTP2::PREFACE
  HTTP2::Frame.write_settings(io, [] of {UInt16, UInt32})
  fields = [{":method", "GET"}, {":scheme", "http"}, {":authority", "localhost"}, {":path", "/"}]
  HTTP2::Frame.write_headers(io, 1_u32, HTTP2::HPACK::Encoder.new.encode(fields), true, 16_384)
  io.flush
  loop do
    header = HTTP2::Frame::Header.parse(Bytes.new(9).tap { |bytes| io.read_fully(bytes) })
    io.skip(header.length)
    break if header.stream_id == 1 && header.flag?(HTTP2::Frame::Flag::END_STREAM)
  end
  io
end
sleep 2.seconds
puts (memory(pid) - before) // count
connections.clear
