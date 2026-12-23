module HTTP2::HPACK
  # Encodes the header lists of one direction of a connection. The peer must get
  # the blocks in the order they were encoded.
  class Encoder
    # Never put in a table, here or by a proxy: an attacker who can add fields
    # of their own next to them could guess their values (RFC 7541, section 7.1.3).
    SENSITIVE = Set{"authorization", "proxy-authorization", "cookie", "set-cookie"}

    # Differ in almost every message: they would only push useful fields out.
    VOLATILE = Set{":path", "content-length", "etag", "last-modified", "age", "x-request-id", "content-range"}

    # The largest table worth keeping, whatever the peer allows.
    MAX_TABLE_SIZE = 4096

    # What there is to know about a name before its value is looked at. *index*
    # is its place in the static table or 0, *values* what it has there and
    # where: seven at most.
    private record Known, index = 0, values = [] of {String, Int32}, sensitive = false, volatile = false

    private ORDINARY = Known.new
    private KNOWN    = known(SENSITIVE, VOLATILE)

    protected def self.known(sensitive : Set(String), volatile : Set(String)) : Hash(String, Known)
      values = STATIC_TABLE.each_with_index(1).to_a.group_by(&.[0][0])
      (STATIC_NAMES.keys.to_set | sensitive | volatile).to_h do |name|
        found = values.fetch(name) { [] of { {String, String}, Int32 } }.map { |field, index| {field[1], index} }
        {name, Known.new(STATIC_NAMES.fetch(name, 0), found, sensitive.includes?(name), volatile.includes?(name))}
      end
    end

    getter table : DynamicTable

    # A header a handler sets has mostly the same strings each time: literals and
    # constants. What they became last time: *at* is where the field was added to
    # the table, or its place in the static one below zero.
    private record Seen, name : String, value : String, at : Int64

    # How many are remembered: a power of two.
    private SEEN = 64

    # From which response on: many connections send only a few, and have no use
    # for the memory.
    private WARM = 8

    # `rest` forgets them, and begins to count again.
    @seen : Slice(Seen?)?
    @blocks = 0

    @known : Hash(String, Known)
    # Where fields and names were last added to the table: the value of
    # `DynamicTable#inserted` after that.
    @fields = {} of {String, String} => Int64
    @names = {} of String => Int64
    # Table sizes to announce in the next block: the smallest since the last
    # one, and the current one.
    @smallest : Int32?

    def initialize(@max_table_size : Int32 = MAX_TABLE_SIZE, @huffman : Bool = true,
                   sensitive : Set(String) = SENSITIVE, volatile : Set(String) = VOLATILE)
      @table = DynamicTable.new(@max_table_size)
      standard = sensitive.same?(SENSITIVE) && volatile.same?(VOLATILE)
      @known = standard ? KNOWN : Encoder.known(sensitive, volatile)
    end

    # What the peer allows (its SETTINGS_HEADER_TABLE_SIZE).
    def limit=(limit : UInt32) : Nil
      size = Math.min(limit, @max_table_size.to_u32).to_i
      return if size == @table.max_size
      @smallest = Math.min(@smallest || size, size)
      @table.max_size = size
    end

    def encode(fields : Enumerable({String, String})) : Bytes
      io = IO::Memory.new(256)
      encode(io, fields)
      io.to_slice
    end

    def encode(io : IO, fields : Enumerable({String, String})) : Nil
      begin_block(io)
      fields.each { |name, value| field(io, name, value) }
    end

    # Writes the field that these very strings became the last time. False when
    # that is not known: `encode_new` has to follow.
    def repeat?(io : IO, name : String, value : String) : Bool
      seen = @seen.try(&.unsafe_fetch(slot(name, value)))
      return false unless seen && seen.name.same?(name) && seen.value.same?(value)
      index = seen.at < 0 ? -seen.at.to_i : position(seen.at)
      return false unless index
      HPACK.write_integer(io, 0x80_u8, 7, index)
      true
    end

    # Encodes a field, and remembers it by the strings a handler gave.
    def encode_new(io : IO, given_name : String, given_value : String, name : String, value : String) : Nil
      at = field(io, name, value)
      return unless at && @blocks > WARM
      seen = @seen ||= Slice(Seen?).new(SEEN, nil)
      seen[slot(given_name, given_value)] = Seen.new(given_name, given_value, at)
    end

    # Gives up memory that only makes it faster.
    def rest : Nil
      @seen = nil
      @blocks = 0
    end

    # Announces a new size of the table, if there is one, before the fields.
    def begin_block(io : IO) : Nil
      @blocks += 1 if @blocks <= WARM
      return unless smallest = @smallest
      HPACK.write_integer(io, 0x20_u8, 5, smallest)
      HPACK.write_integer(io, 0x20_u8, 5, @table.max_size) unless smallest == @table.max_size
      @smallest = nil
    end

    private def slot(name : String, value : String) : Int32
      (((name.object_id >> 4) ^ (value.object_id >> 5)) & (SEEN - 1)).to_i
    end

    # Returns where it is in the tables, if a later block may refer to it.
    private def field(io : IO, name : String, value : String) : Int64?
      # most fields have the value they had the last time
      latest = position(@names[name]?)
      if latest && @table[latest - STATIC_TABLE.size - 1]?.try(&.[1]) == value
        HPACK.write_integer(io, 0x80_u8, 7, latest)
        return @names[name]
      end

      known = @known[name]? || ORDINARY
      if index = find(known, name, value, latest)
        HPACK.write_integer(io, 0x80_u8, 7, index)
        return index <= STATIC_TABLE.size ? -index.to_i64 : @fields[{name, value}]
      end

      added = nil
      index = known.index > 0 ? known.index : latest || 0
      if known.sensitive
        HPACK.write_integer(io, 0x10_u8, 4, index)
      elsif known.volatile || HPACK.field_size(name, value) > @table.max_size
        HPACK.write_integer(io, 0x00_u8, 4, index)
      else
        HPACK.write_integer(io, 0x40_u8, 6, index)
        added = @table.inserted if remember(name, value)
      end
      string(io, name) if index == 0
      string(io, value)
      added
    end

    # The index of a field that is in one of the tables, value and all. None of
    # its name is in the dynamic one if there is no *latest*.
    private def find(known : Known, name : String, value : String, latest : Int32?) : Int32?
      return if known.sensitive
      known.values.each { |static, index| return index if static == value }
      position(@fields[{name, value}]?) if latest
    end

    private def remember(name : String, value : String) : Bool
      return false unless @table.add(name, value)
      @fields[{name, value}] = @table.inserted
      @names[name] = @table.inserted
      return true unless @fields.size > 2 * @table.size + 16
      # entries leave the table without a word: forget them now and then
      oldest = @table.inserted - @table.size
      @fields.reject! { |_, at| at <= oldest }
      @names.reject! { |_, at| at <= oldest }
      true
    end

    # The index of the entry added as the *at*-th, if it is still in the table.
    private def position(at : Int64?) : Int32?
      return unless at
      age = @table.inserted - at
      (STATIC_TABLE.size + 1 + age).to_i if age < @table.size
    end

    private def string(io : IO, text : String) : Nil
      if @huffman && (size = Huffman.encoded_size(text)) <= text.bytesize
        HPACK.write_integer(io, 0x80_u8, 7, size)
        Huffman.encode(io, text)
      else
        HPACK.write_integer(io, 0x00_u8, 7, text.bytesize)
        io.write(text.to_slice)
      end
    end
  end
end
