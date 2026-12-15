defmodule Hermetic.Round6TypesTest do
  @moduledoc """
  Round 6: the type layer. Contract DSL, `type!/3`, shapes, digests,
  `shared/2`, `diff/2`, `Codec.valid?/2`, `Codec.reply/2`, the router's
  compile checks and `Hermetic.Canonical`.

  The tests under "was red" failed against ae77341, each a bug; they now
  hold the fix.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.{Canonical, Codec, Contract}

  defp type(t), do: Contract.type!(__MODULE__, :t, t)
  defp valid?(t, v), do: Codec.valid?(type(t), v)

  defp contract(body, opts \\ "name: :r6") do
    name = :"Elixir.Hermetic.Round6TypesTest.C#{System.unique_integer([:positive])}"

    [{module, _}] =
      Code.compile_string("""
      defmodule #{inspect(name)} do
        use Hermetic.Contract, #{opts}
        #{body}
      end
      """)

    module
  end

  defp compile_error?(body, opts \\ "name: :r6") do
    contract(body, opts)
    false
  rescue
    CompileError -> true
  end

  # ======================================================================
  # RED
  # ======================================================================

  describe "was red" do
    # RED, medium. Scenario: a `{:map, fields}` type with a field named twice,
    # `{:map, [a: :integer, a: :integer]}`, compiles. valid? checks
    # `map_size(v) == length(fields)` and then each listed field, so the
    # second slot is free: `%{a: 1, b: <anything>}` passes, the `b` value
    # unchecked. Impact: S1 ("nothing outside the contract crosses") and S2
    # broken for that field: a pid, a ref, a bignum, an unbounded binary
    # or a deep term reaches the handler. Needs an author's slip (easy in a
    # long map, or after a merge), and nothing warns. Fix: fields!/3 raises
    # a CompileError on a repeated field name (for message fields, reply
    # fields, hellos and maps alike).
    test "a map type with a field named twice is a compile error" do
      # Was: it compiled, and the second slot let an undescribed key through.
      assert_raise CompileError, ~r/field :a is given twice/, fn ->
        valid?({:map, [a: :integer, a: :integer]}, %{a: 1})
      end
    end

    # RED, medium. Scenario: a call whose reply has no fields, `refused: []`.
    # The other side answers `{:refused}` instead of `:refused`. split/1
    # takes a one-tuple as the bare name, Codec.reply/2 says :ok, and the
    # peer hands the reply on unchanged: the caller gets
    # `{:ok, {:refused}}`. The moduledoc promises `:refused`. Impact: a
    # hostile or buggy peer makes the caller's `case` on the documented
    # replies raise CaseClauseError, a crash from outside the contract
    # (S1, C1 in spirit). Messages are not hurt: the peer splits them into
    # name and args before dispatch. Fix: refuse a one-tuple in
    # split/1 (`tuple_size(tuple) > 1`), or normalise it to the bare atom.
    test "a field-less reply is only its bare name, never a one-tuple" do
      c = contract("call :ask, [], from: :client, reply: [refused: [], ok: [n: :integer]]")
      entry = c.__hermetic__(:messages).ask

      assert Codec.reply(entry, :refused) == :ok
      assert {:error, _} = Codec.reply(entry, {:refused})
    end

    # RED, low. Scenario: an option written twice, `{:integer, min: 0,
    # min: -100}`. options!/4 checks each and sorts the list; the sort puts
    # the smaller value first, and Keyword.get takes the first. So the
    # smallest of each wins (for `min:`, the loosest), not the one written
    # first as Keyword semantics read. Here `min: 0` is ignored and
    # -50 is accepted. Impact: a bound that reads as enforced isn't. Fix:
    # a repeated option is a CompileError.
    test "an option written twice is a compile error, not a quiet choice" do
      assert compile_error?("cast :a, [n: {:integer, min: 0, min: -100}], from: :client")
    end

    # RED, low. Scenario: an option list holding something that isn't a
    # `key: value` pair, `{:binary, [1024]}` or `{:string, [{:max, 5, 6}]}`.
    # options!/4's `for {key, value} <- opts` skips what doesn't match the
    # pattern, then keeps it, so the type compiles and Keyword.get finds no
    # `max:`: the field silently gets the 65,536 default. The comment above
    # @options promises a typo can't leave a field unbounded. Fix: raise on
    # any element that isn't `{atom, integer}`.
    test "an option that isn't key: integer is a compile error" do
      assert compile_error?("cast :a, [b: {:binary, [1024]}], from: :client")
      assert compile_error?("cast :a, [b: {:string, [{:max, 5, 6}]}], from: :client")
    end

    # RED, low. Scenario: options a message or hello doesn't take compile
    # and are dropped: `reply:` on a cast, `timeout:` on a call, a typo
    # (`replys:` beside `reply:`), anything on a hello. Impact: an author
    # who writes `cast :x, [...], from: :client, reply: [ok: []]` believes
    # it answers; nothing says otherwise. Fix: message!/2 and hello/2
    # accept only `from:` (and `reply:` for a call).
    test "a message or hello option it doesn't take is a compile error" do
      assert compile_error?("cast :a, [], from: :client, reply: [ok: []]")
      assert compile_error?("call :a, [], from: :client, reply: [ok: []], timeout: 5")
      assert compile_error?("hello [a: :integer], from: :client, optional: true")
    end

    # RED, low. Scenario: replies named twice, or with names that can
    # never be on the wire. `reply: [ok: [], ok: [n: :integer]]` keeps only
    # the last (Map.new); `reply: [{"ok", []}]` or a message named `nil`
    # compile, but split/1 refuses a string or nil name, so such a reply
    # can never be given and such a message never sent, yet the router
    # must route it. Impact: dead contract entries, a call that always
    # ends :bad_reply. Fix: names are atoms other than nil/true/false, and
    # unique, checked in message!/2.
    test "a reply named twice, or a name no message can carry, is a compile error" do
      assert compile_error?("call :a, [], from: :client, reply: [ok: [], ok: [n: :integer]]")
      assert compile_error?(~s|call :a, [], from: :client, reply: [{"ok", []}]|)
      assert compile_error?("cast nil, [], from: :client")
    end

    # RED, low. Scenario: two contracts that mean the same thing get
    # different digests, so the message isn't shared and calls to it are
    # :not_shared. (a) A default written out: `:string` and
    # `{:string, max: 65_536}`. (b) A map type's fields in another order:
    # a map has no order. (c) Pins in another order refuse the connection
    # outright (:contract_mismatch), and diff says same?: false. Options
    # are already sorted for this reason (options!/4); fields of `{:map,
    # _}`, `one_of` values and pins aren't, and defaults aren't filled in.
    # Fix: in type!/3 fill in defaults (or drop ones equal to them) and
    # sort map fields; sort pins (or require a map) before the digest.
    test "a default written out is the same type" do
      assert type(:string) == type({:string, max: 65_536})
    end

    test "a map type's fields in another order are the same type" do
      a = contract("cast :s, [m: {:map, [a: :integer, b: :string]}], from: :client")
      b = contract("cast :s, [m: {:map, [b: :string, a: :integer]}], from: :client")
      assert Contract.diff(a, b).shared == ["s"]
    end

    test "pins in another order are the same pins" do
      a = contract("cast :s, [], from: :client", "name: :r6, pins: [unit: :cents, scale: 2]")
      b = contract("cast :s, [], from: :client", "name: :r6, pins: [scale: 2, unit: :cents]")
      assert Contract.diff(a, b).same?
    end

    # RED, low. Scenario: `use Hermetic.Contract` twice in one module
    # (a copy-paste, or a macro that wraps it). The second's options
    # replace the first's and `__hermetic__/1` is defined twice; Elixir
    # only warns of redundant clauses. Here the name "first" is silently
    # lost. Fix: __using__ raises if @hermetic_opts is already set.
    test "using the DSL twice is a compile error" do
      assert compile_error?(
               "use Hermetic.Contract, name: :second\n  cast :s, [], from: :client",
               "name: :first"
             )
    end
  end

  # ======================================================================
  # Held
  # ======================================================================

  describe "valid? holds" do
    property "never raises, and refuses what isn't data, for any type" do
      types = [
        :string,
        :binary,
        :integer,
        :float,
        :boolean,
        :plain,
        {:one_of, [:a, 1, "s"]},
        {:optional, :integer},
        {:list, :integer},
        {:map, [a: :integer]},
        {:map_of, :string, :integer},
        {:tuple, [:integer, :string]}
      ]

      hostile = [
        self(),
        make_ref(),
        fn -> :ok end,
        %URI{},
        [1 | 2],
        [1, 2 | 3],
        Bitwise.bsl(1, 64),
        -Bitwise.bsl(1, 63) - 1,
        <<1::3>>,
        %{a: self()},
        {self(), "x"}
      ]

      check all(t <- member_of(types), v <- one_of([member_of(hostile), term()])) do
        result = valid?(t, v)
        assert is_boolean(result)

        if v in hostile do
          refute result, "#{inspect(t)} took #{inspect(v)}"
        end
      end
    end

    test "a float never passes for an integer, nor an integer for a float" do
      refute valid?(:integer, 1.0)
      refute valid?({:integer, min: 0, max: 9}, 1.0)
      refute valid?(:float, 1)
      refute valid?({:one_of, [1]}, 1.0)
      refute valid?({:one_of, [0.0]}, -0.0)
    end

    test "NaN and infinity can't be decoded, so no float field sees them" do
      for bits <- [<<0x7FF8::16, 0::48>>, <<0x7FF0::16, 0::48>>, <<0xFFF0::16, 0::48>>] do
        assert {:error, :not_a_term} = Codec.decode(<<131, 70>> <> bits)
      end
    end

    test "a :string is valid UTF-8 within max bytes, a bignum is no :integer" do
      refute valid?(:string, <<0xC0, 0x80>>)
      refute valid?(:string, <<0xED, 0xA0, 0x80>>)
      refute valid?({:string, max: 3}, "ééé")
      assert valid?({:string, max: 6}, "ééé")
      refute valid?(:integer, Bitwise.bsl(1, 63))
      assert valid?(:integer, Bitwise.bsl(1, 63) - 1)
      assert valid?({:integer, max: Bitwise.bsl(1, 100)}, Bitwise.bsl(1, 90))
    end

    property ":plain holds 16 lists or maps around a value, and refuses 17" do
      check all(
              n <- integer(1..20),
              kinds <- list_of(member_of([:list, :map]), length: n),
              leaf <- one_of([integer(), string(:printable), boolean()])
            ) do
        v =
          Enum.reduce(kinds, leaf, fn
            :list, acc -> [acc]
            :map, acc -> %{"k" => acc}
          end)

        assert valid?(:plain, v) == n <= 16
      end
    end

    test "list max, map_of max, and a type's max of 0 or below" do
      refute valid?({:list, :integer, max: 2}, [1, 2, 3])
      refute valid?({:list, :integer, max: 0}, [1])
      assert valid?({:list, :integer, max: 0}, [])
      refute valid?({:map_of, :string, :integer, max: 1}, %{"a" => 1, "b" => 2})
    end
  end

  describe "shapes hold" do
    test "options in any order, and the short and long forms, are the same type" do
      assert type({:integer, max: 9, min: 0}) == type({:integer, min: 0, max: 9})
      assert type({:list, :integer}) == type({:list, :integer, []})
      assert type({:map_of, :string, :string}) == type({:map_of, :string, :string, []})
      assert type(:plain) == type({:plain, []})
    end

    test "a different bound, an optional, or a different side is a different message" do
      base = contract("cast :s, [n: {:integer, max: 9}], from: :client")

      for other <- [
            "cast :s, [n: {:integer, max: 10}], from: :client",
            "cast :s, [n: {:optional, {:integer, max: 9}}], from: :client",
            "cast :s, [n: {:integer, max: 9}], from: :either",
            "cast :s, [m: {:integer, max: 9}], from: :client",
            "cast :s, [n: {:one_of, [9]}], from: :client"
          ] do
        assert Contract.diff(base, contract(other)).changed == ["s"], other
      end
    end

    property "shared/2 never raises and never names a message it doesn't have" do
      c = contract("cast :s, [], from: :client\n  cast :t, [n: :integer], from: :server")
      %{"name" => name, "pins" => pins, "messages" => mine} = c.__hermetic__(:shape)

      check all(
              junk <- term(),
              keys <- list_of(one_of([string(:printable), term()]), max_length: 5),
              which <- integer(0..3)
            ) do
        messages = Map.new(keys, &{&1, junk})

        theirs =
          case which do
            0 -> junk
            1 -> %{"name" => name, "pins" => pins, "messages" => messages}
            2 -> %{"name" => name, "pins" => pins, "messages" => Map.merge(messages, mine)}
            3 -> %{"name" => junk, "pins" => pins, "messages" => mine}
          end

        case Contract.shared(c, theirs) do
          {:ok, names} -> assert MapSet.subset?(names, MapSet.new([:s, :t]))
          {:error, reason} -> assert reason in [:contract_mismatch, :wrong_contract]
        end
      end
    end

    test "diff sorts names into exactly one of shared, changed, only_left, only_right" do
      a =
        contract(
          "cast :s, [], from: :client\n  cast :c, [], from: :client\n  cast :l, [], from: :client"
        )

      b =
        contract(
          "cast :s, [], from: :client\n  cast :c, [n: :integer], from: :client\n  cast :r, [], from: :client"
        )

      d = Contract.diff(a, b)
      assert {d.shared, d.changed, d.only_left, d.only_right} == {["s"], ["c"], ["l"], ["r"]}
      assert d.same?
    end
  end

  describe "Canonical holds" do
    defp canonical_term do
      leaf =
        one_of([
          member_of([:a, :b, nil, true, false]),
          integer(),
          map(integer(), &Bitwise.bsl(&1, 70)),
          float(),
          binary(max_length: 4)
        ])

      tree(leaf, fn inner ->
        one_of([
          list_of(inner, max_length: 3),
          map(list_of(inner, max_length: 3), &List.to_tuple/1),
          map_of(inner, inner, max_length: 3)
        ])
      end)
    end

    property "two terms encode alike only when they are the same term" do
      check all(a <- canonical_term(), b <- canonical_term()) do
        assert Canonical.encode(a) == Canonical.encode(b) == (a === b)
      end
    end

    test "an atom, its text, a one-tuple of it, and 1 against 1.0 all differ" do
      encodings =
        Enum.map([:cents, "cents", {"cents"}, ["cents"], 1, 1.0, 0.0, -0.0], &Canonical.encode/1)

      assert length(Enum.uniq(encodings)) == length(encodings)
    end
  end

  describe "router holds" do
    test "peer: true needs the arity with the peer" do
      c = contract("cast :s, [n: :integer], from: :client")
      handler = :"Elixir.Hermetic.Round6TypesTest.H#{System.unique_integer([:positive])}"
      Code.compile_string("defmodule #{inspect(handler)} do\n def s(_n), do: :ok\nend")

      # A warning at the route's line, once the handler is compiled.
      {{_, [warning]}, _} =
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Code.with_diagnostics(fn ->
            Code.compile_string("""
            defmodule Hermetic.Round6TypesTest.R#{System.unique_integer([:positive])} do
              use Hermetic.Router, contract: #{inspect(c)}, role: :server
              cast :s, #{inspect(handler)}, :s, peer: true
            end
            """)
          end)
        end)

      assert warning.message =~ ~r/s\/2, which does not exist/
    end

    test "a message named by a string or an atom it doesn't know is refused before dispatch" do
      c = contract("cast :s, [], from: :client")
      assert {:error, :not_a_message} = Codec.message(c, :cast, :client, {"s"})
      assert {:error, :not_a_message} = Codec.message(c, :cast, :client, "s")
      assert {:error, {:no_such_message, :ok}} = Codec.message(c, :cast, :client, :ok)
      assert {:error, :not_a_message} = Codec.message(c, :cast, :client, {})
    end
  end
end
