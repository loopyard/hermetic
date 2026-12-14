defmodule Hermetic.Round9Test do
  @moduledoc """
  Round 9: the round 8 hardening commit (8d0536e). Each test tagged
  `@tag :red` fails against 8d0536e and names a bug.
  """
  use ExUnit.Case, async: true

  defp contract(body, opts) do
    name = :"Elixir.Hermetic.Round9Test.C#{System.unique_integer([:positive])}"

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

  # Scenario: pins with a keyword list as a map key:
  # `pins: [m: %{[a: 1, b: 2] => true}]` and the same with `[b: 2, a: 1]`.
  # sorted_keywords/2 walks a map's values but not its keys, so the key is
  # digested as written. Its comment says keyword lists "are sorted
  # wherever they are (in a map, a tuple or a list too)".
  # Impact: different pins refuse the whole connection
  # (:contract_mismatch); two builds that only reordered a keyword list
  # used as a map key can't talk. Same class as round 8's first finding;
  # needs an unusual pin.
  # Severity: LOW
  # Fix: sort map keys too, and refuse (CompileError) a map whose keys
  # become equal once sorted (`%{[a: 1, b: 2] => 1, [b: 2, a: 1] => 2}`),
  # rather than let Map.new/2 silently keep one; or narrow the comment.
  @tag :red
  test "a keyword list as a map key in pins means the same in any order" do
    a = contract(@cast, "name: :r9, pins: [m: %{[a: 1, b: 2] => true}]")
    b = contract(@cast, "name: :r9, pins: [m: %{[b: 2, a: 1] => true}]")
    assert a.__hermetic__(:fingerprint) == b.__hermetic__(:fingerprint)
  end

  # Scenario: an improper list in pins (`pins: [a: [1 | 2]]`), or a one_of
  # value Hermetic.Canonical can't encode (`{:one_of, [~D[2020-01-01]]}`).
  # Before 8d0536e both were a CompileError (plain?/1 refused the pin; the
  # digest's ArgumentError was reraised as one). Now sorted_keywords/2
  # calls Enum.map/2 on the improper list (FunctionClauseError in
  # `Enum."-map/2-lists^map/1-1-"/2`), and type!/3 sorts one_of by
  # Canonical.encode/1 outside the rescue (a bare ArgumentError).
  # Impact: compilation still fails, so nothing wrong gets through; the
  # author gets an internal crash that names neither the module nor the
  # pin/field instead of a CompileError saying what is wrong.
  # Severity: LOW (error quality; regression in this diff)
  # Fix: in sorted_keywords/2 leave an improper list as it is (plain?/1
  # then refuses it); in type!/3 check one_of values (atoms, integers,
  # strings, as the docs say, or Codec.plain?/1) and raise CompileError.
  @tag :red
  test "bad pins and one_of values are a CompileError, not an internal crash" do
    assert_raise CompileError, fn -> contract(@cast, "name: :r9, pins: [a: [1 | 2]]") end

    assert_raise CompileError, fn ->
      contract("cast :d, [d: {:one_of, [~D[2020-01-01]]}], from: :client", "name: :r9")
    end
  end
end
