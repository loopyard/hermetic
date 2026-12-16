defmodule Hermetic.CodecTest do
  @moduledoc """
  What may be said: plain data, and nothing else. Anything plain passes;
  anything else is refused; nothing crashes it.
  """
  # Not async: it checks atoms are not made, and other tests compile modules.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Bitwise

  alias Hermetic.Codec
  alias Hermetic.Test.Generators

  describe "message/1" do
    property "plain data passes, as a message or a reply, with its name" do
      check all(term <- Generators.plain(), max_runs: 300) do
        assert {:ok, name} = Codec.message(term)
        assert name == Codec.name(term)
        assert is_atom(name)
      end
    end

    property "one hostile thing anywhere and it is refused" do
      check all(term <- Generators.tainted(), max_runs: 300) do
        assert {:error, :not_plain} = Codec.message(term)
        refute Codec.plain?(term)
      end
    end

    property "any term at all passes or is refused, never a crash" do
      check all(
              term <- StreamData.one_of([small_term(), Generators.hostile()]),
              max_runs: 500
            ) do
        assert match?({:ok, _}, Codec.message(term)) or
                 Codec.message(term) == {:error, :not_plain}
      end
    end

    test "sixteen levels deep passes, and seventeen does not" do
      assert {:ok, nil} = Codec.message(Generators.deep(:leaf, 16))
      assert {:error, :not_plain} = Codec.message(Generators.deep(:leaf, 17))
      # A scalar is plain at any depth; an empty container needs a level.
      assert Codec.plain?(:leaf, 0)
      refute Codec.plain?([], 0)
      assert Codec.plain?([], 1)
    end

    test "what is never plain" do
      for bad <- [
            self(),
            make_ref(),
            fn -> :ok end,
            hd(:erlang.ports()),
            <<1::3>>,
            [1 | 2],
            %URI{},
            1..2,
            MapSet.new()
          ] do
        assert {:error, :not_plain} = Codec.message(bad)
        assert {:error, :not_plain} = Codec.message({:note, bad})
        assert {:error, :not_plain} = Codec.message(%{bad => 1})
      end
    end

    test "what is: any size of integer or binary, any atom, the frame is the limit" do
      assert {:ok, :n} = Codec.message({:n, Bitwise.bsl(1, 4_000)})
      assert {:ok, :b} = Codec.message({:b, <<0xFF, 0xFE>>, :binary.copy("x", 100_000)})
      assert {:ok, Enum} = Codec.message(Enum)
      assert {:ok, nil} = Codec.message(nil)
      assert {:ok, nil} = Codec.message(%{"a" => [1, 2.0, {}]})
    end
  end

  describe "name/1" do
    test "is the atom, or the atom a tuple starts with, or nil" do
      assert Codec.name(:ping) == :ping
      assert Codec.name({:charge, "card", 450}) == :charge
      assert Codec.name({:charge}) == :charge
      assert Codec.name({"charge", 1}) == nil
      assert Codec.name({}) == nil
      assert Codec.name([:charge]) == nil
      assert Codec.name("charge") == nil
      assert Codec.name(42) == nil
      assert Codec.name(self()) == nil
    end
  end

  describe "hello/1" do
    property "a map of plain data is one" do
      check all(
              hello <- StreamData.map_of(Generators.scalar(), Generators.plain(), max_length: 4)
            ) do
        assert :ok = Codec.hello(hello)
      end
    end

    property "nothing else is" do
      check all(
              term <-
                StreamData.one_of([
                  Generators.tainted(),
                  StreamData.filter(Generators.plain(), &(not is_map(&1)))
                ])
            ) do
        assert {:error, :bad_hello} = Codec.hello(term)
      end

      assert {:error, :bad_hello} = Codec.hello(%URI{})
      assert {:error, :bad_hello} = Codec.hello(%{from: self()})
    end
  end

  describe "decode/1" do
    property "any bytes at all decode to a term or are refused, never a crash" do
      check all(bytes <- StreamData.binary(), max_runs: 1_000) do
        assert match?({:ok, _}, Codec.decode(bytes)) or
                 Codec.decode(bytes) in [{:error, :not_a_term}, {:error, :compressed}]
      end
    end

    test "a compressed term is refused before it is inflated" do
      bomb = :erlang.term_to_binary(:binary.copy(<<0>>, 10_000_000), compressed: 9)
      assert byte_size(bomb) < 100_000
      assert {:error, :compressed} = Codec.decode(bomb)
    end

    # Checked by name, not by counting atoms: the count moves whenever any
    # process in the VM loads code, which made counting flaky.
    property "a frame naming an atom no one has made is refused, and the atom still isn't" do
      check all(
              name <- StreamData.binary(min_length: 1, max_length: 40),
              name = "zz_codec_" <> Base.encode16(name),
              wrap <- StreamData.member_of([:bare, :in_tuple, :in_list, :as_key]),
              max_runs: 500
            ) do
        atom = <<118, byte_size(name)::16, name::binary>>

        bytes =
          case wrap do
            :bare -> <<131>> <> atom
            :in_tuple -> <<131, 104, 2, 119, 4, "call">> <> atom
            :in_list -> <<131, 108, 1::32>> <> atom <> <<106>>
            :as_key -> <<131, 116, 1::32>> <> atom <> <<97, 1>>
          end

        assert {:error, :not_a_term} = Codec.decode(bytes)
        assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      end
    end

    property "a real frame with bytes corrupted decodes or is refused, never a crash" do
      check all(
              message <- Generators.message(),
              frame = Codec.encode({:call, 1, message, 5_000}),
              at <- StreamData.integer(0..(byte_size(frame) - 1)),
              byte <- StreamData.byte(),
              max_runs: 500
            ) do
        <<before::binary-size(^at), _::8, rest::binary>> = frame

        case Codec.decode(before <> <<byte>> <> rest) do
          {:ok, term} -> assert Codec.message(term) |> is_tuple()
          {:error, :not_a_term} -> :ok
          # A corrupted second byte can say "compressed": refused unread.
          {:error, :compressed} -> :ok
        end
      end
    end

    property "what is plain and encoded decodes to the same term, still plain" do
      check all(term <- Generators.plain(), max_runs: 300) do
        assert {:ok, ^term} = term |> Codec.encode() |> Codec.decode()
      end
    end

    test "a pid, a reference or a function decodes, and is then refused as not plain" do
      # `[:safe]` keeps atoms from being made; it does not keep these out.
      for bad <- [self(), make_ref(), &Enum.map/2] do
        assert {:ok, {:call, 1, {:note, ^bad}, nil}} =
                 {:call, 1, {:note, bad}, nil} |> Codec.encode() |> Codec.decode()

        assert {:error, :not_plain} = Codec.message({:note, bad})
      end
    end
  end

  describe "envelope/1 (#48)" do
    test "a big frame that is not a flat tuple is refused, not decoded: a list of empty lists" do
      bomb = :erlang.term_to_binary(List.duplicate([], 1_000_000))
      assert {:error, :not_an_envelope} = Codec.envelope(bomb)
      # What decode/1 would have made of it: 16 times its bytes.
      {:ok, decoded} = Codec.decode(bomb)
      assert :erts_debug.flat_size(decoded) * 8 >= 15 * byte_size(bomb)

      nested = Codec.encode({:call, 1, List.duplicate([], 100_000), nil})
      assert {:error, :not_an_envelope} = Codec.envelope(nested)
    end

    property "every big envelope Hermetic makes decodes as decode/1 decodes it" do
      check all(
              message <- Generators.plain(),
              ref <- StreamData.integer(0..(1 <<< 70)),
              left <-
                StreamData.one_of([StreamData.constant(nil), StreamData.integer(0..(1 <<< 40))]),
              max_runs: 100
            ) do
        message = {message, :binary.copy("x", 70_000)}

        for envelope <- [
              {:call, ref, message, left},
              {:reply, ref, message},
              {:cast, ref, message}
            ] do
          frame = Codec.frame(envelope)
          assert byte_size(frame) > 65_536
          assert Codec.envelope(frame) == Codec.decode(frame)
        end
      end
    end

    test "atoms and integers in every form they are written in are taken" do
      bytes = <<109, 70_000::32>> <> :binary.copy("x", 70_000)

      for element <- [
            <<119, 4, "call">>,
            <<115, 4, "call">>,
            <<118, 4::16, "call">>,
            <<100, 4::16, "call">>,
            <<97, 7>>,
            <<98, -7::32>>,
            <<110, 9, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1>>
          ] do
        frame = <<131, 104, 2>> <> element <> bytes
        assert {:ok, {_, _}} = Codec.envelope(frame)
      end
    end

    test "a big frame with anything after its tuple, or short of it, is refused" do
      frame = Codec.frame({:cast, 1, :binary.copy("x", 70_000)})
      assert {:error, :not_an_envelope} = Codec.envelope(frame <> <<106>>)

      assert {:error, :not_an_envelope} =
               Codec.envelope(binary_part(frame, 0, byte_size(frame) - 1))

      # A cast is three elements: said to be four, it is short of one.
      assert {:error, :not_an_envelope} =
               Codec.envelope(<<131, 104, 4>> <> binary_part(frame, 3, byte_size(frame) - 3))
    end

    test "a small frame is decoded as decode/1 decodes it, whatever it is" do
      small = :erlang.term_to_binary(List.duplicate([], 1_000))
      assert Codec.envelope(small) == Codec.decode(small)
      assert Codec.envelope(<<1, 2, 3>>) == {:error, :not_a_term}
    end
  end

  describe "frame/1 and payload/1" do
    property "a message goes as bytes of its own, and comes back as it was, with its name" do
      check all(term <- Generators.plain(), max_runs: 300) do
        for envelope <- [{:call, 7, term, nil}, {:reply, 7, term}, {:cast, 1, term}] do
          {:ok, sent} = envelope |> Codec.frame() |> Codec.decode()
          bytes = elem(sent, 2)
          assert is_binary(bytes)
          assert {:ok, Codec.name(term), term} == Codec.payload(bytes)
        end
      end
    end

    test "any other envelope is framed as it is" do
      for envelope <- [:here, {:ack, 3}, {:fail, 1, :busy}, {:ping, 1, 2}],
          do: assert(Codec.frame(envelope) == Codec.encode(envelope))
    end

    test "an atom this side never loaded is not understood, and is not made" do
      name = "hermetic_codec_never_#{System.unique_integer([:positive])}"
      bytes = <<131, 104, 2, 119, byte_size(name), name::binary, 97, 1>>
      assert {:error, :not_understood} = Codec.payload(bytes)
      # Bytes that are no term at all are the same to a receiver.
      assert {:error, :not_understood} = Codec.payload(<<1, 2, 3>>)
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "what is not plain, or compressed, is refused as not plain" do
      assert {:error, :not_plain} = Codec.payload(Codec.encode({:note, self()}))
      assert {:error, :not_plain} = Codec.payload(Codec.encode(Generators.deep(:leaf, 17)))
      big = :erlang.term_to_binary(String.duplicate("x", 10_000), compressed: 9)
      assert <<131, 80, _::binary>> = big
      assert {:error, :not_plain} = Codec.payload(big)
    end
  end

  describe "say/1 and named/1 (#68)" do
    property "what is plain is said as its bytes, named as its term is" do
      check all(term <- Generators.plain(), max_runs: 300) do
        assert {:ok, bytes} = Codec.say(term)
        assert bytes == Codec.encode(term)
        assert Codec.named(bytes) == Codec.name(term)
        assert {:ok, Codec.name(term), term} == Codec.payload(bytes)
      end
    end

    property "what is not plain is never said" do
      check all(term <- Generators.tainted(), max_runs: 300) do
        assert {:error, :not_plain} = Codec.say(term)
      end
    end

    test "a name is read from the first bytes, in every form an atom is written in" do
      for name <- [:charge, :é, String.to_atom(String.duplicate("a", 255))] do
        for message <- [name, {name}, {name, 1, "x"}] do
          assert Codec.named(:erlang.term_to_binary(message)) == name
          # The latin-1 forms an older encoder writes.
          assert Codec.named(:erlang.term_to_binary(message, minor_version: 0)) == name
        end
      end

      big = List.to_tuple([:big | List.duplicate(0, 300)])
      assert <<131, 105, _::binary>> = :erlang.term_to_binary(big)
      assert Codec.named(:erlang.term_to_binary(big)) == :big
    end

    test "what has no name, or names an atom this side never loaded, is nil and makes no atom" do
      for message <- [{}, {"charge", 1}, [:charge], 42, %{a: 1}] do
        assert Codec.named(:erlang.term_to_binary(message)) == nil
      end

      name = "hermetic_named_never_#{System.unique_integer([:positive])}"
      assert Codec.named(<<131, 104, 2, 119, byte_size(name), name::binary, 97, 1>>) == nil
      assert Codec.named(<<131, 119, byte_size(name), name::binary>>) == nil
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end

      for bytes <- [<<>>, <<131>>, <<131, 104>>, <<131, 119, 200, "ab">>, <<1, 2, 3>>],
          do: assert(Codec.named(bytes) == nil)
    end
  end

  describe "plain?/2 walks maps and tuples where they are (#74)" do
    property "it says what the walk that made lists of them said, for any term" do
      check all(
              term <-
                StreamData.one_of([small_term(), Generators.plain(), Generators.tainted()]),
              depth <- StreamData.integer(0..18),
              max_runs: 500
            ) do
        assert Codec.plain?(term, depth) == listed?(term, depth)
      end
    end

    test "it reads every element of a tuple and every pair of a map" do
      for at <- [0, 1, 50, 99] do
        tuple = List.to_tuple(List.replace_at(List.duplicate(1, 100), at, self()))
        refute Codec.plain?(tuple)
        refute Codec.plain?(Map.new(Enum.with_index(Tuple.to_list(tuple), &{&2, &1})))
        refute Codec.plain?(%{{:key, at} => 1, self() => 2})
      end

      assert Codec.plain?(Map.new(1..100, &{&1, {&1}}))
      assert Codec.plain?(List.to_tuple(Enum.to_list(1..100)))
    end
  end

  # plain?/2 as it was before #74: lists of a map's pairs and a tuple's
  # elements made, and walked.
  defp listed?(v, _depth) when is_binary(v) or is_number(v) or is_atom(v), do: true
  defp listed?(_v, 0), do: false
  defp listed?(v, depth) when is_list(v), do: listed_items?(v, depth - 1)

  defp listed?(v, depth) when is_map(v) and not is_struct(v),
    do: Enum.all?(v, fn {k, x} -> listed?(k, depth - 1) and listed?(x, depth - 1) end)

  defp listed?(v, depth) when is_tuple(v), do: listed_items?(Tuple.to_list(v), depth - 1)
  defp listed?(_v, _depth), do: false

  defp listed_items?([], _depth), do: true
  defp listed_items?([v | rest], depth), do: listed?(v, depth) and listed_items?(rest, depth)
  defp listed_items?(_improper, _depth), do: false

  # Terms of every shape, kept small so the property runs in milliseconds.
  defp small_term, do: StreamData.term() |> StreamData.scale(&min(&1, 8))
end
