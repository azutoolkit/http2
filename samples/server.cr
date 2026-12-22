# An HTTP/2 server to try clients on.
#
#     crystal run samples/server.cr -- [PORT] [CERTIFICATE KEY]
require "../src/http2/server"

port = (ARGV[0]? || "8080").to_i
server = HTTP::Server.new do |context|
  request, response = context.request, context.response
  case request.path
  when "/echo"
    response.content_type = request.headers["Content-Type"]? || "application/octet-stream"
    request.body.try { |body| IO.copy(body, response) }
  when "/large"
    chunk = Bytes.new(65_536, 'x'.ord.to_u8)
    (request.query_params["mb"]? || "1").to_i.times { 16.times { response.write(chunk) } }
  when "/slow"
    sleep 1.second
    response.print "slow\n"
  when "/error"
    raise "an error in a handler"
  else
    response.content_type = "text/plain"
    response.print "Hello over #{request.version}\n"
  end
end

if certificate = ARGV[1]?
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = certificate
  context.private_key = ARGV[2]
  puts "https://#{server.bind_tls("127.0.0.1", port, context)}"
else
  server.http2_cleartext = true
  puts "http://#{server.bind_tcp("127.0.0.1", port)}"
end

{Signal::INT, Signal::TERM}.each { |signal| signal.trap { server.close } }
server.listen
server.http2_server.shutdown
