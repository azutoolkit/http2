require "socket"
require "openssl"
require "./wire"

# A small HTTP/2 client over a socket, which can also misbehave.
class Client
  alias Type = HTTP2::Frame::Type
  alias Flag = HTTP2::Frame::Flag

  class Response
    property fields = [] of {String, String}
    # Heads that came before the last one, such as 100.
    getter interim = [] of Array({String, String})
    getter body = IO::Memory.new
    property? ended = false
    property reset : HTTP2::ErrorCode?

    def status : Int32
      self[":status"].to_i
    end

    def [](name : String) : String
      fields.find! { |field| field[0] == name }[1]
    end

    def []?(name : String) : String?
      fields.find { |field| field[0] == name }.try(&.[1])
    end

    def text : String
      String.new(body.to_slice)
    end
  end

  getter io : IO
  getter responses = Hash(UInt32, Response).new { |hash, id| hash[id] = Response.new }
  getter goaway : Wire?
  getter? closed = false
  # Whether windows are given back as data comes.
  property? reading = true
  @encoder = HTTP2::HPACK::Encoder.new
  @decoder = HTTP2::HPACK::Decoder.new
  @next_id = 1_u32
  # What the server lets this client send.
  @window = 65_535
  @initial_window = 65_535
  @windows : Hash(UInt32, Int32)

  def initialize(@io : IO, settings = [] of {UInt16, UInt32}, start = true)
    @windows = Hash(UInt32, Int32).new { |hash, id| hash[id] = @initial_window }
    if (socket = @io).responds_to?(:read_timeout=)
      socket.read_timeout = 5.seconds
    end
    return unless start
    @io << HTTP2::PREFACE
    HTTP2::Frame.write_settings(@io, settings)
    @io.flush
  end

  def send(type : UInt8, flags : UInt8 = 0_u8, id : Int = 0, payload : Bytes = Bytes.empty) : Nil
    HTTP2::Frame.write(@io, type, flags, id.to_u32, payload)
    @io.flush
  end

  # Sends a request. Returns its stream.
  def request(method : String, path : String, headers = {} of String => String, body : String? = nil, end_stream = true) : UInt32
    id = write_request(@io, method, path, headers, end_stream && body.nil?)
    @io.flush
    data(id, body, end_stream) if body
    id
  end

  # Writes the head of the next request to *io*. Returns its stream.
  def write_request(io : IO, method : String, path : String, headers = {} of String => String, last = true) : UInt32
    id = @next_id
    @next_id += 2
    fields = [{":method", method}, {":scheme", "http"}, {":authority", "example.com"}, {":path", path}]
    headers.each { |name, value| fields << {name, value} }
    HTTP2::Frame.write_headers(io, id, @encoder.encode(fields), last, 16_384)
    id
  end

  def data(id : UInt32, body : String, end_stream = true) : Nil
    bytes = body.to_slice
    loop do
      until bytes.empty? || (room = Math.min(@window, @windows[id])) > 0
        read || return
      end
      chunk = bytes[0, Math.min(bytes.size, Math.min(16_384, room || 0))]
      bytes += chunk.size
      @window -= chunk.size
      @windows[id] -= chunk.size
      send(Type::DATA, end_stream && bytes.empty? ? Flag::END_STREAM : 0_u8, id, chunk)
      break if bytes.empty?
    end
  end

  def reset(id : UInt32) : Nil
    send(Type::RST_STREAM, 0_u8, id, Bytes[0, 0, 0, 8])
  end

  def window_update(id : Int, increment : Int32) : Nil
    HTTP2::Frame.write_window_update(@io, id.to_u32, increment)
    @io.flush
  end

  def get(path : String, headers = {} of String => String) : Response
    wait(request("GET", path, headers))
  end

  # Reads frames until the response of a stream has ended.
  def wait(id : UInt32) : Response
    response = @responses[id]
    until response.ended? || response.reset || closed?
      read
    end
    response
  end

  # Reads frames until the server closes the connection.
  def drain : Client
    until closed?
      read
    end
    self
  end

  # Reads and handles one frame. Nil at the end of the connection.
  def read : Wire?
    frame = begin
      Wire.read?(@io)
    rescue ex : IO::TimeoutError
      raise ex
    rescue IO::Error | OpenSSL::Error
      nil
    end
    unless frame
      @closed = true
      return
    end
    handle(frame)
    frame
  end

  private def handle(frame : Wire) : Nil
    case frame.name
    when "SETTINGS"
      return if frame.ack?
      HTTP2::Frame::Settings.parse(HTTP2::Frame::Header.new(frame.payload.size, 4_u8, 0_u8, 0_u32), frame.payload).values.each do |id, value|
        next unless id == 4
        @windows.transform_values! { |window| window + value.to_i - @initial_window }
        @initial_window = value.to_i
      end
      send(Type::SETTINGS, Flag::ACK)
    when "WINDOW_UPDATE"
      frame.stream_id == 0 ? (@window += frame.number.to_i) : (@windows[frame.stream_id] += frame.number.to_i)
    when "PING"   then send(Type::PING, Flag::ACK, 0, frame.payload) unless frame.ack?
    when "GOAWAY" then @goaway = frame
    when "HEADERS"
      response = @responses[frame.stream_id]
      response.interim << response.fields unless response.fields.empty?
      response.fields = @decoder.decode(frame.payload).fields
      response.ended = frame.end_stream?
    when "DATA"
      response = @responses[frame.stream_id]
      response.body.write(frame.payload)
      response.ended = frame.end_stream?
      if reading? && !frame.payload.empty?
        window_update(0, frame.payload.size)
        window_update(frame.stream_id, frame.payload.size) unless frame.end_stream?
      end
    when "RST_STREAM"
      @responses[frame.stream_id].reset = frame.code unless @responses[frame.stream_id].ended?
    end
  rescue IO::Error | OpenSSL::Error
    # the server may be gone while there is still something to read
  end
end

# Runs an `HTTP::Server` that takes HTTP/2 on a cleartext port.
def with_server(config : HTTP2::Server::Config = HTTP2::Server::Config.new, handler : HTTP::Handler::HandlerProc = ->answer(HTTP::Server::Context), &) : Nil
  server = HTTP::Server.new(handler)
  config.linger_timeout = 50.milliseconds
  server.http2 = config
  server.http2_cleartext = true
  address = server.bind_tcp("127.0.0.1", 0)
  spawn server.listen
  begin
    yield address, server
  ensure
    server.close unless server.closed?
    server.http2_server.shutdown(100.milliseconds)
  end
end

def connect(address : Socket::IPAddress, settings = [] of {UInt16, UInt32}, start = true) : Client
  socket = TCPSocket.new(address.address, address.port)
  socket.tcp_nodelay = true
  Client.new(socket, settings, start)
end

private def answer(context : HTTP::Server::Context) : Nil
  request, response = context.request, context.response
  case request.path
  when "/echo"    then IO.copy(request.body.not_nil!, response)
  when "/version" then response.print("#{request.version} #{request.method} #{request.headers["Host"]}")
  when "/large"   then 40.times { response.write(Bytes.new(25_000, 'x'.ord.to_u8)) }
  when "/raise"   then raise "a bug"
  when "/late"
    response.print("some")
    response.flush
    raise "a bug"
  when "/short"
    response.content_length = 10
    response.print("short")
  when "/none"
    response.content_length = 10
  when "/204"
    response.status = :no_content
    response.print("ignored")
  when "/cookies"
    response.cookies << HTTP::Cookie.new("a", "1")
    response.cookies << HTTP::Cookie.new("b", "2")
    response.headers["Connection"] = "close"
    response.headers["X-Upper"] = "Kept"
  when "/upgrade" then response.upgrade { }
  when "/address" then response.print("#{context.remote_address.class} #{context.local_address.class} #{request.@remote_address == context.remote_address}")
  else                 response.print("hello")
  end
end
