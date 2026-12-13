defmodule Hermetic.Codec do
  @moduledoc """
  Bytes on the wire and back, and every message checked against its
  contract.

  A frame is `:erlang.term_to_binary/1` of an envelope. It is decoded with
  `[:safe]`, so no atom is made that does not already exist, and then
  checked: an envelope Hermetic does not know, a message the contract does
  not describe, or a field of the wrong type or size is refused.
  """

  @default_bytes 65_536
  @default_items 1_000

  @type entry :: %{
          kind: :call | :cast,
          name: atom(),
          from: :client | :server,
          fields: list(),
          replies: map() | nil
        }

  @doc "Encode an envelope."
  @spec encode(term()) :: binary()
  def encode(envelope), do: :erlang.term_to_binary(envelope)

  @doc "Decode a frame into an envelope term: `{:ok, term}` or `{:error, :not_a_term}`."
  @spec decode(binary()) :: {:ok, term()} | {:error, :not_a_term}
  def decode(binary) when is_binary(binary) do
    {:ok, :erlang.binary_to_term(binary, [:safe])}
  rescue
    ArgumentError -> {:error, :not_a_term}
  end

  @doc """
  Check `message` is one `contract` lets `from` (`:client` or `:server`)
  send as `kind`. Gives the contract's entry for it.
  """
  @spec message(module(), :call | :cast, :client | :server, term()) ::
          {:ok, entry()} | {:error, term()}
  def message(contract, kind, from, message) do
    with {:ok, name, values} <- split(message),
         {:ok, entry} <- entry(contract, name),
         true <- entry.kind == kind || {:error, {:not_a, kind, name}},
         true <- entry.from == from || {:error, {:not_from, from, name}},
         :ok <- fields(entry.fields, values) do
      {:ok, entry}
    end
  end

  @doc "Check `reply` is one the contract allows for the call `entry`."
  @spec reply(entry(), term()) :: :ok | {:error, term()}
  def reply(entry, reply) do
    with {:ok, name, values} <- split(reply),
         {:ok, fields} <- Map.fetch(entry.replies, name) |> or_error({:no_such_reply, entry.name}) do
      fields(fields, values)
    end
  end

  defp entry(contract, name) do
    contract.__hermetic__(:messages) |> Map.fetch(name) |> or_error({:no_such_message, name})
  end

  defp or_error({:ok, _} = ok, _), do: ok
  defp or_error(:error, reason), do: {:error, reason}

  defp split(name) when is_atom(name) and name not in [nil, true, false], do: {:ok, name, []}

  defp split(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    case Tuple.to_list(tuple) do
      [name | values] when is_atom(name) -> {:ok, name, values}
      _ -> {:error, :not_a_message}
    end
  end

  defp split(_), do: {:error, :not_a_message}

  defp fields(fields, values) when length(fields) == length(values) do
    fields
    |> Enum.zip(values)
    |> Enum.reduce_while(:ok, fn {{field, type}, value}, :ok ->
      if valid?(type, value), do: {:cont, :ok}, else: {:halt, {:error, {:bad_field, field}}}
    end)
  end

  defp fields(_fields, _values), do: {:error, :wrong_number_of_fields}

  @doc false
  def valid?({:string, opts}, v),
    do:
      is_binary(v) and byte_size(v) <= Keyword.get(opts, :max, @default_bytes) and
        String.valid?(v)

  def valid?({:binary, opts}, v),
    do: is_binary(v) and byte_size(v) <= Keyword.get(opts, :max, @default_bytes)

  def valid?({:integer, opts}, v) do
    is_integer(v) and v >= Keyword.get(opts, :min, v) and v <= Keyword.get(opts, :max, v)
  end

  def valid?({:float, _}, v), do: is_float(v)
  def valid?({:boolean, _}, v), do: is_boolean(v)
  def valid?({:one_of, values}, v), do: v in values
  def valid?({:optional, _type}, nil), do: true
  def valid?({:optional, type}, v), do: valid?(type, v)

  def valid?({:list, type, opts}, v) when is_list(v) do
    length(v) <= Keyword.get(opts, :max, @default_items) and Enum.all?(v, &valid?(type, &1))
  end

  def valid?({:map, fields}, v) when is_map(v) and not is_struct(v) do
    map_size(v) == length(fields) and
      Enum.all?(fields, fn {field, type} ->
        Map.has_key?(v, field) and valid?(type, Map.fetch!(v, field))
      end)
  end

  def valid?(_type, _v), do: false
end
