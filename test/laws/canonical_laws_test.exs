defmodule Hermetic.CanonicalLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Canonical

  @moduletag timeout: :infinity

  # D, the terms Canonical.encode/1 is for, with every size it writes
  # (bytes of an atom, digits of an integer, bytes of a binary, elements
  # of a list or tuple, entries of a map) under 2^32, nested inside at
  # most `length(room)` lists, tuples and maps. (`room` is a list so that
  # Lean sees it shrink; every term fits some room.)
  @sizes 0x100000000
  def encodable?(t, _room) when is_atom(t), do: byte_size(Atom.to_string(t)) < @sizes
  def encodable?(t, _room) when is_integer(t), do: byte_size(Integer.to_string(t)) < @sizes
  def encodable?(t, _room) when is_float(t), do: true
  def encodable?(t, _room) when is_binary(t), do: byte_size(t) < @sizes
  def encodable?(t, [_ | room]) when is_list(t), do: encodable_list?(t, 0, room)

  def encodable?(t, [_ | room]) when is_tuple(t),
    do: encodable_list?(Tuple.to_list(t), 0, room)

  def encodable?(t, [_ | room]) when is_map(t) and not is_struct(t),
    do: encodable_pairs?(:maps.to_list(t), 0, room)

  def encodable?(_, _), do: false

  def encodable_list?([], n, _room), do: n < @sizes

  def encodable_list?([x | rest], n, room),
    do: encodable?(x, room) and encodable_list?(rest, n + 1, room)

  def encodable_list?(_, _, _), do: false

  def encodable_pairs?([], n, _room), do: n < @sizes

  def encodable_pairs?([{k, v} | rest], n, room),
    do: encodable?(k, room) and encodable?(v, room) and encodable_pairs?(rest, n + 1, room)

  def encodable_pairs?(_, _, _), do: false

  laws "canonical sanity" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Stream.Reducers.zip_with/2)
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)

    law(integer_is_not_float,
      ensures: Canonical.encode(1) != Canonical.encode(1.0),
      proof: ~LEAN"""
      refine ⟨0, fun depth _ => ?_⟩
      simp [Lynx.apply, «integer_is_not_float:ensures/0», Elixir.Hermetic.Canonical.«encode/1»,
        Elixir.Hermetic.Canonical.«iodata/1»]
      rfl
      """
    )

    law(atom_is_not_binary,
      ensures: Canonical.encode(:a) != Canonical.encode("a"),
      proof: ~LEAN"""
      refine ⟨0, fun depth _ => ?_⟩
      simp [Lynx.apply, «atom_is_not_binary:ensures/0», Elixir.Hermetic.Canonical.«encode/1»,
        Elixir.Hermetic.Canonical.«iodata/1»]
      rfl
      """
    )

    law(empty_containers_differ,
      ensures:
        Canonical.encode([]) != Canonical.encode({}) and
          Canonical.encode({}) != Canonical.encode(%{}) and
          Canonical.encode([]) != Canonical.encode(%{}),
      proof: ~LEAN"""
      refine ⟨0, fun depth _ => ?_⟩
      simp [Lynx.apply, «empty_containers_differ:ensures/0», Elixir.Hermetic.Canonical.«encode/1»,
        Elixir.Hermetic.Canonical.«iodata/1», Elixir.Enum.«map/2», Elixir.Enum.«-map/2-lists^map/1-/2»,
        Elixir.Enum.«sort/1», Erlang.erlang.«is_list/1», Erlang.erlang.«is_function/2», Lynx.Except.tryWith,
        Erlang.erlang.«tuple_to_list/1», Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_size/1»,
        Erlang.erlang.«tuple_size/1», Erlang.erlang.«length/1», Lynx.Term.getMapKeys, Lynx.Term.mapLookup,
        Erlang.maps.«fold/3», Erlang.lists.«reverse/1», Erlang.lists.«sort/1», Lynx.Term.properList?,
        Lynx.Term.sort, Lynx.Term.sortLevels]
      rfl
      """
    )
  end

  laws "canonical injective" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Stream.Reducers.zip_with/2)
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    postlude("canonical_lean")

    # A2, the half that returns: every term of D encodes to a binary.
    law(encode_total(t, room),
      requires: encodable?(t, room),
      ensures: is_binary(Canonical.encode(t)),
      proof: ~LEAN"exact t_encode_total t room canonical_t requires"
    )

    # A1: no two terms of D share an encoding.
    law(encode_injective(a, b, room),
      requires: encodable?(a, room) and encodable?(b, room),
      ensures: Canonical.encode(a) != Canonical.encode(b) or a === b,
      proof: ~LEAN"exact t_encode_injective a b room canonical_a canonical_b requires"
    )
  end
end
