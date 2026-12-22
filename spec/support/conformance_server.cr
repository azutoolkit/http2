# The server `script/h2spec` runs against: HTTP/2 only, so that nothing it is
# sent can be taken for HTTP/1.
#
#     conformance_server [CERTIFICATE KEY]
require "../../src/http2/server"

http2 = HTTP2::Server.new do |context|
  context.request.body.try(&.skip_to_end)
  context.response.content_type = "text/plain"
  context.response.print("hello")
end

tcp = TCPServer.new("127.0.0.1", 0)
if certificate = ARGV[0]?
  tls = OpenSSL::SSL::Context::Server.new
  tls.certificate_chain = certificate
  tls.private_key = ARGV[1]
  tls.alpn_protocol = "h2"
end
puts tcp.local_address.port
STDOUT.flush

def serve(http2, tls, socket) : Nil
  io = tls ? OpenSSL::SSL::Socket::Server.new(socket, tls, sync_close: true) : socket
  http2.serve(io)
rescue IO::Error | OpenSSL::Error
ensure
  socket.close
end

while socket = tcp.accept?
  spawn serve(http2, tls, socket)
end
