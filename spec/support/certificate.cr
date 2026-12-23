require "file_utils"
require "openssl"

# A certificate for the specs, made once.
module Certificate
  class_getter context : OpenSSL::SSL::Context::Server { make }

  private def self.make : OpenSSL::SSL::Context::Server
    directory = File.join(Dir.tempdir, "http2-spec-#{Random.rand(UInt32)}")
    Dir.mkdir(directory)
    key, certificate = File.join(directory, "key.pem"), File.join(directory, "cert.pem")
    status = Process.run("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost", "-days", "1", "-keyout", key, "-out", certificate])
    raise "openssl failed" unless status.success?
    OpenSSL::SSL::Context::Server.new.tap do |context|
      context.certificate_chain = certificate
      context.private_key = key
      # weak suites, to see them refused
      context.ciphers = "ALL:@SECLEVEL=0"
    end
  ensure
    FileUtils.rm_rf(directory) if directory
  end
end
