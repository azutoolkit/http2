require "../spec_helper"

# It has to be there before the garbage collector starts: only a program of its
# own can tell.
private PROGRAM = <<-CRYSTAL
  require "./src/http2/busy_server"
  puts Dir.glob("/proc/self/task/*/comm").count { |file| File.read(file).starts_with?("GC-marker") }
  puts GC.stats.heap_size // 1_048_576
  CRYSTAL

# How many threads help the one that collects, and the size of the heap in MiB.
private def ask(program : String, markers : String? = nil, heap : String? = nil) : {Int32, Int32}
  output = IO::Memory.new
  environment = {"GC_MARKERS" => markers, "GC_INITIAL_HEAP_SIZE" => heap}
  Process.run(program, env: environment, output: output).success?.should be_true
  helpers, megabytes = output.to_s.lines.map(&.to_i)
  {helpers, megabytes}
end

{% if flag?(:linux) %}
  describe "http2/busy_server" do
    it "leaves collecting to one thread and starts with more memory, unless the environment says otherwise" do
      program = File.tempname("busy_server")
      root = File.expand_path("../..", __DIR__)
      errors = IO::Memory.new
      Process.run("crystal", ["build", "--no-debug", "--stdin-filename", "#{root}/busy.cr", "-o", program], input: IO::Memory.new(PROGRAM), error: errors)
      errors.to_s.should eq("")

      helpers, megabytes = ask(program)
      helpers.should eq(0)
      megabytes.should be >= 64

      ask(program, markers: "3")[0].should eq(2)
      ask(program, heap: "8M")[1].should be < 64
    ensure
      File.delete?(program) if program
    end
  end
{% end %}
