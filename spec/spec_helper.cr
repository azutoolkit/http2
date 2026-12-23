require "spec"
require "../src/http2"

# On one thread, unless it is told how many.
Fiber::ExecutionContext.default.resize(Fiber::ExecutionContext.default_workers_count) if ENV["CRYSTAL_WORKERS"]?
