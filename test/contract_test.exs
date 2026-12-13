defmodule Hermetic.ContractTest do
  @moduledoc "Layer 2: a contract compiles to exactly what it says."
  use ExUnit.Case, async: true

  alias Hermetic.Test.V1

  test "name, version and every message, with its kind, side, fields in order and replies" do
    assert V1.__hermetic__(:name) == :demo
    assert V1.__hermetic__(:version) == 1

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
          use Hermetic.Contract, name: :c, version: 1
          #{source}
        end
        """)
      end
    end
  end
end
