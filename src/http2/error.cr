module HTTP2
  # RFC 9113, section 7.
  enum ErrorCode : UInt32
    NO_ERROR            = 0x0
    PROTOCOL_ERROR      = 0x1
    INTERNAL_ERROR      = 0x2
    FLOW_CONTROL_ERROR  = 0x3
    SETTINGS_TIMEOUT    = 0x4
    STREAM_CLOSED       = 0x5
    FRAME_SIZE_ERROR    = 0x6
    REFUSED_STREAM      = 0x7
    CANCEL              = 0x8
    COMPRESSION_ERROR   = 0x9
    CONNECT_ERROR       = 0xa
    ENHANCE_YOUR_CALM   = 0xb
    INADEQUATE_SECURITY = 0xc
    HTTP_1_1_REQUIRED   = 0xd
  end

  class Error < Exception
    getter code : ErrorCode

    def initialize(@code : ErrorCode, message : String)
      super(message)
    end
  end

  # The connection can't go on: GOAWAY.
  class ConnectionError < Error
  end

  # One stream can't go on: RST_STREAM. The others don't notice.
  class StreamError < Error
    getter stream_id : UInt32

    def initialize(@stream_id : UInt32, code : ErrorCode, message : String)
      super(code, message)
    end
  end
end
