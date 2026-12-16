defmodule Hermetic.Transport.Frames do
  @moduledoc false
  # Frames out of a stream of bytes, as `packet: 4` finds them: a 4-byte
  # length, then that many bytes. Data only.
  #
  # Once its handshake is done, a link that can (`Hermetic.Transport`'s
  # `stream/1`) carries bytes as they come rather than whole frames. The
  # bytes on the wire are the same; what changes is who finds the frames
  # in them. Then a write can go out a slice at a time, so `send_timeout:`
  # is a limit on each slice and not on a whole frame, and the reader
  # sees bytes arrive while a big frame is still on its way, so a slow
  # link that is moving is not taken for a dead one.
  #
  # The chunks are kept as they came, newest first, and joined once, when
  # a frame is whole: a frame of many megabytes in thousands of chunks is
  # copied once, not once per chunk.

  @enforce_keys [:max]
  defstruct max: 0, chunks: [], size: 0, need: nil

  @type t :: %__MODULE__{
          max: pos_integer(),
          chunks: [binary()],
          size: non_neg_integer(),
          need: non_neg_integer() | nil
        }

  @doc "Nothing read yet; frames of at most `max` bytes."
  @spec new(pos_integer()) :: t()
  def new(max), do: %__MODULE__{max: max}

  @doc "Bytes that came."
  @spec push(t(), binary()) :: t()
  def push(frames, <<>>), do: frames

  def push(%__MODULE__{} = frames, chunk) when is_binary(chunk),
    do: %{frames | chunks: [chunk | frames.chunks], size: frames.size + byte_size(chunk)}

  @doc """
  The next whole frame, if it is all here: `{:ok, frame, frames}`;
  `{:more, frames}` while it is not; `{:error, :emsgsize}` for one whose
  length is over the cap, as `packet_size` says it over a socket. The
  length is read once; until the frame is whole, a chunk costs nothing
  more than being kept.
  """
  @spec take(t()) :: {:ok, binary(), t()} | {:more, t()} | {:error, :emsgsize}
  def take(%__MODULE__{need: nil, size: size} = frames) when size < 4, do: {:more, frames}

  def take(%__MODULE__{need: nil} = frames) do
    <<length::32, _::binary>> = data = joined(frames)

    if length > frames.max,
      do: {:error, :emsgsize},
      else: take(%{frames | chunks: [data], need: length})
  end

  def take(%__MODULE__{need: need, size: size} = frames) when size < need + 4,
    do: {:more, frames}

  def take(%__MODULE__{need: need} = frames) do
    <<_::32, frame::binary-size(^need), rest::binary>> = joined(frames)
    {:ok, frame, kept(frames, rest)}
  end

  @doc "The 4-byte length that goes before a frame of `size` bytes."
  @spec header(non_neg_integer()) :: binary()
  def header(size), do: <<size::32>>

  defp joined(%{chunks: [one]}), do: one
  defp joined(%{chunks: chunks}), do: :erlang.iolist_to_binary(:lists.reverse(chunks))

  defp kept(frames, <<>>), do: %{frames | chunks: [], size: 0, need: nil}
  # What is left of a big join is copied out of it when small, so a few
  # bytes of the next frame do not hold the last one's megabytes.
  defp kept(frames, rest) when byte_size(rest) < 65_536,
    do: %{frames | chunks: [:binary.copy(rest)], size: byte_size(rest), need: nil}

  defp kept(frames, rest), do: %{frames | chunks: [rest], size: byte_size(rest), need: nil}
end
