module HTTP2::HPACK
  # What a field counts for beyond its name and value (RFC 7541, section 4.1).
  FIELD_OVERHEAD = 32

  def self.field_size(name : String, value : String) : Int32
    name.bytesize + value.bytesize + FIELD_OVERHEAD
  end

  # The last fields added, newest first, within a size (RFC 7541, section 2.3.2).
  class DynamicTable
    getter max_size : Int32
    # The sum of the entries' sizes.
    getter bytesize = 0
    # Entries ever added.
    getter inserted = 0_i64

    @entries = Deque({String, String}).new

    def initialize(@max_size : Int32)
    end

    def size : Int32
      @entries.size
    end

    # The entry at *index*, 0 being the newest.
    def []?(index : Int32) : {String, String}?
      @entries[index]? if index >= 0
    end

    # Adds a field. One larger than the table empties it, and is not added.
    def add(name : String, value : String) : Bool
      size = HPACK.field_size(name, value)
      evict(@max_size - size)
      return false if size > @max_size
      @entries.unshift({name, value})
      @bytesize += size
      @inserted += 1
      true
    end

    def max_size=(@max_size : Int32) : Int32
      evict(@max_size)
      @max_size
    end

    def to_a : Array({String, String})
      @entries.to_a
    end

    private def evict(room : Int32) : Nil
      while @bytesize > room && (entry = @entries.pop?)
        @bytesize -= HPACK.field_size(*entry)
      end
    end
  end
end
