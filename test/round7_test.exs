defmodule Hermetic.Round7Test do
  @moduledoc """
  Round 7: the contract and codec commit (bc3cb5a). Each test tagged
  `@tag :red` fails against bc3cb5a and names a bug.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Contract

  defp contract(body, opts) do
    name = :"Elixir.Hermetic.Round7Test.C#{System.unique_integer([:positive])}"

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

  # Scenario: `use Hermetic.Contract, pin: [amount: :cents]` (a typo for
  # `pins:`), or `nmae: "Old.Name"`, compiles. Options to `use` are never
  # checked except for `version:`, so the pin is silently dropped. The
  # commit refuses unknown options on messages and hellos for exactly this
  # reason, but not here.
  # Impact: the contract docs say "change a pin so the change shows"; an
  # author who adds a pin to mark a change of meaning (amount now in cents)
  # gets the same fingerprint as before, and old and new peers share the
  # message whose meaning changed. Two contracts that differ digest alike.
  # Severity: MEDIUM
  # Fix: in __before_compile__, refuse any key in opts other than :name
  # and :pins (CompileError naming the unknown keys), as message!/2 does.
  @tag :red
  test "an unknown option to use Hermetic.Contract is a compile error" do
    assert_raise CompileError, fn -> contract(@cast, "name: :r7, pin: [amount: :cents]") end
  end

  # Scenario: two contracts identical but for the order of the values in
  # a `{:one_of, values}`: `[:low, :high]` and `[:high, :low]`. type!/3
  # keeps the list as written, so the message digests differ. The same
  # holds for a value written twice (`[:low, :low, :high]`).
  # Impact: membership is a set (`v in values`), so the two accept exactly
  # the same values, yet each peer sees the message as :changed and it is
  # not shared: every call or cast of it is `{:error, :not_shared}` until
  # both sides are rebuilt. The commit normalises option order, defaults
  # and map field order for this reason; one_of was missed.
  # Severity: MEDIUM
  # Fix: in type!/3, `{:one_of, values |> Enum.uniq() |> Enum.sort()}`
  # (Erlang term order is total and the same on every node).
  @tag :red
  test "one_of in another order is the same type" do
    a = contract("cast :level, [l: {:one_of, [:low, :high]}], from: :client", "name: :r7")
    b = contract("cast :level, [l: {:one_of, [:high, :low]}], from: :client", "name: :r7")
    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
    assert Contract.diff(a, b).shared == ["level"]
  end

  # Scenario: two contracts whose hello lists the same fields in another
  # order: `hello [machine: :string, region: :string]` and
  # `hello [region: :string, machine: :string]`. A hello is a map
  # (Codec.hello/2 never looks at order), but hellos!/2 digests the
  # fields as written, unsorted, while `{:map, fields}` is now sorted.
  # Impact: the fingerprints differ for the same contract, so every
  # connection falls back to shape exchange (both shapes on the wire, and
  # without a secret to anyone who connects), and `Contract.diff/2`
  # reports `same?: false`, which docs/evolving.md treats as a hello
  # change that may refuse old peers.
  # Severity: LOW
  # Fix: in hellos!/2, sort the fields (`fields!(...) |> Enum.sort()`), as
  # type!/3 does for `{:map, fields}`.
  @tag :red
  test "a hello's fields in another order are the same contract" do
    a =
      contract(@cast <> "\nhello [machine: :string, region: :string], from: :client", "name: :r7")

    b =
      contract(@cast <> "\nhello [region: :string, machine: :string], from: :client", "name: :r7")

    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
    assert Contract.diff(a, b).same?
  end

  # Scenario: pins with a nested keyword list,
  # `pins: [units: [amount: :cents, time: :ms]]` and
  # `pins: [units: [time: :ms, amount: :cents]]`. Only the top-level
  # keyword list is sorted.
  # Impact: different pins refuse the whole connection
  # (:contract_mismatch), not one message; peers built from a contract
  # that only reordered nested pins can't talk at all.
  # Severity: LOW
  # Fix: normalise keyword lists in pins recursively (or document that
  # only the top level is order-free and nested values are compared as
  # written).
  @tag :red
  test "nested keyword pins in another order are the same pins" do
    a = contract(@cast, "name: :r7, pins: [units: [amount: :cents, time: :ms]]")
    b = contract(@cast, "name: :r7, pins: [units: [time: :ms, amount: :cents]]")
    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
  end
end
