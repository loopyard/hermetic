defmodule Hermetic.Round8Test do
  @moduledoc """
  Round 8: the round 7 hardening commit (05e6c13). Each test tagged
  `@tag :red` fails against 05e6c13 and names a bug.
  """
  use ExUnit.Case, async: true

  defp contract(body, opts) do
    name = :"Elixir.Hermetic.Round8Test.C#{System.unique_integer([:positive])}"

    [{module, _}] =
      Code.compile_string("""
      defmodule #{inspect(name)} do
        use Hermetic.Contract, #{opts}
        #{body}
      end
      """)

    module
  end

  @cast "cast :note, [n: :integer], from: :client"

  # Scenario: pins with a keyword list inside a map (or a tuple, or a plain
  # list): `pins: [units: %{money: [currency: :usd, scale: 2]}]` and the
  # same with `[scale: 2, currency: :usd]`. sorted_keywords/1 recurses only
  # through keyword values; it stops at the first map, tuple or non-keyword
  # list, so the keyword list under it is digested as written. The comment
  # in __before_compile__ says pins "mean the same in any order, at any
  # depth".
  # Impact: different pins refuse the whole connection
  # (:contract_mismatch); two builds that only reordered a nested pin can't
  # talk at all. Same bug class round 7 fixed for nested keyword lists.
  # Severity: LOW
  # Fix: make sorted_keywords/1 walk maps (values), tuples and plain lists
  # too, sorting every keyword list it meets; or narrow the comment and
  # docs to "keyword lists nested in keyword lists".
  @tag :red
  test "a keyword list inside a map in pins means the same in any order" do
    a = contract(@cast, "name: :r8, pins: [units: %{money: [currency: :usd, scale: 2]}]")
    b = contract(@cast, "name: :r8, pins: [units: %{money: [scale: 2, currency: :usd]}]")
    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
  end

  # Scenario: pins with a key written twice: `pins: [unit: :cents,
  # unit: :dollars]` and `pins: [unit: :dollars, unit: :cents]`. As a
  # keyword list these mean different things (Keyword.get/2 takes the
  # first: :cents and :dollars), but sorted_keywords/1 sorts whole pairs,
  # so both become `[unit: :cents, unit: :dollars]` and digest alike.
  # Impact: two contracts that differ digest alike. An author who flips
  # the unit pin to mark a change of meaning (the docs' own example of
  # what pins are for) keeps the same fingerprint, and old and new peers
  # share messages whose meaning changed. Narrow: needs a duplicated key.
  # Severity: LOW
  # Fix: refuse a pin key given twice at compile time (as unique!/4 does
  # for fields, replies and options), at every depth sorted_keywords/1
  # sorts.
  @tag :red
  test "pins with a key given twice are refused, not sorted into one meaning" do
    assert_raise CompileError, fn ->
      a = contract(@cast, "name: :r8, pins: [unit: :cents, unit: :dollars]")
      b = contract(@cast, "name: :r8, pins: [unit: :dollars, unit: :cents]")

      # If both compile, at least they must not pass for each other.
      if a.__hermetic__(:fingerprint) != b.__hermetic__(:fingerprint),
        do: raise(CompileError, description: "digests differ, as they should")
    end
  end

  # Scenario: `{:one_of, [1, 1.0]}` and `{:one_of, [1.0, 1]}`. type!/3
  # accepts any value in a one_of (the docs say atoms, integers or
  # strings, but a float compiles). Enum.uniq/1 keeps both (it is strict),
  # but 1 and 1.0 compare equal in term order, so the stable Enum.sort/1
  # leaves them as written and the two digest differently, though
  # Codec.valid?/2 (strict membership) accepts exactly the same values.
  # Impact: the message is :changed rather than :shared between two
  # builds of the same set, so it is `{:error, :not_shared}` until both
  # sides are rebuilt. Only reachable with an undocumented float value.
  # Severity: LOW
  # Fix: refuse one_of values other than atoms, integers and strings at
  # compile time (as the docs say), or sort by a strict total order
  # (e.g. by Hermetic.Canonical.encode/1 of each value).
  @tag :red
  test "a one_of mixing 1 and 1.0 is the same set in any order" do
    a = contract("cast :n, [n: {:one_of, [1, 1.0]}], from: :client", "name: :r8")
    b = contract("cast :n, [n: {:one_of, [1.0, 1]}], from: :client", "name: :r8")
    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
  end
end
