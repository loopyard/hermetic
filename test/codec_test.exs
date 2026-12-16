defmodule Hermetic.CodecTest do
  @moduledoc """
  What may be said: plain data, and nothing else. Anything plain passes;
  anything else is refused; nothing crashes it.
  """
  # Not async: it checks atoms are not made, and other tests compile modules.
  use ExUnit.Case, async: false
  use ExUnitProperties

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

  # Terms of every shape, kept small so the property runs in milliseconds.
  defp small_term, do: StreamData.term() |> StreamData.scale(&min(&1, 8))
end
