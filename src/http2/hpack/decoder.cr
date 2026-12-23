module HTTP2::HPACK
  # Decodes the header blocks of one direction of a connection (RFC 7541,
  # section 3). Blocks must be decoded in the order they were sent, every one of
  # them: each may change the dynamic table.
  class Decoder
    # A header block decoded. When the fields count for more than the limit
    # they are left out, and `too_large?` is true.
    record Block, fields : Array({String, String}), too_large : Bool do
      def too_large? : Bool
        too_large
      end
    end

    getter table : DynamicTable

    # *max_table_size* is what this endpoint announced
    # (SETTINGS_HEADER_TABLE_SIZE): the encoder chooses up to that.
    def initialize(@max_table_size : Int32 = 4096)
      @table = DynamicTable.new(@max_table_size)
    end

    # Decodes *block*, whose fields may count for *max_size* bytes: each for its
    # name, its value and 32 bytes. They are put into *fields*, which is emptied
    # first, so that one list can do for many blocks.
    #
    # Raises `Error` when it is not a valid header block; the connection is lost.
    def decode(block : Bytes, max_size : Int32 = Int32::MAX, fields = Array({String, String}).new(12)) : Block
      reader = Reader.new(block)
      fields.clear
      size = 0_i64
      started = false

      until reader.done?
        byte = reader.peek
        if byte & 0xe0 == 0x20
          raise Error.new("table size update after a field") if started
          resize(reader.integer(5))
          next
        end
        started = true

        name, value = field(pointerof(reader), byte)
        size += HPACK.field_size(name, value)
        if size > max_size
          # nothing more is kept, but the table must follow the encoder's
          fields.clear
        else
          fields << {name, value}
        end
      end

      Block.new(fields, size > max_size)
    end

    private def field(reader : Reader*, byte : UInt8) : {String, String}
      if byte & 0x80 != 0
        return entry(reader.value.integer(7))
      end

      indexed = byte & 0x40 != 0
      index = reader.value.integer(indexed ? 6 : 4)
      name = index == 0 ? reader.value.string : entry(index)[0]
      value = reader.value.string
      @table.add(name, value) if indexed
      {name, value}
    end

    private def entry(index : Int32) : {String, String}
      raise Error.new("index 0") if index == 0
      STATIC_TABLE[index - 1]? || @table[index - 1 - STATIC_TABLE.size]? || raise Error.new("index #{index} is in neither table")
    end

    private def resize(size : Int32) : Nil
      raise Error.new("table size #{size} is above the limit") if size > @max_table_size
      @table.max_size = size
    end
  end
end
