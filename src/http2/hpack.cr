module HTTP2
  # Header compression for HTTP/2 (RFC 7541).
  module HPACK
    # A header block, or a string in it, that can't be decoded.
    class Error < Exception
    end
  end
end

require "./hpack/static_table"
require "./hpack/huffman"
require "./hpack/integer"
require "./hpack/dynamic_table"
require "./hpack/decoder"
require "./hpack/encoder"
