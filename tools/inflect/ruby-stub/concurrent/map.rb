# GEM STUB for tools/inflectdistill.lua (concurrent-ruby is not installed): ActiveSupport's Inflections caches its
# per-locale instances in a Concurrent::Map; a Hash serves the distiller's single thread. No ActiveSupport code is
# replaced — the inflection logic that runs is the checkout's own.
module Concurrent
  class Map < Hash
    def compute_if_absent(k) = key?(k) ? self[k] : (self[k] = yield)
  end
end
