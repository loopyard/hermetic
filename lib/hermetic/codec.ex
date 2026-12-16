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
  # Who does which: the caller checks and encodes its message (`say/1`,
  # in `Hermetic.call/3` and `cast/3`) and decodes its reply; the handler's
  # process decodes a call's message and checks and encodes its reply;
  # the inbox decodes a cast. The connection's own process only decodes
  # envelopes, frames bytes, and names a message by its first bytes
  # (`named/1`) for telemetry. So a big message costs the process it
  # belongs to, and holds up no other caller of the connection.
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
  A message or a reply as the bytes it travels as: `{:ok, bytes}` for
  plain data, or `{:error, :not_plain}`. Run where the message is, in
  the caller or the handler's process, not in the connection's: the
  check and the encoding are the costly part of a big message, and the
  connection only frames the bytes (`{:call, ref, bytes, left}`).
  """
  @spec say(term()) :: {:ok, binary()} | {:error, :not_plain}
  def say(message) do
    if plain?(message), do: {:ok, encode(message)}, else: {:error, :not_plain}
  end

  @doc """
  The frame for an envelope after the handshake, with its message or reply
  given as a term: `{:call, ref, message, left}` goes as
  `{:call, ref, encode(message), left}`, and so do a reply and a cast.
  So the envelope always decodes, whatever atoms the message names, and a
  message the other side can't decode fails alone (`payload/1`). The
  connection itself is handed the message's bytes (`say/1`) and encodes
  the envelope around them; this is the same frame, from a term.
  """
  @spec frame(term()) :: binary()
  def frame({:call, ref, message, left}), do: encode({:call, ref, encode(message), left})
  def frame({:reply, ref, reply}), do: encode({:reply, ref, encode(reply)})
  def frame({:cast, seq, message}), do: encode({:cast, seq, encode(message)})
  def frame(envelope), do: encode(envelope)

  @doc """
  The name (`name/1`) of the message `bytes` hold, read from its first
  bytes and without decoding the rest: what telemetry and logs call a
  message the connection has not decoded. Only an atom that exists
  already is named; anything else is nil. For bytes that decode
  (`payload/1`), it is the name of what they decode to.
  """
  @spec named(binary()) :: atom()
  def named(<<131, 104, arity, rest::binary>>) when arity > 0, do: atom_at(rest)
  def named(<<131, 105, arity::32, rest::binary>>) when arity > 0, do: atom_at(rest)
  def named(<<131, rest::binary>>), do: atom_at(rest)
  def named(_bytes), do: nil

  # The atom at the start of `bytes`, in any of the forms an atom is
  # written in, decoded alone and only if it exists here.
  defp atom_at(<<tag, n, name::binary-size(n), _::binary>>) when tag in [115, 119],
    do: existing(<<131, tag, n, name::binary>>)

  defp atom_at(<<tag, n::16, name::binary-size(n), _::binary>>) when tag in [100, 118],
    do: existing(<<131, tag, n::16, name::binary>>)

  defp atom_at(_bytes), do: nil

  defp existing(bytes) do
    case decode(bytes) do
      {:ok, atom} when is_atom(atom) -> atom
      _ -> nil
    end
  end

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

  # Past this many bytes a frame is decoded only if it is a flat envelope.
  @flat 65_536

  @doc """
  Decode a frame the connection read into its envelope, as `decode/1`
  does, except that one over 64 KB must be what every big envelope is
  (a call, a reply, a cast: its message is bytes of its own): a tuple of
  atoms, integers and binaries. Anything else is
  `{:error, :not_an_envelope}`, and is not decoded.

  `binary_to_term` makes a term up to 16 times its bytes (a list of
  empty lists), and the process decoding it holds more again while it
  does: about 37 times, for a 6 MB frame. A tuple of atoms, integers and
  binaries can't grow so: its binaries are its bytes. So a frame the
  connection's own process would only refuse once decoded, of up to
  `max_frame_bytes:`, can't take gigabytes there first.
  """
  @spec envelope(binary()) ::
          {:ok, term()} | {:error, :not_a_term | :compressed | :not_an_envelope}
  def envelope(frame) when byte_size(frame) <= @flat, do: decode(frame)

  def envelope(<<131, 104, arity, rest::binary>> = frame) do
    if flat?(rest, arity), do: decode(frame), else: {:error, :not_an_envelope}
  end

  def envelope(_frame), do: {:error, :not_an_envelope}

  # `n` elements, each an atom, an integer or a binary, and nothing after.
  defp flat?(:error, _n), do: false
  defp flat?(<<>>, 0), do: true
  defp flat?(_rest, 0), do: false
  defp flat?(rest, n), do: flat?(skip(rest), n - 1)

  # What follows the one element at the start, or :error. Atoms: SMALL_ATOM_UTF8, SMALL_ATOM, ATOM_UTF8, ATOM.
  defp skip(<<tag, len, _::binary-size(len), rest::binary>>) when tag in [119, 115], do: rest
  defp skip(<<tag, len::16, _::binary-size(len), rest::binary>>) when tag in [118, 100], do: rest
  # Integers: SMALL_INTEGER, INTEGER, SMALL_BIG.
  defp skip(<<97, _, rest::binary>>), do: rest
  defp skip(<<98, _::32, rest::binary>>), do: rest
  defp skip(<<110, len, _sign, _::binary-size(len), rest::binary>>), do: rest
  # Binaries: BINARY.
  defp skip(<<109, len::32, _::binary-size(len), rest::binary>>), do: rest
  defp skip(_other), do: :error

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

  # Walked where they are: no list of a map's pairs or a tuple's
  # elements is made on the way.
  def plain?(v, depth) when is_map(v) and not is_struct(v),
    do: plain_pairs?(:maps.next(:maps.iterator(v)), depth - 1)

  def plain?(v, depth) when is_tuple(v), do: plain_elements?(v, tuple_size(v), depth - 1)
  def plain?(_v, _depth), do: false

  defp plain_items?([], _depth), do: true
  defp plain_items?([v | rest], depth), do: plain?(v, depth) and plain_items?(rest, depth)
  defp plain_items?(_improper, _depth), do: false

  defp plain_pairs?({k, v, rest}, depth),
    do: plain?(k, depth) and plain?(v, depth) and plain_pairs?(:maps.next(rest), depth)

  defp plain_pairs?(_none, _depth), do: true

  # The elements from the `i`th back to the first.
  defp plain_elements?(_tuple, 0, _depth), do: true

  defp plain_elements?(tuple, i, depth),
    do: plain?(:erlang.element(i, tuple), depth) and plain_elements?(tuple, i - 1, depth)
end
