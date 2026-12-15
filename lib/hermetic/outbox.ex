defmodule Hermetic.Outbox do
  @moduledoc false
  # What a connection has handed its writer and the writer has not yet
  # written, in bytes, as data: no process, no socket. `Hermetic.Peer`
  # does what these functions say.
  #
  # A peer never writes to its socket itself: it hands each frame, in
  # order, to a writer process of the connection's, and keeps reading. So
  # two sides each writing to the other never wait on each other (each
  # still reads, so each writer's bytes are taken). What it holds back is
  # counted here, against `max_send_queue_bytes:`:
  #
  #   * a call or a cast is let go only while there is `room?/2`: past the
  #     limit it is `{:error, :busy}`, and nothing is queued, so it was
  #     never sent;
  #   * what the peer must send whatever (replies, acknowledgements,
  #     heartbeats, `:replaced`) is queued anyway, and a connection whose
  #     queue is `over?/1`, twice the limit, is closed as `:overloaded`:
  #     the other side is not reading what it asked for.
  #
  # The writer says how much it has written (`written/2`). Bytes are never
  # lost from the count: what was queued is what was written plus what is
  # pending.

  @typedoc "`queued`: bytes handed to the writer; `written`: bytes it says it wrote."
  @type t :: %{queued: non_neg_integer(), written: non_neg_integer(), limit: pos_integer()}

  @doc "Nothing queued. `limit` is `max_send_queue_bytes:`."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0, do: %{queued: 0, written: 0, limit: limit}

  @doc "`bytes` more were handed to the writer."
  @spec queued(t(), non_neg_integer()) :: t()
  def queued(%{queued: queued} = outbox, bytes) when is_integer(bytes) and bytes >= 0,
    do: %{outbox | queued: queued + bytes}

  @doc """
  The writer wrote `bytes` more. Never more than are pending: the writer
  writes only what it was handed.
  """
  @spec written(t(), non_neg_integer()) :: t()
  def written(%{written: written} = outbox, bytes)
      when is_integer(bytes) and bytes >= 0 and bytes <= outbox.queued - written,
      do: %{outbox | written: written + bytes}

  @doc "Bytes handed to the writer and not yet written."
  @spec pending(t()) :: non_neg_integer()
  def pending(%{queued: queued, written: written}), do: queued - written

  @doc """
  Whether a call or cast of `bytes` may be queued: it fits under the
  limit, or nothing is pending and it is no more than twice the limit (so
  a frame bigger than the limit still goes, alone, and never one that
  would close the connection as over).
  """
  @spec room?(t(), non_neg_integer()) :: boolean()
  def room?(%{limit: limit} = outbox, bytes) do
    pending = pending(outbox)
    (pending == 0 and bytes <= 2 * limit) or pending + bytes <= limit
  end

  @doc "Whether what is pending has passed twice the limit: the connection is closed."
  @spec over?(t()) :: boolean()
  def over?(%{limit: limit} = outbox), do: pending(outbox) > 2 * limit
end
