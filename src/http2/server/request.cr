require "http/request"

module HTTP2
  class Server
    # The standard library's request. A subclass, because `HTTP::Request#version=`
    # takes the versions of HTTP/1 only.
    class Request < HTTP::Request
      # :nodoc:
      def self.new(head : Message::Request, body : IO?) : Request
        request = new(head.method, head.resource, head.headers, body)
        request.use_http2
        request
      end

      protected def use_http2 : Nil
        @version = "HTTP/2.0"
      end
    end
  end
end
