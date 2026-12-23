require "./hpack/dynamic_table"
require "./message"
require "./priority"

module HTTP2
  # The heads of the last requests of a client, which sends most of its fields
  # again with each one. HPACK finds them in its tables: to compare those very
  # strings costs next to nothing, to check and to sort them a good part of what
  # there is to do for a small request.
  # :nodoc:
  class Heads
    # Browsers ask for scripts, styles and images with somewhat different fields.
    SIZE = 4
    # Larger ones are not kept: this is memory of the client's choosing. It counts
    # like the limit for header sections.
    LARGEST = 8192

    # What a connection has to know about a request. The headers are those of all
    # requests with the same fields: `Message.copy` makes some to change.
    record Head, request : Message::Request, priority : Priority?, forwarded : Bool

    # A request with one of these came through a proxy, whose connection may
    # carry several clients: none may have its responses sent before the others'
    # (RFC 9218, section 13.1).
    FORWARDED = {"via", "forwarded", "x-forwarded-for"}

    @known = [] of {Message::Fields, Head}
    # Which one to replace next.
    @oldest = 0

    # The head of a request with these *fields*. Raises `Message::Malformed` when
    # they are not those of a request.
    def of(fields : Message::Fields) : Head
      @known.each do |known, head|
        next unless alike?(known, fields)
        return head if head.request.method == "CONNECT"
        path = fields.find! { |name, _| name == ":path" }[1]
        return head if path == head.request.resource
        Message.check_path(path, head.request.method)
        return head.copy_with(request: head.request.copy_with(resource: path))
      end
      make(fields).tap { |head| keep(fields, head) }
    end

    def clear : Nil
      @known = [] of {Message::Fields, Head}
      @oldest = 0
    end

    # Whether they differ in nothing but the path.
    private def alike?(known : Message::Fields, fields : Message::Fields) : Bool
      return false unless known.size == fields.size
      known.each_with_index do |(name, value), i|
        other_name, other_value = fields.unsafe_fetch(i)
        return false unless name == other_name && (value == other_value || name == ":path")
      end
      true
    end

    private def make(fields : Message::Fields) : Head
      request = Message.request(fields)
      priority = request.headers["Priority"]?.try { |value| Priority.parse(value) }
      Head.new(request, priority, fields.any? { |name, _| FORWARDED.includes?(name) })
    end

    private def keep(fields : Message::Fields, head : Head) : Nil
      return if fields.sum { |name, value| HPACK.field_size(name, value) } > LARGEST
      return @known << {fields.dup, head} if @known.size < SIZE
      # in the memory of the one before
      @known[@oldest] = {@known[@oldest][0].replace(fields), head}
      @oldest = (@oldest + 1) % SIZE
    end
  end
end
