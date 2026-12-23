module HTTP2
  # A lock for what is needed several times for each request. Whether a fiber
  # takes it twice, or gives back that of another, is only checked in programs built
  # without `--release`: to ask which fiber runs costs more than the lock.
  # :nodoc:
  def self.lock : Mutex
    {% if flag?(:release) %} Mutex.new(:unchecked) {% else %} Mutex.new {% end %}
  end
end
