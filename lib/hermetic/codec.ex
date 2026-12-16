defmodule Hermetic.Codec do
  @moduledoc false
  # Bytes on the wire and back, and what may be said: plain data.
  #
  # A frame is `:erlang.term_to_binary/1` of an envelope. It is decoded with
  # `[:safe]`, so no atom is made that does not already exist, and then
  # checked: an envelope Hermetic does not know is refused, and so is a
  # message, a reply or a hello that is not plain data (`plain?/2`).
  #
  # A message or a reply travels inside its envelope as bytes of its own
  # (`frame/1`), decoded on its own (`payload/1`). An atom this side has
  # never loaded, from a build of the other side that is newer, then fails
  # that one message, not the frame and so not the connection.
  #
  # Plain data is binaries, numbers, atoms, and proper lists, tuples and
  # maps of them, at most 16 deep. So a process id, a reference, a port, a
  # function, a bitstring that is not whole bytes, a struct or an improper
  # list never reaches a handler, and none is sent. How big a message is,
  # is the frame's limit (`max_frame_bytes:`); what it means is for the
  # handler that matches it (`Hermetic.Handler`).
  #
  # A compressed frame is refused before it is decoded. `binary_to_term`
  # inflates compressed terms whatever `[:safe]` says, so a frame of a few
  # hundred kilobytes could become gigabytes in memory before any check,
  # from a peer that has not yet said who it is.

  @doc "Encode a term: an envelope, or a payload."
  @spec encode(term()) :: binary()
  def encode(envelope), do: :erlang.term_to_binary(envelope)

  @doc """
  The frame for an envelope after the handshake, with its message or reply
  as a payload of its own: `{:call, ref, message, left}` goes as
  `{:call, ref, encode(message), left}`, and so do a reply and a cast.
  So the envelope always decodes, whatever atoms the message names, and a
  message the other side can't decode fails alone (`payload/1`).
  """
  @spec frame(term()) :: binary()
  def frame({:call, ref, message, left}), do: encode({:call, ref, encode(message), left})
  def frame({:reply, ref, reply}), do: encode({:reply, ref, encode(reply)})
  def frame({:cast, seq, message}), do: encode({:cast, seq, encode(message)})
  def frame(envelope), do: encode(envelope)

  @doc """
  A message or a reply from the bytes it travelled as: `{:ok, name,
  message}` for plain data, `{:error, :not_understood}` for bytes that
  don't decode here (an atom this side has never loaded, most often:
  the other side's code is newer), or `{:error, :not_plain}` for
  anything else that may not be said, a compressed term included.
  """
  @spec payload(binary()) :: {:ok, atom(), term()} | {:error, :not_understood | :not_plain}
  def payload(bytes) do
    case decode(bytes) do
      {:ok, message} ->
        case message(message) do
          {:ok, name} -> {:ok, name, message}
          error -> error
        end

      {:error, :not_a_term} ->
        {:error, :not_understood}

      {:error, :compressed} ->
        {:error, :not_plain}
    end
  end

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
  Whether `message` (a message or a reply) may be said: `{:ok, name}` for
  plain data, with its name (`name/1`), or `{:error, :not_plain}`.
  """
  @spec message(term()) :: {:ok, atom()} | {:error, :not_plain}
  def message(message) do
    if plain?(message), do: {:ok, name(message)}, else: {:error, :not_plain}
  end

  @doc """
  What telemetry and logs call a message: itself when it is an atom, its
  first element when it is a tuple that starts with one (`{:charge, card,
  cents}` is `:charge`), and nil otherwise.
  """
  @spec name(term()) :: atom()
  def name(message) when is_atom(message), do: message

  def name(message) when is_tuple(message) and tuple_size(message) > 0 do
    case :erlang.element(1, message) do
      name when is_atom(name) -> name
      _ -> nil
    end
  end

  def name(_message), do: nil

  @doc """
  Whether `hello` is one a side may say: a map, not a struct, of plain
  data.
  """
  @spec hello(term()) :: :ok | {:error, :bad_hello}
  def hello(hello) when is_map(hello) and not is_struct(hello) do
    if plain?(hello), do: :ok, else: {:error, :bad_hello}
  end

  def hello(_hello), do: {:error, :bad_hello}

  @doc """
  Whether `v` is plain data (binaries, numbers, atoms, and proper lists,
  tuples and maps of them), at most `depth` deep.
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
end
