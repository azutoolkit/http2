module HTTP2
  # What a client says about the order of responses (RFC 9218): the value of the
  # `Priority` header and of PRIORITY_UPDATE frames, in HTTP/2 and HTTP/3.
  struct Priority
    LEVELS = 8

    # From 0, first, to 7, last.
    getter urgency : Int32
    # Whether the response is of use in parts, and may share the connection with
    # others as urgent. False: it is better sent whole, then the next.
    # Nil when the client did not say.
    getter? incremental : Bool?

    def initialize(@urgency : Int32 = 3, @incremental : Bool? = nil)
    end

    # Reads a field value such as `u=1, i`. What it can't read, and members it
    # does not know, count for nothing.
    def self.parse(value : String?) : Priority
      # a client that knows the header and leaves `i` out means false
      value ? new(incremental: false).with(value) : new
    end

    # This one, but for what *value* says. A server may know better than the
    # client, and says so with the same field in its response (RFC 9218,
    # section 8).
    def with(value : String) : Priority
      urgency, incremental = @urgency, @incremental
      value.split(',') do |member|
        # parameters, after a semicolon, have no meaning here
        case member.partition(';')[0].strip(" \t")
        when "i", "i=?1" then incremental = true
        when "i=?0"      then incremental = false
        when "u=0", "u=1", "u=2", "u=3", "u=4", "u=5", "u=6", "u=7"
          urgency = member.lstrip(" \t").byte_at(2).to_i - '0'.ord
        end
      end
      Priority.new(urgency, incremental)
    end

    # Whether the response is sent to its end before others as urgent.
    def whole? : Bool
      incremental? == false
    end
  end
end
