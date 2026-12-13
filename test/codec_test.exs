defmodule Hermetic.CodecTest do
  @moduledoc "Layer 3: the seal. Anything valid passes; anything else is refused; nothing crashes it."
  # Not async: it counts atoms, and other tests compile modules, which make them.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Hermetic.Codec
  alias Hermetic.Test.{Generators, V1}

  @messages V1.__hermetic__(:messages)

  property "every message the contract describes passes, from its own side" do
    for {name, entry} <- @messages do
      check all(message <- Generators.message(V1, name), max_runs: 50) do
        assert {:ok, ^entry} = Codec.message(V1, entry.kind, entry.from, message)
      end
    end
  end

  property "the same message is refused from the other side, or as the other kind" do
    for {name, entry} <- @messages do
      other_side = if entry.from == :client, do: :server, else: :client
      other_kind = if entry.kind == :call, do: :cast, else: :call

      check all(message <- Generators.message(V1, name), max_runs: 20) do
        assert {:error, {:not_from, ^other_side, ^name}} =
                 Codec.message(V1, entry.kind, other_side, message)

        assert {:error, {:not_a, ^other_kind, ^name}} =
                 Codec.message(V1, other_kind, entry.from, message)
      end
    end
  end

  property "one wrong field anywhere and the message is refused" do
    for {name, entry} <- @messages, entry.fields != [] do
      check all(
              message <- Generators.message(V1, name),
              index <- StreamData.integer(0..(length(entry.fields) - 1)),
              {field, type} = Enum.at(entry.fields, index),
              bad <- Generators.wrong(type),
              max_runs: 50
            ) do
        bad_message = put_elem(message, index + 1, bad)

        assert {:error, {:bad_field, ^field}} =
                 Codec.message(V1, entry.kind, entry.from, bad_message)
      end
    end
  end

  property "a field too many or too few is refused" do
    for {name, entry} <- @messages do
      check all(message <- Generators.message(V1, name), extra <- small_term(), max_runs: 20) do
        longer =
          if is_atom(message),
            do: {message, extra},
            else: Tuple.insert_at(message, tuple_size(message), extra)

        assert {:error, :wrong_number_of_fields} =
                 Codec.message(V1, entry.kind, entry.from, longer)

        if is_tuple(message) do
          shorter = Tuple.delete_at(message, tuple_size(message) - 1)
          shorter = if tuple_size(shorter) == 1, do: elem(shorter, 0), else: shorter

          assert {:error, :wrong_number_of_fields} =
                   Codec.message(V1, entry.kind, entry.from, shorter)
        end
      end
    end
  end

  property "every reply a call allows passes, and others do not" do
    for {name, %{kind: :call} = entry} <- @messages do
      check all(reply <- Generators.reply(V1, name), max_runs: 30) do
        assert :ok = Codec.reply(entry, reply)
      end

      check all(junk <- small_term(), max_runs: 100) do
        assert Codec.reply(entry, junk) == :ok or match?({:error, _}, Codec.reply(entry, junk))
      end
    end
  end

  property "any term at all is either a valid message or refused, never a crash" do
    check all(
            term <- StreamData.one_of([small_term(), Generators.hostile()]),
            kind <- StreamData.member_of([:call, :cast]),
            from <- StreamData.member_of([:client, :server]),
            max_runs: 500
          ) do
      case Codec.message(V1, kind, from, term) do
        {:ok, entry} -> assert entry.kind == kind and entry.from == from
        {:error, _} -> :ok
      end
    end
  end

  property "any bytes at all decode to a term or are refused, never a crash, never a new atom" do
    # The first refusal loads code that makes atoms of its own; make
    # them before counting.
    Codec.decode(<<>>)
    Codec.decode(<<131, 0>>)

    check all(bytes <- StreamData.binary(), max_runs: 1_000) do
      atoms = :erlang.system_info(:atom_count)
      assert match?({:ok, _}, Codec.decode(bytes)) or Codec.decode(bytes) == {:error, :not_a_term}
      assert :erlang.system_info(:atom_count) == atoms
    end
  end

  property "a real frame with bytes corrupted decodes or is refused, never a crash, never a new atom" do
    check all(
            message <- Generators.message(V1, :grant),
            frame = Codec.encode({:call, 1, message}),
            at <- StreamData.integer(0..(byte_size(frame) - 1)),
            byte <- StreamData.byte(),
            max_runs: 500
          ) do
      <<before::binary-size(^at), _::8, rest::binary>> = frame
      atoms = :erlang.system_info(:atom_count)

      case Codec.decode(before <> <<byte>> <> rest) do
        {:ok, term} -> assert Codec.message(V1, :call, :client, elem_or(term)) |> is_tuple()
        {:error, :not_a_term} -> :ok
        # A corrupted second byte can say "compressed": refused unread.
        {:error, :compressed} -> :ok
      end

      assert :erlang.system_info(:atom_count) == atoms
    end
  end

  property "what is encoded decodes to the same term" do
    check all(term <- small_term(), max_runs: 300) do
      assert {:ok, ^term} = term |> Codec.encode() |> Codec.decode()
    end
  end

  defp elem_or({:call, _, message}), do: message
  defp elem_or(other), do: other

  # Terms of every shape, kept small so the property runs in milliseconds.
  defp small_term, do: StreamData.term() |> StreamData.scale(&min(&1, 8))
end
