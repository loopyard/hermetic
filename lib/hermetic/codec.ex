defmodule Hermetic.Codec do
  @moduledoc false
  # Bytes on the wire and back, and every message checked against its
  # contract.
  #
  # A frame is `:erlang.term_to_binary/1` of an envelope. It is decoded with
  # `[:safe]`, so no atom is made that does not already exist, and then
  # checked: an envelope Hermetic does not know, a message the contract does
  # not describe, or a field of the wrong type or size is refused.
  #
  # A compressed frame is refused before it is decoded. `binary_to_term`
  # inflates compressed terms whatever `[:safe]` says, so a frame of a few
  # hundred kilobytes could become gigabytes in memory before any check,
  # from a peer that has not yet said who it is.

  @default_bytes 65_536
  @default_items 1_000
  @default_plain 10_000
  @plain_depth 16
  @min_int -Bitwise.bsl(1, 63)
  @max_int Bitwise.bsl(1, 63) - 1

  @doc false
  # What a type's options are when not given, so a contract that writes a
  # default out is the same type as one that leaves it.
  @spec defaults() :: %{atom() => Hermetic.Contract.options()}
  def defaults,
    do: %{
      string: [max: @default_bytes],
      binary: [max: @default_bytes],
      integer: [min: @min_int, max: @max_int],
      list: [max: @default_items],
      map_of: [max: @default_items],
      plain: [max: @default_plain]
    }

  @typedoc "A contract's description of one message (`replies` nil for a cast)."
  @type entry :: %{
          kind: :call | :cast,
          name: atom(),
          from: Hermetic.Contract.role() | :either,
          fields: Hermetic.Contract.fields(),
          replies: %{atom() => Hermetic.Contract.fields()} | nil
        }

  @typedoc "Why a message or reply is not one the contract allows."
  @type error ::
          :not_a_message
          | :wrong_number_of_fields
          | {:bad_field, atom()}
          | {:no_such_message, atom()}
          | {:no_such_reply, atom()}
          | {:not_a, :call | :cast, atom()}
          | {:not_from, Hermetic.Contract.role(), atom()}

  @doc "Encode an envelope."
  @spec encode(term()) :: binary()
  def encode(envelope), do: :erlang.term_to_binary(envelope)

  @doc """
  Decode a frame into an envelope term: `{:ok, term}`, or
  `{:error, :not_a_term}`, or `{:error, :compressed}` for a compressed
  term, which is never inflated.
  """
  @spec decode(binary()) :: {:ok, term()} | {:error, :not_a_term | :compressed}
  def decode(<<131, 80, _::binary>>), do: {:error, :compressed}

  def decode(binary) when is_binary(binary) do
    {:ok, :erlang.binary_to_term(binary, [:safe])}
  rescue
    ArgumentError -> {:error, :not_a_term}
  end

  @doc """
  Check `message` is one `contract` lets `from` (`:client` or `:server`)
  send as `kind`. Gives the contract's entry for it.
  """
  @spec message(module(), :call | :cast, Hermetic.Contract.role(), term()) ::
          {:ok, entry()} | {:error, error()}
  def message(contract, kind, from, message) do
    with {:ok, name, values} <- split(message),
         {:ok, entry} <- entry(contract, name),
         true <- entry.kind == kind || {:error, {:not_a, kind, name}},
         true <- entry.from in [from, :either] || {:error, {:not_from, from, name}},
         :ok <- fields(entry.fields, values) do
      {:ok, entry}
    end
  end

  @doc "Check `reply` is one the contract allows for the call `entry`."
  @spec reply(entry(), term()) :: :ok | {:error, error()}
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

  # A message or reply with no fields is its bare name, never a one-tuple:
  # `{:refused}` would reach a caller's `case` that matches `:refused`.
  defp split(tuple) when is_tuple(tuple) and tuple_size(tuple) > 1 do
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
  @spec valid?(Hermetic.Contract.field_type(), term()) :: boolean()
  def valid?({:string, opts}, v),
    do:
      is_binary(v) and byte_size(v) <= Keyword.get(opts, :max, @default_bytes) and
        String.valid?(v)

  def valid?({:binary, opts}, v),
    do: is_binary(v) and byte_size(v) <= Keyword.get(opts, :max, @default_bytes)

  # Without bounds an integer is one that fits in 64 bits, signed: a
  # bignum of hundreds of kilobytes is cheap to send and dear to handle.
  def valid?({:integer, opts}, v) do
    is_integer(v) and v >= Keyword.get(opts, :min, @min_int) and
      v <= Keyword.get(opts, :max, @max_int)
  end

  def valid?({:float, _}, v), do: is_float(v)
  def valid?({:boolean, _}, v), do: is_boolean(v)
  def valid?({:one_of, values}, v), do: v in values
  def valid?({:optional, _type}, nil), do: true
  def valid?({:optional, type}, v), do: valid?(type, v)

  # Walked once, stopping at the first item past `max` or the first bad
  # one; an improper list is refused rather than raising.
  def valid?({:list, type, opts}, v) when is_list(v),
    do: items?(v, type, Keyword.get(opts, :max, @default_items))

  def valid?({:map, fields}, v) when is_map(v) and not is_struct(v) do
    map_size(v) == length(fields) and
      Enum.all?(fields, fn {field, type} ->
        Map.has_key?(v, field) and valid?(type, Map.fetch!(v, field))
      end)
  end

  def valid?({:map_of, key, value, opts}, v) when is_map(v) and not is_struct(v) do
    map_size(v) <= Keyword.get(opts, :max, @default_items) and
      Enum.all?(v, fn {k, x} -> valid?(key, k) and valid?(value, x) end)
  end

  def valid?({:tuple, types}, v) when is_tuple(v) and tuple_size(v) == length(types),
    do: types |> Enum.zip(Tuple.to_list(v)) |> Enum.all?(fn {type, x} -> valid?(type, x) end)

  def valid?({:plain, opts}, v),
    do: json(v, Keyword.get(opts, :max, @default_plain), @plain_depth) != false

  def valid?(_type, _v), do: false

  # Plain data as JSON has it, counted as it is walked: what is left of the
  # `max` items it may hold, or false at the first thing it may not.
  defp json(_v, left, _depth) when left <= 0, do: false
  defp json(_v, _left, depth) when depth < 0, do: false

  defp json(v, left, _depth) when is_binary(v),
    do: if(String.valid?(v), do: left - 1, else: false)

  defp json(v, left, _depth) when is_integer(v) and v >= @min_int and v <= @max_int, do: left - 1
  defp json(v, _left, _depth) when is_integer(v), do: false
  defp json(v, left, _depth) when is_float(v) or is_boolean(v) or is_nil(v), do: left - 1
  defp json([], left, _depth), do: left - 1

  defp json([v | rest], left, depth) do
    with left when left != false <- json(v, left, depth - 1),
         do: if(is_list(rest), do: json(rest, left, depth), else: false)
  end

  defp json(v, left, depth) when is_map(v) and not is_struct(v) do
    Enum.reduce_while(v, left - 1, fn
      {k, x}, left when is_binary(k) ->
        with left when left != false <- json(k, left, depth - 1),
             left when left != false <- json(x, left, depth - 1) do
          {:cont, left}
        else
          _ -> {:halt, false}
        end

      _, _ ->
        {:halt, false}
    end)
  end

  defp json(_v, _left, _depth), do: false

  defp items?([], _type, _left), do: true

  defp items?([v | rest], type, left) when left > 0,
    do: valid?(type, v) and items?(rest, type, left - 1)

  defp items?(_, _type, _left), do: false

  @doc """
  Whether `v` is plain data (binaries, numbers, atoms, and proper lists,
  tuples and maps of them), at most `depth` deep. What a contract's pins
  may hold.
  """
  @spec plain?(term(), non_neg_integer()) :: boolean()
  def plain?(v, depth \\ 16)
  def plain?(v, _depth) when is_binary(v) or is_number(v) or is_atom(v), do: true
  def plain?(_v, 0), do: false
  def plain?(v, depth) when is_list(v), do: plain_items?(v, depth - 1)

  def plain?(v, depth) when is_map(v) and not is_struct(v),
    do: Enum.all?(v, fn {k, x} -> plain?(k, depth - 1) and plain?(x, depth - 1) end)

  def plain?(v, depth) when is_tuple(v), do: plain_items?(Tuple.to_list(v), depth - 1)
  def plain?(_v, _depth), do: false

  defp plain_items?([], _depth), do: true
  defp plain_items?([v | rest], depth), do: plain?(v, depth) and plain_items?(rest, depth)
  defp plain_items?(_improper, _depth), do: false

  @doc """
  Check a hello against what the contract says of it (`fields`, or nil
  when it says nothing). A described hello is a map with only those keys;
  a field that is `{:optional, _}` may be left out. A contract that
  describes no hello takes only `%{}`.
  """
  @spec hello(Hermetic.Contract.fields() | nil, term()) ::
          :ok | {:error, :bad_hello | {:bad_hello, atom()}}
  def hello(nil, hello), do: if(hello == %{}, do: :ok, else: {:error, :bad_hello})

  def hello(fields, hello) when is_map(hello) and not is_struct(hello) do
    known = Map.new(fields)

    cond do
      map_size(hello) > length(fields) ->
        {:error, :bad_hello}

      not Enum.all?(Map.keys(hello), &is_map_key(known, &1)) ->
        {:error, :bad_hello}

      true ->
        Enum.find_value(fields, :ok, fn {field, type} ->
          case Map.fetch(hello, field) do
            {:ok, v} ->
              if valid?(type, v), do: nil, else: {:error, {:bad_hello, field}}

            :error ->
              if match?({:optional, _}, type), do: nil, else: {:error, {:bad_hello, field}}
          end
        end)
    end
  end

  def hello(_fields, _hello), do: {:error, :bad_hello}
end
