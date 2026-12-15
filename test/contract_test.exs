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

  test "name, messages, shape and fingerprint are public functions of the contract" do
    alias Hermetic.Contract
    assert Contract.name(V1) == "demo"
    assert Contract.messages(V1) == V1.__hermetic__(:messages)
    assert Contract.messages(V1).grant.replies.refused == []
    assert Contract.shape(V1) == V1.__hermetic__(:shape)
    assert Contract.fingerprint(V1) == V1.__hermetic__(:fingerprint)
    assert Contract.fingerprint(V1) == Contract.fingerprint(Contract.shape(V1))
  end

  test "a contract has a type for its messages and one for each call's replies" do
    n = System.unique_integer([:positive])

    [{_, bytecode}] =
      Code.compile_string("""
      defmodule Hermetic.ContractTest.Typed#{n} do
        # mix test compiles without debug info, where the types live.
        @compile {:debug_info, true}
        use Hermetic.Contract
        call :charge, [card: {:string, max: 32}, cents: {:integer, min: 1, max: 500}],
          from: :client, reply: [charged: [id: :binary], declined: []]
        cast :ping, [], from: :client
        cast :note, [at: {:optional, :float}, tags: {:list, {:one_of, [:a, "b"]}}], from: :server
      end
      """)

    {:ok, types} = Code.Typespec.fetch_types(bytecode)

    rendered =
      Map.new(types, fn {:type, {name, _, _} = type} ->
        {name, type |> Code.Typespec.type_to_quoted() |> Macro.to_string()}
      end)

    assert rendered == %{
             message:
               "message() :: {:charge, String.t(), 1..500} | :ping | {:note, float() | nil, [:a | String.t()]}",
             charge_reply: "charge_reply() :: {:charged, binary()} | :declined"
           }
  end

  defp contract_trace?({_m, _f, _a, location}),
    do: String.ends_with?(to_string(location[:file] || ""), "lib/hermetic/contract.ex")

  # Each mistake is reported at the line of the declaration it is in, with
  # no stack trace into Hermetic.Contract. Line 3 declares :ok, so the
  # body under test starts on line 4.
  for {what, use_opts, body, line, pattern} <- [
        {"an unknown type", "", "cast :a, [x: :pid], from: :client", 4, ~r/is not a type/},
        {"a bad type option", "", "cast :a, [x: {:string, maxx: 3}], from: :client", 4,
         ~r/is not an option of string/},
        {"a bad message option", "", "cast :a, [], from: :client, reply: []", 4,
         ~r/cast a takes \[:from\]/},
        {"a message with no side", "", "cast :a, []", 4, ~r/needs from/},
        {"a call with no replies", "", "call :a, [], from: :client", 4, ~r/needs reply/},
        {"a duplicate message", "", "cast :ok, [], from: :client", 4,
         ~r/ok is declared twice \(first on line 3\)/},
        {"a bad hello type", "", "hello [a: :pid], from: :server", 4, ~r/is not a type/},
        {"a bad hello option", "", "hello [a: :string], from: :client, to: :x", 4,
         ~r/hello takes only from:/},
        {"a hello from no side", "", "hello [a: :string], from: :anyone", 4,
         ~r/hello needs from/},
        {"a second hello", "",
         "hello [a: :string], from: :client\n  hello [b: :string], from: :client", 5,
         ~r/two hellos from client/},
        {"a bad use option", ", nme: :x", "", 2, ~r/takes name: and pins:, not nme:/},
        {"a version", ", version: 2", "", 2, ~r/a contract has no version/}
      ] do
    test "#{what} is a compile error at its own line" do
      n = System.unique_integer([:positive])

      source = """
      defmodule Hermetic.ContractTest.Bad#{n} do
        use Hermetic.Contract, name: :c#{unquote(use_opts)}
        cast :ok, [], from: :client
        #{unquote(body)}
      end
      """

      {error, trace} =
        try do
          Code.compile_string(source, "bad_contract.ex")
          flunk("compiled")
        rescue
          error in CompileError -> {error, __STACKTRACE__}
        end

      assert Path.basename(error.file) == "bad_contract.ex"
      assert error.line == unquote(line)
      assert Exception.message(error) =~ unquote(Macro.escape(pattern))
      refute Enum.any?(trace, &contract_trace?/1), inspect(trace)
    end
  end
end
