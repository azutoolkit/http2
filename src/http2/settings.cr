require "./flow"
require "./frame"

module HTTP2
  # What the peer allows this endpoint (RFC 9113, section 6.5.2).
  class PeerSettings
    HEADER_TABLE_SIZE      = 0x1_u16
    ENABLE_PUSH            = 0x2_u16
    MAX_CONCURRENT_STREAMS = 0x3_u16
    INITIAL_WINDOW_SIZE    = 0x4_u16
    MAX_FRAME_SIZE         = 0x5_u16
    MAX_HEADER_LIST_SIZE   = 0x6_u16
    # RFC 9218, section 2.1
    NO_RFC7540_PRIORITIES = 0x9_u16

    getter header_table_size = 4096_u32
    getter initial_window_size : Int64 = Flow::DEFAULT_WINDOW.to_i64
    getter max_frame_size : Int32 = Frame::DEFAULT_MAX_SIZE

    # Takes one setting. Unknown ones are ignored.
    def apply(id : UInt16, value : UInt32) : Nil
      case id
      when HEADER_TABLE_SIZE
        @header_table_size = value
      when ENABLE_PUSH
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "SETTINGS_ENABLE_PUSH is #{value}") if value > 1
      when NO_RFC7540_PRIORITIES
        raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "SETTINGS_NO_RFC7540_PRIORITIES is #{value}") if value > 1
      when INITIAL_WINDOW_SIZE
        raise ConnectionError.new(ErrorCode::FLOW_CONTROL_ERROR, "SETTINGS_INITIAL_WINDOW_SIZE is #{value}") if value > Flow::MAX_WINDOW
        @initial_window_size = value.to_i64
      when MAX_FRAME_SIZE
        unless Frame::DEFAULT_MAX_SIZE <= value <= 0xff_ffff
          raise ConnectionError.new(ErrorCode::PROTOCOL_ERROR, "SETTINGS_MAX_FRAME_SIZE is #{value}")
        end
        @max_frame_size = value.to_i
      end
    end
  end
end
