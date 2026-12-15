defmodule Hermetic.Canonical do
  @moduledoc false
  # One byte string for one term, the same on every OTP release.
  #
  # Fingerprints and handshake proofs hash a term, and both sides must get
  # the same bytes. `:erlang.term_to_binary(term, [:deterministic])` only
  # promises that within one OTP release; a relay and a server upgraded at
  # different times could disagree, and refuse each other with the right
  # contract and the right secret. This encoding is Hermetic's own and does
  # not change: a tag, a length where there is one, then the contents, with
  # map keys in a fixed order.
  #
  # It encodes what contracts and hellos are made of: atoms, integers,
  # floats, binaries, lists, tuples and maps.

  @spec encode(term()) :: binary()
  def encode(term), do: IO.iodata_to_binary(iodata(term))

  defp iodata(a) when is_atom(a), do: tagged(?a, Atom.to_string(a))
  defp iodata(i) when is_integer(i), do: tagged(?i, Integer.to_string(i))
  defp iodata(f) when is_float(f), do: [?f, <<f::float-64>>]
  defp iodata(b) when is_binary(b), do: tagged(?b, b)
  defp iodata(l) when is_list(l), do: [?l, size(length(l)) | Enum.map(l, &iodata/1)]

  defp iodata(t) when is_tuple(t),
    do: [?t, size(tuple_size(t)) | t |> Tuple.to_list() |> Enum.map(&iodata/1)]

  defp iodata(m) when is_map(m) and not is_struct(m) do
    pairs = m |> Enum.map(fn {k, v} -> {encode(k), iodata(v)} end) |> Enum.sort()
    [?m, size(map_size(m)) | Enum.map(pairs, fn {k, v} -> [k, v] end)]
  end

  defp iodata(other),
    do: raise(ArgumentError, "Hermetic.Canonical cannot encode #{inspect(other)}")

  defp tagged(tag, bytes), do: [tag, size(byte_size(bytes)), bytes]

  # A size is 32 bits. One that doesn't fit is refused, not wrapped: two
  # terms 4 GB apart in size would otherwise share their bytes. (Lean
  # found this, proving that no two terms do: laws/.)
  @sizes 0x100000000
  defp size(n) when n < @sizes, do: <<n::32>>

  defp size(n) do
    raise ArgumentError,
          "Hermetic.Canonical cannot encode a size of " <>
            Integer.to_string(n) <> ": 32 bits at most"
  end
end
