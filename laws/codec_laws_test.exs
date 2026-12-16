# Lean laws (through Lynx) for what Hermetic.Codec does with incoming data.
# Proofs are in codec_lean/CodecLemmas.lean.
#
# What is proved:
#   * plain?/2, the check every message, reply and hello passes before it
#     is sent or handed to a handler, returns a boolean for ANY term and
#     any integer depth: it never raises, whatever a peer sends (B4).
#
# What is left out:
#   * What `true` implies. That a term plain?/2 takes holds no process id,
#     reference, port, function, struct or improper list, and is at most
#     `depth` deep, is tested (test/codec_test.exs, test/fuzz_test.exs),
#     not proved.
#   * message/1, say/1, name/1, named/1 and hello/1, which call plain?/2
#     at depth 16 or read no more of the term than its first element:
#     tested.
#
# plain?/2 walks a map by its iterator and a tuple by index, so Lean can't
# see by itself that it ends: it is translated as a partial fixpoint, and
# the law, proved by induction on the term, is what says it ends on every
# term.

defmodule Hermetic.CodecLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Codec

  @moduletag timeout: :infinity

  laws "codec" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Stream.Reducers.zip_with/2)
    cutoff(&Range.to_list/1)
    postlude("codec_lean")

    # plain?/2 walks a map by its iterator and a tuple by index, which Lean
    # can't see get smaller: the walk is a partial fixpoint, and the law
    # below is what says it always ends.
    termination_suffix(&Codec.plain?/2, ~LEAN"partial_fixpoint", recur: true)

    # B4
    law(plain_total(v, depth),
      requires: is_integer(depth),
      ensures: is_boolean(Codec.plain?(v, depth)),
      proof: ~LEAN"""
      exact t_plain_total v depth requires
      """
    )
  end
end
