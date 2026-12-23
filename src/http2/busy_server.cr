# For a server that is busy on several cores: `require "http2/busy_server"`.
#
# Crystal's garbage collector works with a thread for each core. Each time one of
# them is out of small objects, all the others that allocate wait in line for
# more, and a server that answers small requests on several threads does little
# else. With one thread the collector takes another way, where they rarely meet.
# This does that for the whole program, and lets its memory start 64 MiB larger,
# so that it has to be collected less often.
#
# The price: each collection takes longer when much is in use. As measured on four
# cores, all threads stood still for 1.7 ms instead of 0.9 with 6 MB in use, 16
# instead of 5 with 50 MB, and 136 instead of 40 with 400 MB.
#
# The environment has the last word: `GC_MARKERS` says how many threads, and
# `GC_INITIAL_HEAP_SIZE` how large to start.
{% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:win32) %}
  lib LibGC
    fun http2_set_markers_count = GC_set_markers_count(UInt32)
    fun http2_expand_heap = GC_expand_hp(LibC::SizeT) : LibC::Int
  end

  module GC
    # :nodoc:
    def self.init : Nil
      # comes too late once it has started; `GC_MARKERS` counts for more
      LibGC.http2_set_markers_count(1)
      previous_def
      LibGC.http2_expand_heap(LibC::SizeT.new(67_108_864)) if LibC.getenv("GC_INITIAL_HEAP_SIZE").null?
    end
  end
{% end %}
