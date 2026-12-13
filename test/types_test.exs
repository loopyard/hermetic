defmodule Hermetic.TypesTest do
  @moduledoc """
  Layer 3, the shapes that aren't fixed: maps keyed by data, tuples, and
  plain data. Each is bounded, so none of them is a way around the seal.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.{Codec, Contract}

  defp type(t), do: Contract.type!(__MODULE__, :t, t)
  defp valid?(t, v), do: Codec.valid?(type(t), v)

  describe "map_of" do
    test "takes any keys of one type to values of another" do
      env = {:map_of, {:string, max: 256}, {:string, max: 4096}}
      assert valid?(env, %{"PATH" => "/bin", "HOME" => "/home/a"})
      assert valid?(env, %{})
      refute valid?(env, %{"PATH" => 1})
      refute valid?(env, %{path: "/bin"})
      refute valid?(env, %{"X" => :binary.copy("x", 4097)})
      refute valid?(env, [{"PATH", "/bin"}])
    end

    test "holds at most max: entries" do
      t = {:map_of, :string, :integer, max: 2}
      assert valid?(t, %{"a" => 1, "b" => 2})
      refute valid?(t, %{"a" => 1, "b" => 2, "c" => 3})
    end

    test "refuses a struct" do
      refute valid?({:map_of, :string, :string}, %URI{})
    end
  end

  describe "tuple" do
    test "is these types, in order, and no more" do
      row = {:tuple, [{:string, max: 64}, :integer, :integer]}
      assert valid?(row, {"proc", 4, 9912})
      refute valid?(row, {"proc", 4})
      refute valid?(row, {"proc", 4, 9912, 1})
      refute valid?(row, {4, "proc", 9912})
      refute valid?(row, ["proc", 4, 9912])
    end
  end

  describe "plain" do
    test "is data as JSON has it" do
      facts = %{
        "os" => "darwin",
        "cpus" => 12,
        "load" => 1.5,
        "roots" => ["/Users/a/Projects"],
        "mcp" => %{"cmd" => "loopyard", "args" => ["mcp"]},
        "gpu" => nil,
        "ok" => true
      }

      assert valid?(:plain, facts)
    end

    test "refuses atoms, atom keys, tuples, pids, refs, funs and bad text" do
      for v <- [
            :hello,
            %{os: "darwin"},
            %{1 => "x"},
            {"a", "b"},
            self(),
            make_ref(),
            fn -> :ok end,
            <<0xFF>>,
            %{"k" => <<0xFF>>},
            [1 | 2]
          ] do
        refute valid?(:plain, v), inspect(v)
      end
    end

    test "is bounded in size and depth" do
      assert valid?({:plain, max: 10}, Enum.to_list(1..8))
      refute valid?({:plain, max: 10}, Enum.to_list(1..20))
      refute valid?(:plain, Enum.to_list(1..20_000))

      deep = Enum.reduce(1..40, "bottom", fn _, acc -> [acc] end)
      refute valid?(:plain, deep)
      refute valid?(:plain, Enum.reduce(1..40, "bottom", fn _, acc -> %{"k" => acc} end))
    end

    property "anything JSON can hold passes, within bounds" do
      leaf =
        one_of([string(:printable, max_length: 20), integer(), float(), boolean(), constant(nil)])

      json =
        tree(leaf, fn inner ->
          one_of([
            list_of(inner, max_length: 4),
            map_of(string(:printable, max_length: 8), inner, max_length: 4)
          ])
        end)

      check all(v <- json, max_runs: 300) do
        assert valid?(:plain, v)
      end
    end
  end

  describe "in a contract" do
    test "compile, with unknown options refused" do
      assert {:map_of, {:string, []}, {:string, []}, [max: 5]} =
               type({:map_of, :string, :string, max: 5})

      assert_raise CompileError, ~r/not an option/, fn ->
        type({:map_of, :string, :string, maxx: 5})
      end

      assert_raise CompileError, ~r/not an option/, fn -> type({:plain, depth: 3}) end
      assert_raise CompileError, ~r/not a type/, fn -> type({:tuple, []}) end
      assert_raise CompileError, ~r/not a type/, fn -> type({:map_of, :pid, :string}) end
    end
  end
end
