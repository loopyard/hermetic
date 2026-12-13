defmodule Hermetic.Test.Generators do
  @moduledoc """
  StreamData generators made from a contract: valid messages and replies
  for any message it declares, and values that are not valid for a type.
  """
  import StreamData

  @doc "A valid message for `name` in `contract`."
  def message(contract, name) do
    entry = contract.__hermetic__(:messages) |> Map.fetch!(name)
    shape(name, entry.fields)
  end

  @doc "A valid reply to the call `name` in `contract`."
  def reply(contract, name) do
    entry = contract.__hermetic__(:messages) |> Map.fetch!(name)
    entry.replies |> Enum.map(fn {reply, fields} -> shape(reply, fields) end) |> one_of()
  end

  defp shape(name, []), do: constant(name)

  defp shape(name, fields) do
    fields
    |> Enum.map(fn {_field, type} -> value(type) end)
    |> fixed_list()
    |> map(&List.to_tuple([name | &1]))
  end

  @doc "A valid value of `type`."
  def value({:string, opts}),
    do:
      string(:utf8, max_length: min(div(Keyword.get(opts, :max, 65_536), 4), 64))
      |> filter(&(byte_size(&1) <= Keyword.get(opts, :max, 65_536)))

  def value({:binary, opts}), do: binary(max_length: Keyword.get(opts, :max, 65_536) |> min(256))

  def value({:integer, opts}) do
    min = Keyword.get(opts, :min, -1_000_000)
    max = Keyword.get(opts, :max, 1_000_000)
    integer(min..max)
  end

  def value({:float, _}), do: float()
  def value({:boolean, _}), do: boolean()
  def value({:one_of, values}), do: member_of(values)
  def value({:optional, type}), do: one_of([constant(nil), value(type)])

  def value({:list, type, opts}),
    do: list_of(value(type), max_length: Keyword.get(opts, :max, 1_000) |> min(20))

  def value({:map, fields}) do
    fields |> Map.new(fn {field, type} -> {field, value(type)} end) |> fixed_map()
  end

  @doc "A value that is never valid for `type`."
  def wrong({:string, opts}) do
    one_of([
      integer(),
      constant(<<0xFF, 0xFE>>),
      constant(String.duplicate("x", Keyword.get(opts, :max, 65_536) + 1)),
      hostile()
    ])
  end

  def wrong({:binary, opts}),
    do:
      one_of([
        integer(),
        constant(:binary.copy("x", Keyword.get(opts, :max, 65_536) + 1)),
        hostile()
      ])

  def wrong({:integer, opts}) do
    out_of_range =
      [
        Keyword.get(opts, :min) && constant(opts[:min] - 1),
        Keyword.get(opts, :max) && constant(opts[:max] + 1)
      ]
      |> Enum.reject(&(&1 in [nil, false]))

    one_of([string(:alphanumeric), float(), hostile() | out_of_range])
  end

  def wrong({:float, _}), do: one_of([integer(), string(:alphanumeric), hostile()])
  def wrong({:boolean, _}), do: one_of([integer(), constant(nil), constant(:maybe), hostile()])

  def wrong({:one_of, _values}),
    do: one_of([constant(:not_one_of_them_ever), integer(1_000_000..2_000_000), hostile()])

  def wrong({:optional, type}), do: wrong(type)
  def wrong({:list, _type, _}), do: one_of([constant(:not_a_list), integer(), hostile()])
  def wrong({:map, _}), do: one_of([constant(%{unexpected: 1}), constant([]), hostile()])

  @doc "Things a hostile peer might send in place of data."
  def hostile do
    member_of([
      self(),
      make_ref(),
      fn -> :ok end,
      &IO.puts/1,
      %URI{},
      {:tuple, :in, :place},
      [self()],
      %{self() => 1}
    ])
  end
end
