require "http/request"

module HTTP2
  class Server
    # The standard library's request. A subclass, because `HTTP::Request#version=`
    # takes the versions of HTTP/1 only.
    class Request < HTTP::Request
      # :nodoc:
      def self.new(head : Message::Request, body : IO?, remote_address : Socket::Address?, local_address : Socket::Address?) : Request
        # without *internal* it would copy the headers: nothing else reads them
        # from here on
        request = new(head.method, head.resource, head.headers, body, internal: nil)
        request.received_over_http2(remote_address, local_address)
        request
      end

      # Without a `URI`, which most handlers need for nothing else, when the target
      # is just a path and was not changed.
      def path : String
        return super if @uri || !@resource.starts_with?('/') || @resource.to_slice.any? { |byte| byte.in?('?'.ord, '#'.ord) }
        @resource
      end

      # Handlers may read the addresses here or in the context, as in HTTP/1.
      protected def received_over_http2(@remote_address, @local_address) : Nil
        @version = "HTTP/2.0"
      end
    end
  end
end
