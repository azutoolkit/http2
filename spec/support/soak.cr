# Keeps a server busy with good, bad and vanishing clients, on several threads
# and with restarts, then checks that nothing stays behind and that no good
# client got anything but what it asked for:
#
#     crystal run spec/support/soak.cr -- [SECONDS]
require "wait_group"
require "../../src/http2/server"
require "./certificate"
require "./client"

Log.setup("http2.server", :none)

# Whatever ends a fiber is reported there, and nowhere else.
errors = File.tempfile("soak")
output = STDERR.dup
STDERR.reopen(errors)

seconds = (ARGV[0]? || "30").to_f.seconds
# Long enough for a good client on a busy machine.
LIMIT   = 1.second
THREADS = Fiber::ExecutionContext::Parallel.new("server", 4)
PATTERN = Bytes.new(1_000_000) { |i| (i % 251).to_u8 }

# What a server of this moment is reached at. Clients of one that was stopped
# may see their connection end.
class Target
  getter servers : Array(HTTP::Server)
  getter addresses : Array(Socket::IPAddress)
  property? leaving = false

  # Its connections stay on one of the server's *threads*, or move between those
  # of one context.
  def initialize(threads : Int32)
    @servers = Array.new(2) { make(threads) }
    @addresses = [@servers[0].bind_tcp("127.0.0.1", 0), @servers[1].bind_tls("127.0.0.1", 0, Certificate.context)]
    @servers.each { |server| THREADS.spawn { server.listen } }
  end

  private def make(threads : Int32) : HTTP::Server
    server = HTTP::Server.new do |context|
      case context.request.path
      when "/echo"  then IO.copy(context.request.body.not_nil!, context.response)
      when "/large" then context.response.write(PATTERN)
      when "/reuse" then reuse(context.response)
      when "/slow"  then sleep 20.milliseconds; context.response.print("slow")
      when "/raise" then raise "a bug"
      else               context.response.print("hello")
      end
    end
    server.threads = threads
    server.http2_cleartext = true
    server.http2.stall_timeout = LIMIT
    server.http2.read_timeout = LIMIT
    server.http2.write_timeout = LIMIT
    server.http2.idle_timeout = 500.milliseconds
    server.http2.handshake_timeout = LIMIT
    server.http2.linger_timeout = 50.milliseconds
    server
  end

  # Writes the pattern from memory that is used again as soon as it can be, also
  # when the client is lost.
  private def reuse(io : IO) : Nil
    memory = Bytes.new(40_000)
    rest = PATTERN
    until rest.empty?
      part = memory[0, Math.min(memory.size, rest.size)]
      rest[0, part.size].copy_to(part)
      begin
        io.write(part)
      ensure
        memory.fill(255_u8)
      end
      rest += part.size
    end
  end

  def stop : Nil
    @leaving = true
    @servers.each(&.close)
    @servers.each(&.http2_server.shutdown(500.milliseconds))
  end
end

class Soak
  @rounds = 0
  getter served = 0
  getter failures = Hash(String, Int32).new(0)
  getter visits = Hash(String, Int32).new(0)

  def round(length : Time::Span) : Nil
    ends = Time.instant + length
    target = Target.new((@rounds += 1).odd? ? 1 : 4)
    clients = WaitGroup.new
    40.times do |i|
      clients.spawn do
        random = Random.new
        while Time.instant < ends && !target.leaving?
          visit(target, random)
        end
      end
    end
    # stops while they are at it
    sleep length * 0.9
    target.stop
    clients.wait
  end

  private def visit(target : Target, random : Random) : Nil
    good = false
    name = "connecting"
    raw = socket = nil
    secure = random.next_bool
    raw = TCPSocket.new("127.0.0.1", target.addresses[secure ? 1 : 0].port)
    raw.tcp_nodelay = true
    raw.read_timeout = raw.write_timeout = 5.seconds
    name = "half a handshake"
    if random.rand(20) == 0
      raw << (secure ? "\x16\x03\x01" : "PRI * HT")
      raw.flush
      raw.read(Bytes.new(100))
      return
    end
    socket = secure ? secured(raw) : raw
    client = Client.new(socket)
    case random.rand(13)
    when 0..3
      name, good = "requests", true
      ids = Array.new(10) { client.request("GET", "/") } << client.request("GET", "/slow")
      expect(ids.all? { |id| client.wait(id).ended? }, how(name, client, client.responses[ids.last]), target)
    when 4..5
      name, good = "echo", true
      body = random.hex(random.rand(1..60_000))
      response = client.wait(client.request("POST", "/echo", body: body))
      expect(response.ended? && response.text == body, how(name, client, response, body.to_slice), target)
    when 6
      name, good = "download", true
      response = client.get({"/large", "/reuse"}.sample(random))
      expect(response.ended? && response.body.to_slice == PATTERN, how(name, client, response, PATTERN), target)
    when 7
      name = "cancelled"
      8.times { client.reset(client.request("GET", %w(/large /reuse /slow /).sample(random))) }
      client.wait(client.request("GET", "/"))
    when 8
      name = "vanished"
      client.request("GET", "/reuse")
      client.request("POST", "/echo", body: "part", end_stream: false)
      random.rand(5).times { client.read }
    when 9
      name = "stalled"
      client.request("POST", "/echo", body: "part", end_stream: false)
      client.reading = false
      client.wait(client.request("GET", "/large"))
    when 10
      name = "greedy"
      client.reading = false
      50.times { client.window_update(client.request("GET", "/reuse"), 1_000_000) }
      20.times { client.window_update(0, 1000); client.read }
    when 11
      name = "slow"
      id = client.request("POST", "/echo", end_stream: false)
      20.times { client.data(id, "a", end_stream: false); sleep 10.milliseconds }
    else
      name = "broke the protocol"
      client.request("GET", "/raise")
      client.send(random.rand(12).to_u8, random.rand(UInt8), random.rand(6), random.random_bytes(random.rand(40)))
      client.drain
    end
  rescue ex : IO::Error | OpenSSL::Error
    expect(false, "#{name}: #{ex.message.to_s.gsub(/0x\h+|\d+/, "N")}", target) if good
  ensure
    @visits[name || ""] += 1
    socket.try { |io| free(io) if io.is_a?(OpenSSL::SSL::Socket) }
    raw.try(&.close)
  end

  # How it went, for the report. Wrong bytes are worse than missing ones.
  private def how(name : String, client : Client, response : Client::Response, expected : Bytes? = nil) : String
    body = response.body.to_slice
    right = expected.nil? || expected[0, Math.min(expected.size, body.size)] == body
    "#{name}: #{response.ended? ? "ended" : "cut"}, #{right ? "right" : "WRONG"} bytes, reset #{response.reset}, goaway #{client.goaway.try(&.payload.hexstring)}"
  end

  private def secured(raw : TCPSocket) : OpenSSL::SSL::Socket::Client
    context = OpenSSL::SSL::Context::Client.insecure
    context.alpn_protocol = "h2"
    OpenSSL::SSL::Socket::Client.new(raw, context)
  end

  # Its memory is not the garbage collector's: see what is lost at once.
  private def free(io : OpenSSL::SSL::Socket) : Nil
    LibSSL.ssl_set_shutdown(io.@ssl, 3)
    io.close rescue nil
  end

  private def expect(fine : Bool, what : String, target : Target) : Nil
    if fine
      @served += 1
    elsif !target.leaving?
      @failures[what] += 1
    end
  end
end

record Usage, fibers : Int32, files : Int32, heap : UInt64, resident : Int64 do
  def self.now : Usage
    5.times { GC.collect; sleep 50.milliseconds }
    fibers = 0
    # Those with a name belong to the threads, and so does the one that has none:
    # the runtime starts it when the main thread has nothing to do.
    parking = Fiber::ExecutionContext.thread_pool.@main_thread_loop
    Fiber.unsafe_each { |fiber| fibers += 1 unless fiber.name || fiber.same?(parking) }
    stats = GC.stats
    resident = File.read_lines("/proc/self/status").find!(&.starts_with?("VmRSS")).split[1].to_i64 * 1024
    new(fibers, Dir.children("/proc/self/fd").size, stats.heap_size - stats.free_bytes, resident)
  end

  def to_s(io : IO) : Nil
    io << fibers << " fibers, " << files << " files, " << heap // 1024 << " KB in use, " << resident // 1_048_576 << " MB resident"
  end
end

soak = Soak.new
2.times { soak.round(3.seconds) }
# what waits for a time limit
sleep 1.second
before = Usage.now
puts "to begin with: #{before}"
started = Time.instant
rounds = 0
while Time.instant - started < seconds
  soak.round(3.seconds)
  rounds += 1
end
sleep 1.second
after = Usage.now
puts "after #{rounds} more:      #{after}"
puts "visits: #{soak.visits.to_a.sort_by!(&.[1]).reverse!.map { |name, count| "#{count} #{name}" }.join(", ")}"
puts "good clients served: #{soak.served}, failed: #{soak.failures}"

fine = soak.failures.empty? && soak.served > 100
fine &&= after.fibers <= before.fibers && after.files <= before.files
# with several threads the collector finds less at times: 1000 visits a second
# that lose a little show all the same
fine &&= after.heap < before.heap + 16 * 1_048_576 && after.resident < before.resident + 64 * 1_048_576
STDERR.reopen(output)
unexpected = File.read(errors.path)
errors.delete
puts unexpected
abort "FAILED" unless fine && unexpected.empty?
puts "fine"
