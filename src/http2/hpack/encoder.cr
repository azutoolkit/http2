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
      if smallest = @smallest
        HPACK.write_integer(io, 0x20_u8, 5, smallest)
        HPACK.write_integer(io, 0x20_u8, 5, @table.max_size) unless smallest == @table.max_size
        @smallest = nil
      end
      fields.each { |name, value| field(io, name, value) }
    end

    private def field(io : IO, name : String, value : String) : Nil
      # most fields have the value they had the last time
      latest = position(@names[name]?)
      if latest && @table[latest - STATIC_TABLE.size - 1]?.try(&.[1]) == value
        return HPACK.write_integer(io, 0x80_u8, 7, latest)
      end

      known = @known[name]? || ORDINARY
      if index = find(known, name, value, latest)
        return HPACK.write_integer(io, 0x80_u8, 7, index)
      end

      index = known.index > 0 ? known.index : latest || 0
      if known.sensitive
        HPACK.write_integer(io, 0x10_u8, 4, index)
      elsif known.volatile || HPACK.field_size(name, value) > @table.max_size
        HPACK.write_integer(io, 0x00_u8, 4, index)
      else
        HPACK.write_integer(io, 0x40_u8, 6, index)
        remember(name, value)
      end
      string(io, name) if index == 0
      string(io, value)
    end

    # The index of a field that is in one of the tables, value and all. None of
    # its name is in the dynamic one if there is no *latest*.
    private def find(known : Known, name : String, value : String, latest : Int32?) : Int32?
      return if known.sensitive
      known.values.each { |static, index| return index if static == value }
      position(@fields[{name, value}]?) if latest
    end

    private def remember(name : String, value : String) : Nil
      return unless @table.add(name, value)
      @fields[{name, value}] = @table.inserted
      @names[name] = @table.inserted
      return unless @fields.size > 2 * @table.size + 16
      # entries leave the table without a word: forget them now and then
      oldest = @table.inserted - @table.size
      @fields.reject! { |_, at| at <= oldest }
      @names.reject! { |_, at| at <= oldest }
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
