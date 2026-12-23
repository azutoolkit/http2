require "http/request"

module HTTP2
  class Server
    # The standard library's request. A subclass, because `HTTP::Request#version=`
    # takes the versions of HTTP/1 only.
    class Request < HTTP::Request
      # Whether other requests have the same headers, until somebody may change them.
      @shares_headers = true

      # Not with what the class above does: all of it was checked. Handlers may
      # read the addresses here or in the context, as in HTTP/1.
      # :nodoc:
      def initialize(head : Message::Request, @body : IO?, @remote_address : Socket::Address?, @local_address : Socket::Address?)
        @method = head.method
        @resource = head.resource
        @headers = head.headers
        @version = "HTTP/2.0"
      end

      def headers : HTTP::Headers
        if @shares_headers
          @headers = Message.copy(@headers)
          @shares_headers = false
        end
        @headers
      end

      def headers=(@headers : HTTP::Headers) : HTTP::Headers
        @shares_headers = false
        @headers
      end

      # Without a `URI`, which most handlers need for nothing else, when the target
      # is just a path and was not changed.
      def path : String
        return super if @uri || !@resource.starts_with?('/') || @resource.to_slice.any? { |byte| byte.in?('?'.ord, '#'.ord) }
        @resource
      end
    end
  end
end
