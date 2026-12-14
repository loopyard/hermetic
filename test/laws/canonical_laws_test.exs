defmodule Hermetic.CanonicalLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Canonical

  @moduletag timeout: :infinity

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
end
