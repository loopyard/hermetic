defmodule Hermetic.Test.Generators do
  @moduledoc """
  StreamData generators for what may and may not be said: plain data, and
  the things a hostile peer might send in its place.
  """
  import StreamData

  @doc "A scalar that is plain data. Atoms are ones that already exist."
  def scalar do
    one_of([
      member_of([:ok, :error, nil, true, false, :grant, :note, :charge]),
      integer(),
      # A bignum: plain, and bounded only by the frame.
      map(integer(1..200), &Bitwise.bsl(1, &1)),
      float(),
      binary(max_length: 32),
      string(:utf8, max_length: 16)
    ])
  end

  @doc "Plain data: scalars, and lists, tuples and maps of them, a few levels deep."
  def plain, do: nested(scalar())

  @doc "A message as custom has it: a name, or a tuple that starts with one."
  def message do
    one_of([
      member_of([:ping, :whoami, :boom]),
      map({member_of([:grant, :note, :charge]), list_of(plain(), max_length: 4)}, fn {name,
                                                                                      fields} ->
        List.to_tuple([name | fields])
      end)
    ])
  end

  @doc "Things a hostile peer might send in place of data: none is plain."
  def hostile do
    member_of([
      self(),
      make_ref(),
      fn -> :ok end,
      &IO.puts/1,
      %URI{},
      <<1::3>>,
      [1 | 2],
      [self()],
      %{self() => 1},
      {:ok, make_ref()}
    ])
  end

  @doc "Data that is plain but for one hostile thing somewhere inside it."
  def tainted do
    bind(hostile(), fn bad ->
      one_of([
        constant(bad),
        map(list_of(plain(), max_length: 3), &(&1 ++ [bad])),
        map(list_of(plain(), max_length: 3), &List.to_tuple([:grant, bad | &1])),
        map(plain(), &%{&1 => bad}),
        map(plain(), &%{"key" => [&1, {bad}]})
      ])
    end)
  end

  @doc "`leaf` under `depth` lists, tuples or maps."
  def deep(leaf, depth) do
    Enum.reduce(1..depth//1, leaf, fn n, acc ->
      case rem(n, 3) do
        0 -> [acc]
        1 -> {acc}
        2 -> %{k: acc}
      end
    end)
  end

  defp nested(leaf) do
    tree(leaf, fn child ->
      one_of([
        list_of(child, max_length: 4),
        map(list_of(child, max_length: 4), &List.to_tuple/1),
        map_of(scalar(), child, max_length: 3)
      ])
    end)
    |> scale(&min(&1, 12))
  end
end
