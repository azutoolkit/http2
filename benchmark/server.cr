# The server `benchmark/run` measures. It speaks HTTP/1.1 and HTTP/2 through the
# same handler.
#
#     server [CERTIFICATE KEY]
#
# Prints its port.
require "../src/http2/server"

CHUNK   = Bytes.new(65_536, 'x'.ord.to_u8)
HEADERS = Array.new(30) { |i| {"X-Field-#{i}", "value #{i}"} }

server = HTTP::Server.new do |context|
  request, response = context.request, context.response
  case request.path
  when "/bytes"
    left = request.query_params["n"].to_i64
    response.content_length = left
    while left > 0
      chunk = CHUNK[0, Math.min(left, CHUNK.size)]
      response.write(chunk)
      left -= chunk.size
    end
  when "/upload"
    request.body.try(&.skip_to_end)
  when "/headers"
    HEADERS.each { |name, value| response.headers[name] = value }
    response.print "ok"
  when "/allocated"
    # bytes allocated since the start
    response.print GC.stats.total_bytes
  when "/collections"
    response.print GC.prof_stats.gc_no
  else
    response.content_type = "text/plain"
    response.print "Hello, World!"
  end
end

# The threads it runs on: one, unless it is told how many. Revisions before 0.2.0
# know no better than to resize the context.
if ENV["CRYSTAL_WORKERS"]?
  threads = Fiber::ExecutionContext.default_workers_count
  {% if HTTP::Server.has_method?(:threads=) %}
    server.threads = threads
  {% else %}
    Fiber::ExecutionContext.default.resize(threads)
  {% end %}
end

if certificate = ARGV[0]?
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = certificate
  context.private_key = ARGV[1]
  address = server.bind_tls("127.0.0.1", 0, context)
else
  server.http2_cleartext = true
  address = server.bind_tcp("127.0.0.1", 0)
end
puts address.port
STDOUT.flush
Signal::TERM.trap { exit }
server.listen
