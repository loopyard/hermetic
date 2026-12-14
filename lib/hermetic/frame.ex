defmodule Hermetic.Frame do
  @moduledoc false
  # The handshake's frames from a peer that hasn't proven anything yet,
  # read as bytes rather than decoded. Each has a fixed shape: a tuple of
  # atoms, small integers and binaries. A frame of any other shape is
  # refused unread, so a stranger can't make this side build a term (a
  # 64 KB frame of nested lists is a megabyte once decoded).
  #
  # Fields:
  #   {:atom, atom}        that atom
  #   :atom                an atom that already exists here
  #   :int                 an integer of up to 32 bits
  #   {:binary, min, max}  a binary of min to max bytes
  #   {:mac, max}          a binary of up to `max` bytes, or nil (no secret)

  @type field ::
          {:atom, atom()}
          | :atom
          | :int
          | {:binary, non_neg_integer(), non_neg_integer()}
          | {:mac, non_neg_integer()}

  @doc """
  The tuple in `frame`, if it is a tuple of exactly `fields`; `:error`
  otherwise. With `prefix: true`, only the first `length(fields)`
  elements of a tuple of `arity` are read, and the rest are skipped
  unread: `{:ok, list}`.
  """
  @spec read(binary(), [field()]) :: {:ok, tuple()} | :error
  def read(<<131, 104, arity, rest::binary>>, fields) when arity == length(fields) do
    case fields(rest, fields, []) do
      {:ok, values, <<>>} -> {:ok, List.to_tuple(values)}
      _ -> :error
    end
  end

  def read(_frame, _fields), do: :error

  @doc "The first `length(fields)` elements of a tuple of `arity`, the rest unread."
  @spec head(binary(), non_neg_integer(), [field()]) :: {:ok, list()} | :error
  def head(<<131, 104, arity, rest::binary>>, arity, fields) when arity >= length(fields) do
    case fields(rest, fields, []) do
      {:ok, values, _rest} -> {:ok, values}
      _ -> :error
    end
  end

  def head(_frame, _arity, _fields), do: :error

  defp fields(rest, [], acc), do: {:ok, Enum.reverse(acc), rest}

  defp fields(bytes, [field | fields], acc) do
    case field(bytes, field) do
      {:ok, value, rest} -> fields(rest, fields, [value | acc])
      :error -> :error
    end
  end

  defp field(bytes, {:atom, atom}) do
    with {:ok, name, rest} <- atom(bytes),
         true <- name == Atom.to_string(atom),
         do: {:ok, atom, rest},
         else: (_ -> :error)
  end

  defp field(bytes, :atom) do
    with {:ok, name, rest} <- atom(bytes) do
      try do
        {:ok, String.to_existing_atom(name), rest}
      rescue
        ArgumentError -> :error
      end
    end
  end

  defp field(<<97, n, rest::binary>>, :int), do: {:ok, n, rest}
  defp field(<<98, n::signed-32, rest::binary>>, :int), do: {:ok, n, rest}

  defp field(<<109, size::32, rest::binary>>, {:binary, min, max})
       when size >= min and size <= max and byte_size(rest) >= size do
    <<value::binary-size(^size), rest::binary>> = rest
    {:ok, value, rest}
  end

  defp field(<<109, size::32, value::binary-size(size), rest::binary>>, {:mac, max})
       when size <= max,
       do: {:ok, value, rest}

  defp field(bytes, {:mac, _size}) do
    case field(bytes, {:atom, nil}) do
      {:ok, nil, rest} -> {:ok, nil, rest}
      :error -> :error
    end
  end

  defp field(_bytes, _field), do: :error

  # SMALL_ATOM_UTF8, ATOM_UTF8, and the old latin-1 forms, whose names
  # are read as latin-1, as binary_to_term reads them.
  defp atom(<<119, len, name::binary-size(len), rest::binary>>), do: {:ok, name, rest}
  defp atom(<<118, len::16, name::binary-size(len), rest::binary>>), do: {:ok, name, rest}
  defp atom(<<115, len, name::binary-size(len), rest::binary>>), do: {:ok, latin1(name), rest}
  defp atom(<<100, len::16, name::binary-size(len), rest::binary>>), do: {:ok, latin1(name), rest}
  defp atom(_bytes), do: :error

  defp latin1(name), do: :unicode.characters_to_binary(name, :latin1)
end
