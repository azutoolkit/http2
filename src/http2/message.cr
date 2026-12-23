require "http/headers"

module HTTP2
  # What makes a list of fields a well-formed HTTP message (RFC 9113, section
  # 8), and the way to and from the standard library's headers. HTTP/3 has the
  # same rules (RFC 9114, section 4).
  module Message
    # A list of fields that is not a well-formed message.
    class Malformed < Exception
    end

    alias Fields = Array({String, String})

    # Fields that speak about an HTTP/1 connection: refused in requests, left
    # out of responses (RFC 9113, section 8.2.2).
    CONNECTION_FIELDS = {"connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade"}

    # Made once.
    private STATUSES = Array.new(500) { |i| (i + 100).to_s }

    # The head of a request. *resource* is the authority for CONNECT and the
    # path otherwise.
    record Request, method : String, resource : String, headers : HTTP::Headers, content_length : UInt64?

    # Raises `Malformed` when *fields* are not those of a request.
    def self.request(fields : Fields) : Request
      method = scheme = path = authority = nil
      headers = HTTP::Headers.new
      cookies = nil
      regular = host_given = length_given = false

      fields.each do |name, value|
        check_value(name, value)

        if name.starts_with?(':')
          raise Malformed.new("pseudo-header field after a regular one") if regular
          case name
          when ":method"    then method = once(name, method, value)
          when ":scheme"    then scheme = once(name, scheme, value)
          when ":path"      then path = once(name, path, value)
          when ":authority" then authority = once(name, authority, value)
          else                   raise Malformed.new("unknown pseudo-header field")
          end
          next
        end

        regular = true
        check_name(name)
        case name
        when "host"           then host_given = true
        when "content-length" then length_given = true
        end
        if name == "cookie"
          # split by clients for compression (RFC 9113, section 8.2.3)
          (cookies ||= [] of String) << value
        else
          add(headers, name, value)
        end
      end

      add(headers, "Cookie", cookies.join("; ")) if cookies
      raise Malformed.new("no :method") unless method
      raise Malformed.new("invalid :method") unless token?(method)
      host = the_host(headers) if host_given
      check_authority(host, authority, required: method == "CONNECT" || scheme.in?("http", "https"))
      headers["Host"] = authority if authority

      if method == "CONNECT"
        raise Malformed.new("CONNECT without :authority") unless authority
        raise Malformed.new("CONNECT with :scheme or :path") if scheme || path
        resource = authority
      else
        raise Malformed.new("no :scheme") unless scheme
        raise Malformed.new("no :path") unless path
        check_target(path, method)
        resource = path
      end

      Request.new(method, resource, headers, length_given ? content_length(headers) : nil)
    end

    # Other headers with the same fields: a change to them is none to *headers*.
    # :nodoc:
    def self.copy(headers : HTTP::Headers) : HTTP::Headers
      # faster than `HTTP::Headers#dup`, which adds one after the other and shares
      # lists of values
      copy = HTTP::Headers.new
      hash = headers.@hash.dup
      hash.each { |key, value| hash[key] = value.dup if value.is_a?(Array(String)) }
      pointerof(copy.@hash).value = hash
      copy
    end

    # Checks a trailer section and returns it as headers.
    def self.trailers(fields : Fields) : HTTP::Headers
      headers = HTTP::Headers.new
      fields.each do |name, value|
        raise Malformed.new("pseudo-header field in a trailer section") if name.starts_with?(':')
        check_name(name)
        check_value(name, value)
        add(headers, name, value)
      end
      headers
    end

    # The fields of a response, without a list of them. Nothing here may raise:
    # an encoder that stops within a block has lost its peer.
    struct ResponseFields
      include Enumerable({String, String})

      def initialize(@status : HTTP::Status, @headers : HTTP::Headers)
      end

      # The same as `encoder.encode(io, self)`, sooner for what a handler sent before.
      def encode(encoder : HPACK::Encoder, io : IO) : Nil
        encoder.begin_block(io)
        status = STATUSES[@status.code - 100]? || @status.code.to_s
        encoder.encode_new(io, ":status", status, ":status", status) unless encoder.repeat?(io, ":status", status)
        @headers.@hash.each do |key, values|
          next if values.is_a?(String) && encoder.repeat?(io, key.name, values)
          name = Message.lowercase(key.name)
          next if CONNECTION_FIELDS.includes?(name)
          case values
          in String        then encoder.encode_new(io, key.name, values, name, Message.trim(values))
          in Array(String) then values.each { |value| encoder.encode_new(io, key.name, value, name, Message.trim(value)) }
          end
        end
      end

      def each(& : {String, String} ->) : Nil
        yield({":status", STATUSES[@status.code - 100]? || @status.code.to_s})
        # what `HTTP::Headers` has to go through them makes an array of every value
        @headers.@hash.each do |key, values|
          name = Message.lowercase(key.name)
          next if CONNECTION_FIELDS.includes?(name)
          case values
          in String        then yield({name, Message.trim(values)})
          in Array(String) then values.each { |value| yield({name, Message.trim(value)}) }
          end
        end
      end
    end

    # The same as a list.
    def self.response(status : HTTP::Status, headers : HTTP::Headers) : Fields
      fields = Fields.new(headers.@hash.size + 1)
      ResponseFields.new(status, headers).each { |field| fields << field }
      fields
    end

    # Most names are written like `Content-Type`. The usual ones are not made
    # again; a hash of more names costs more than it saves.
    protected def self.lowercase(name : String) : String
      case name
      when "Content-Type"   then return "content-type"
      when "Content-Length" then return "content-length"
      when "Cache-Control"  then return "cache-control"
      end
      return name if name.to_slice.none? { |byte| uppercase?(byte) }
      String.new(name.bytesize) do |buffer|
        name.to_slice.each_with_index { |byte, i| buffer[i] = uppercase?(byte) ? byte | 0x20 : byte }
        {name.bytesize, 0}
      end
    end

    private def self.uppercase?(byte : UInt8) : Bool
      0x41 <= byte <= 0x5a
    end

    protected def self.trim(value : String) : String
      return value if value.empty? || !(space?(value.byte_at(0)) || space?(value.byte_at(value.bytesize - 1)))
      value.strip(" \t")
    end

    private def self.space?(byte : UInt8) : Bool
      byte.in?(0x20, 0x09)
    end

    private def self.once(name : String, current : String?, value : String) : String
      raise Malformed.new("#{name} given twice") if current
      check_pseudo(name, value)
      value
    end

    private def self.check_pseudo(name : String, value : String) : Nil
      raise Malformed.new("empty #{name}") if value.empty?
      raise Malformed.new("invalid #{name}") if value.to_slice.any? { |byte| byte <= 0x20 || byte == 0x7f }
    end

    private def self.add(headers : HTTP::Headers, name : String, value : String) : Nil
      # refuses control characters but the tab (RFC 9110, section 5.5)
      headers.add(name, value)
    rescue ArgumentError
      raise Malformed.new("invalid field value")
    end

    private def self.check_name(name : String) : Nil
      # uppercase letters are not allowed (RFC 9113, section 8.2.1)
      raise Malformed.new("invalid field name") unless token?(name, LOWER_TOKEN)
      raise Malformed.new("field of an HTTP/1 connection") if CONNECTION_FIELDS.includes?(name)
    end

    private def self.check_value(name : String, value : String) : Nil
      raise Malformed.new("te other than trailers") if name == "te" && value != "trailers"
      return if value.empty?
      if space?(value.byte_at(0)) || space?(value.byte_at(value.bytesize - 1))
        raise Malformed.new("field value with a space at an end")
      end
    end

    # The authority of a request is in :authority, or in Host for a request
    # converted from HTTP/1. When both are there they must agree.
    private def self.check_authority(host : String?, authority : String?, required : Bool) : Nil
      if authority
        raise Malformed.new("invalid :authority") if authority.includes?('@')
        raise Malformed.new("Host differs from :authority") if host && host.compare(authority, case_insensitive: true) != 0
      elsif required
        raise Malformed.new("neither :authority nor Host") if host.nil? || host.empty?
      end
    end

    private def self.the_host(headers : HTTP::Headers) : String
      hosts = headers.get("Host")
      raise Malformed.new("Host given twice") if hosts.size > 1
      hosts.first
    end

    # All that `request` asks of a path. Raises `Malformed`.
    # :nodoc:
    def self.check_path(path : String, method : String) : Nil
      check_value(":path", path)
      check_pseudo(":path", path)
      check_target(path, method)
    end

    private def self.check_target(path : String, method : String) : Nil
      return if path == "*" && method == "OPTIONS"
      raise Malformed.new("invalid :path") unless path.starts_with?('/')
    end

    private def self.content_length(headers : HTTP::Headers) : UInt64?
      return unless values = headers.get?("Content-Length")
      value = values.first
      unless values.all?(value) && value.bytesize.in?(1..19) && value.to_slice.all? { |byte| 0x30 <= byte <= 0x39 }
        raise Malformed.new("invalid content-length")
      end
      value.to_u64
    end

    # The characters of a token (RFC 9110, section 5.6.2), a bit for each byte
    # below 128, and those without the uppercase letters.
    private TOKEN       = {0x03ff6cfa00000000_u64, 0x57ffffffc7fffffe_u64}
    private LOWER_TOKEN = {0x03ff6cfa00000000_u64, 0x57ffffffc0000000_u64}

    private def self.token?(text : String, allowed : {UInt64, UInt64} = TOKEN) : Bool
      !text.empty? && text.to_slice.all? do |byte|
        byte < 128 && allowed.unsafe_fetch(byte >> 6).bit(byte & 63) == 1
      end
    end
  end
end
