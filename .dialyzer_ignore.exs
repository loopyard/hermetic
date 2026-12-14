[
  # False positive: reap/2 threads a MapSet through a recursive receive
  # loop, and Dialyzer (OTP 27+) merges MapSet.new()'s empty-map form of
  # :sets with its tuple form, then calls the merged value "not opaque".
  # Only MapSet's own functions touch it; nothing looks inside.
  {"lib/hermetic/peer.ex", :call_with_opaque},
  {"lib/hermetic/peer.ex", :call_without_opaque}
]
