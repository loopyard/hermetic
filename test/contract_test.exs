defmodule Hermetic.ContractTest do
  @moduledoc "Layer 2: a contract compiles to exactly what it says."
  use ExUnit.Case, async: true

  alias Hermetic.Test.V1

  test "name, pins and every message, with its kind, side, fields in order and replies" do
    assert V1.__hermetic__(:name) == "demo"
    assert V1.__hermetic__(:pins) == []

    grant = V1.__hermetic__(:messages).grant
    assert grant.kind == :call
    assert grant.from == :client
    assert grant.fields == [host: {:string, [max: 64]}]
    assert grant.replies == %{granted: [until: {:integer, []}], refused: []}

    revoke = V1.__hermetic__(:messages).revoke

    assert %{kind: :cast, from: :server, replies: nil, fields: [host: {:string, [max: 64]}]} =
             revoke
  end

  test "a message declared twice, a missing side, or a bad field is a compile error" do
    for {source, pattern} <- [
          {"cast :a, [], from: :client\n  cast :a, [], from: :client", ~r/declared twice/},
          {"cast :a, []", ~r/needs from/},
          {"cast :a, [x: :pid], from: :client", ~r/is not a type/},
          {"cast :a, [:x], from: :client", ~r/is not field: type/},
          {"hello [a: :string], from: :client\n  hello [b: :string], from: :client",
           ~r/two hellos from client/},
          {"hello [a: :string], from: :anyone", ~r/hello needs from/},
          {"hello [a: :pid], from: :server", ~r/is not a type/}
        ] do
      assert_raise CompileError, pattern, fn ->
        Code.compile_string("""
        defmodule Hermetic.ContractTest.C#{System.unique_integer([:positive])} do
          use Hermetic.Contract, name: :c
          #{source}
        end
        """)
      end
    end
  end

  test "a cast from: :either is sent by both sides, routed by both, and a call can't be" do
    n = System.unique_integer([:positive])

    [{contract, _}] =
      Code.compile_string("""
      defmodule Hermetic.ContractTest.Either#{n} do
        use Hermetic.Contract, name: :either
        cast :data, [bytes: :binary], from: :either
      end
      """)

    assert {:ok, _} = Hermetic.Codec.message(contract, :cast, :client, {:data, "x"})
    assert {:ok, _} = Hermetic.Codec.message(contract, :cast, :server, {:data, "x"})

    for role <- [:client, :server] do
      assert_raise CompileError, ~r/no route for data/, fn ->
        Code.compile_string("""
        defmodule Hermetic.ContractTest.Unrouted#{n}#{role} do
          use Hermetic.Router, contract: #{inspect(contract)}, role: #{inspect(role)}
        end
        """)
      end
    end

    assert_raise CompileError, ~r/for a cast, :either/, fn ->
      Code.compile_string("""
      defmodule Hermetic.ContractTest.EitherCall#{n} do
        use Hermetic.Contract, name: :either
        call :data, [], from: :either, reply: [ok: []]
      end
      """)
    end
  end

  test "diff says what two contracts share, what changed, and what only one has" do
    diff = Hermetic.Contract.diff(Hermetic.Test.V1, Hermetic.Test.V2)
    assert diff.same?
    assert diff.changed == ["grant"]
    assert "whoami" in diff.shared and "note" in diff.shared
    assert diff.only_left == [] and diff.only_right == []

    other = Map.put(Hermetic.Test.V1.__hermetic__(:shape), "pins", [1])
    refute Hermetic.Contract.diff(Hermetic.Test.V1, other).same?
  end
end
