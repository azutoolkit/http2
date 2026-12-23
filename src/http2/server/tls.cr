require "openssl"
require "../signal"
require "./memory"

lib LibCrypto
  {% unless LibCrypto.has_method?(:err_clear_error) %}
    fun err_clear_error = ERR_clear_error
  {% end %}
end

lib LibSSL
  {% unless LibSSL.has_method?(:ssl_set_shutdown) %}
    fun ssl_set_shutdown = SSL_set_shutdown(handle : SSL, mode : Int)
  {% end %}
end

module HTTP2
  class Server
    # A TLS connection that one fiber reads while another one writes.
    #
    # OpenSSL allows only one call at a time on a connection, and the standard
    # library's socket waits for the network inside of them: a second fiber then
    # finds the connection in the middle of something, and on another thread
    # that corrupts memory. Here OpenSSL works on bytes in memory, under a lock,
    # and the waiting is done outside.
    #
    # Takes over a socket after its handshake, until `finish`.
    # :nodoc:
    class Tls
      # Asks OpenSSL to come back when there is more to read.
      private RETRY_READ = 0x01 | 0x08
      private RETRY_MASK = 0x0f
      # Both sides said that they send no more.
      private SHUT = 3

      # The client can only use a record once all of it is there. TCP begins
      # slowly, with some 14 KB until the client has answered, so that a large
      # record takes a round trip more than its first bytes. Until this much was
      # sent, a record fits in one packet; then its size is that of a frame,
      # which costs less.
      EARLY_SIZE   = 65_536
      SMALL_RECORD =   1300
      LARGE_RECORD = 16_384

      # The memory for what comes from the network: at first, and for a client
      # that sends much.
      SMALLEST_BUFFER =   2048
      LARGEST_BUFFER  = 32_768

      # How large a record gets (`SSL_set_max_send_fragment`), and from what size
      # on data is split (`SSL_set_split_send_fragment`): lowered with the first,
      # but not raised with it.
      private SET_MAX_SEND_FRAGMENT   =  52
      private SET_SPLIT_SEND_FRAGMENT = 125

      # OpenSSL's way to the bytes in memory.
      private METHOD = begin
        type = LibCrypto.BIO_get_new_index
        raise OpenSSL::Error.new("BIO_get_new_index") if type == -1
        method = LibCrypto.BIO_meth_new(type | LibCrypto::BIO_TYPE_SOURCE_SINK, "HTTP/2 connection")
        raise OpenSSL::Error.new("BIO_meth_new") if method.null?
        LibCrypto.BIO_meth_set_create(method, ->Tls.on_create(LibCrypto::Bio*))
        LibCrypto.BIO_meth_set_destroy(method, ->Tls.on_destroy(LibCrypto::Bio*))
        LibCrypto.BIO_meth_set_ctrl(method, ->Tls.on_control(LibCrypto::Bio*, LibCrypto::Int, LibCrypto::Long, Void*))
        LibCrypto.BIO_meth_set_read(method, ->Tls.on_read(LibCrypto::Bio*, LibCrypto::Char*, LibCrypto::Int))
        LibCrypto.BIO_meth_set_write(method, ->Tls.on_write(LibCrypto::Bio*, LibCrypto::Char*, LibCrypto::Int))
        method
      end

      def self.on_create(bio : LibCrypto::Bio*) : LibCrypto::Int
        LibCrypto.BIO_set_init(bio, 1)
        1
      end

      def self.on_destroy(bio : LibCrypto::Bio*) : LibCrypto::Int
        1
      end

      def self.on_control(bio : LibCrypto::Bio*, command : LibCrypto::Int, number : LibCrypto::Long, pointer : Void*) : LibCrypto::Long
        LibCrypto::Long.new(command == LibCrypto::CTRL_FLUSH ? 1 : 0)
      end

      def self.on_read(bio : LibCrypto::Bio*, buffer : LibCrypto::Char*, size : LibCrypto::Int) : LibCrypto::Int
        LibCrypto.BIO_clear_flags(bio, RETRY_MASK)
        data = LibCrypto.BIO_get_data(bio)
        return 0 if data.null?
        count = data.as(Tls).supply(Slice.new(buffer, size))
        LibCrypto.BIO_set_flags(bio, RETRY_READ) if count < 0
        count
      end

      def self.on_write(bio : LibCrypto::Bio*, buffer : LibCrypto::Char*, size : LibCrypto::Int) : LibCrypto::Int
        LibCrypto.BIO_clear_flags(bio, RETRY_MASK)
        data = LibCrypto.BIO_get_data(bio)
        data.as(Tls).accept(Slice.new(buffer, size)) unless data.null?
        size
      end

      @io : IO
      @ssl : LibSSL::SSL
      @bio : LibCrypto::Bio*
      # What came from the network is read into this: nothing more is, while
      # OpenSSL did not take all of it.
      @buffer = Bytes.empty
      @incoming = Bytes.empty
      @ended = false
      # What OpenSSL made for the network, and memory to swap it with while it
      # is sent.
      @outgoing = IO::Memory.new
      @spare = IO::Memory.new
      # Whether a write waits for something the client has to send, and the
      # signal that it may try again.
      @starved = false
      # What is left to send in small records.
      @early = EARLY_SIZE
      @record_size = LARGE_RECORD
      @fed = Signal.new
      @finished = false

      # Nil for a socket that can't be taken over, as the kernel does its
      # encryption (`OpenSSL::SSL::Options::ENABLE_KTLS`).
      def self.new?(socket : OpenSSL::SSL::Socket) : Tls?
        bio = socket.@bio.to_reference
        new(socket) unless bio.ktls_send? || bio.ktls_recv?
      end

      def initialize(@socket : OpenSSL::SSL::Socket)
        @io = @socket.@bio.to_reference.io
        @ssl = @socket.@ssl
        @mutex = Mutex.new
        @bio = LibCrypto.BIO_new(METHOD)
        raise OpenSSL::Error.new("BIO_new") if @bio.null?
        LibCrypto.BIO_set_data(@bio, self.as(Void*))
        # frees the one before, and this one with the connection
        LibSSL.ssl_set_bio(@ssl, @bio, @bio)
      end

      # Reads what there is, and waits when there is nothing. Returns 0 at the end.
      def read(slice : Bytes) : Int32
        # what was read before this took over
        return @socket.read(slice) unless @socket.@in_buffer_rem.empty?
        loop do
          count = @mutex.synchronize { decrypt(slice).tap { feed_writer } }
          return count if count
          receive
        end
      end

      # Sends *slice*. It may wait.
      def write(slice : Bytes) : Nil
        until slice.empty?
          count = @mutex.synchronize { encrypt(slice) }
          flush
          count ? (slice += count) : wait_for_client
        end
      end

      # Sends what OpenSSL made.
      def flush : Nil
        bytes = @mutex.synchronize do
          return if @outgoing.size == 0
          @outgoing, @spare = @spare, @outgoing
          @spare
        end
        begin
          @io.write(bytes.to_slice)
          @io.flush
        ensure
          bytes.clear
        end
      end

      # Gives up the memory it keeps to use again. For the fiber that reads.
      def rest_reading : Nil
        @mutex.synchronize { @buffer = @incoming = Bytes.empty if @incoming.empty? }
      end

      # The same for the fiber that writes.
      def rest_writing : Nil
        @mutex.synchronize do
          # TCP begins slowly again after a pause
          @early = EARLY_SIZE
          @outgoing = IO::Memory.new if @outgoing.size == 0
          @spare = IO::Memory.new
        end
      end

      # Tells the client that nothing more comes, and lets go of the socket:
      # closing it does not wait for an answer.
      def finish : Nil
        @mutex.synchronize do
          return if @finished
          @finished = true
          LibCrypto.err_clear_error
          LibSSL.ssl_shutdown(@ssl)
          LibSSL.ssl_set_shutdown(@ssl, SHUT)
          LibCrypto.BIO_set_data(@bio, Pointer(Void).null)
        end
        flush
      end

      # -------------------------------------------- called with the lock held

      # Nil when OpenSSL needs more from the network.
      private def decrypt(slice : Bytes) : Int32?
        raise IO::Error.new("Closed stream") if @finished
        LibCrypto.err_clear_error
        count = LibSSL.ssl_read(@ssl, slice.to_unsafe, slice.size)
        return count if count > 0
        case LibSSL.ssl_get_error(@ssl, count)
        when .zero_return?             then 0
        when .want_read?, .want_write? then @ended ? 0 : nil
        else
          error = OpenSSL::SSL::Error.new(@ssl, count, "SSL_read")
          raise error unless error.underlying_eof?
          0
        end
      end

      # Nil when OpenSSL has to read something first.
      private def encrypt(slice : Bytes) : Int32?
        raise IO::Error.new("Closed stream") if @finished
        slice = slice[0, Math.min(slice.size, @early)] if @early > 0
        self.record_size = @early > 0 ? SMALL_RECORD : LARGE_RECORD
        LibCrypto.err_clear_error
        count = LibSSL.ssl_write(@ssl, slice.to_unsafe, slice.size)
        if count > 0
          @early -= count if @early > 0
          return count
        end
        raise OpenSSL::SSL::Error.new(@ssl, count, "SSL_write") if @ended || !LibSSL.ssl_get_error(@ssl, count).want_read?
        @starved = true
        nil
      end

      private def record_size=(size : Int32) : Nil
        return if size == @record_size
        @record_size = size
        LibSSL.ssl_ctrl(@ssl, SET_MAX_SEND_FRAGMENT, size, nil)
        LibSSL.ssl_ctrl(@ssl, SET_SPLIT_SEND_FRAGMENT, size, nil)
      end

      private def feed_writer : Nil
        return unless @starved
        @starved = false
        @fed.give
      end

      # OpenSSL reads. Returns -1 when there is nothing yet.
      protected def supply(slice : Bytes) : Int32
        return @ended ? 0 : -1 if @incoming.empty?
        count = Math.min(slice.size, @incoming.size)
        @incoming[0, count].copy_to(slice)
        @incoming += count
        count
      end

      # OpenSSL writes.
      protected def accept(slice : Bytes) : Nil
        @outgoing.write(slice)
      end

      # ------------------------------------------------------- the waiting

      # Waits for more from the network. Only the fiber that reads comes here.
      private def receive : Nil
        return unless @mutex.synchronize { @incoming.empty? }
        if @buffer.empty?
          @buffer, count = Memory.after_read(SMALLEST_BUFFER) { |first| @io.read(first) }
        else
          count = @io.read(@buffer)
        end
        incoming = @buffer[0, count]
        # there may be more than it can hold
        @buffer = Memory.bytes(@buffer.size * 2) if count == @buffer.size && 0 < count < LARGEST_BUFFER
        @mutex.synchronize do
          @incoming = incoming
          @ended = count == 0
        end
      end

      private def wait_for_client : Nil
        @fed.wait(@socket.write_timeout || 30.seconds, "Write timed out")
      end
    end
  end
end
