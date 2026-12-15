defmodule Hermetic.Casts do
  @moduledoc false
  # The rules of casts on one connection, as data: no processes, no sockets.
  #
  # A cast is not answered, so nothing says it arrived. These rules are what
  # lets a sender know anyway, and they are an old design: Liskov and
  # Shrira's call-streams (1988), with a window as AMQP 1.0 grants credit.
  # The model in `formal/tla/Casts.tla` checks them in every order a
  # connection can drop.
  #
  # On each connection, each way:
  #
  #   * **Numbered.** The sender numbers its casts 1, 2, 3. The receiver
  #     takes them only in that order: a number skipped is a gap, and ends
  #     the connection, so nothing is handled past a hole.
  #   * **Acknowledged.** The receiver says the highest number it has
  #     *handled* (`{:ack, n}`, and on every heartbeat), never one it has
  #     only received. Acknowledgements are cumulative.
  #   * **Windowed, in casts and in bytes.** Each side says in the
  #     handshake how many casts, and how many bytes of them as they go on
  #     the wire, it will hold unhandled (`max_casts:`, `max_cast_bytes:`).
  #     A sender keeps within the smaller of that and its own two limits,
  #     so it never holds more than its own limits say, whatever the other
  #     side claims. A cast that would take it past either is told
  #     `{:error, :busy}` and nothing is sent, before anything is lost; a
  #     cast bigger than the whole byte window could never be sent, and is
  #     `{:error, :too_big}`.
  #   * **Handed back.** When the connection ends, the sender still holds
  #     every cast not acknowledged, in order, and is given them.
  #
  # Not acknowledged is not the same as not handled. A cast can be handled
  # and its acknowledgement lost with the connection; no protocol can tell
  # the sender which (Saltzer, Reed and Clark, "End-to-End Arguments",
  # 1984). So what is handed back *may* have been handled, and what was
  # acknowledged *was*. Nothing is resent here: whether to say it again is
  # for the application, which knows whether twice is harmless.
  #
  # A cast's size is the bytes of its frame as written: the sender counts
  # the bytes it writes, the receiver the bytes it reads, the same bytes.
  # So a sender that keeps to its window never takes the receiver past its
  # own: what the receiver holds unhandled is a part of what the sender
  # holds unacknowledged.
  #
  # A new connection starts both ways again from 1.

  @typedoc "What one side holds of the casts it has sent on a connection."
  @type sender :: %{
          next: non_neg_integer(),
          acked: non_neg_integer(),
          window: pos_integer(),
          bytes: pos_integer(),
          used: non_neg_integer(),
          unacked: :queue.queue({pos_integer(), term(), non_neg_integer()})
        }

  @typedoc "What one side holds of the casts it has been sent on a connection."
  @type receiver :: %{
          received: non_neg_integer(),
          handled: non_neg_integer(),
          told: non_neg_integer(),
          window: pos_integer(),
          bytes: pos_integer(),
          used: non_neg_integer(),
          sizes: :queue.queue(non_neg_integer())
        }

  # ---- sending ----

  @doc """
  A connection's sender, holding up to `window` casts and `bytes` bytes
  of them unacknowledged. The peer gives the smaller of what the other
  side said and its own `max_casts:` and `max_cast_bytes:`.
  """
  @spec sender(pos_integer(), pos_integer()) :: sender()
  def sender(window, bytes)
      when is_integer(window) and window > 0 and is_integer(bytes) and bytes > 0,
      do: %{next: 0, acked: 0, window: window, bytes: bytes, used: 0, unacked: :queue.new()}

  @doc """
  The number the next cast, of `size` bytes, would carry. `{:error,
  :too_big}` when `size` alone is more than the byte window: it can never
  be sent. `{:error, :busy}` when a whole window of casts is
  unacknowledged, or `size` more bytes would take it past the byte
  window: nothing may be sent until the receiver has handled some.
  """
  @spec next(sender(), non_neg_integer()) ::
          {:ok, pos_integer()} | {:error, :busy | :too_big}
  def next(%{next: next, acked: acked, window: window, bytes: bytes, used: used}, size)
      when is_integer(size) and size >= 0 do
    cond do
      size > bytes -> {:error, :too_big}
      next - acked >= window or used + size > bytes -> {:error, :busy}
      true -> {:ok, next + 1}
    end
  end

  @doc "Cast `seq`, `size` bytes, was written to the connection: held until acknowledged."
  @spec sent(sender(), pos_integer(), term(), non_neg_integer()) :: sender()
  def sent(%{next: next, used: used} = s, seq, message, size)
      when seq == next + 1 and is_integer(size) and size >= 0,
      do: %{
        s
        | next: seq,
          used: used + size,
          unacked: :queue.in({seq, message, size}, s.unacked)
      }

  @doc """
  The receiver has handled every cast up to `n`: they, and their bytes,
  are let go. One it could not have (a number never sent, or lower than
  one it already said) is `{:error, :bad_ack}`: the other side is broken
  or hostile.
  """
  @spec acked(sender(), term()) :: {:ok, sender()} | {:error, :bad_ack}
  def acked(%{acked: acked, next: next} = s, n) when is_integer(n) and n >= acked and n <= next do
    {unacked, used} = drop(s.unacked, n, s.used)
    {:ok, %{s | acked: n, unacked: unacked, used: used}}
  end

  def acked(_sender, _n), do: {:error, :bad_ack}

  defp drop(queue, n, used) do
    case :queue.peek(queue) do
      {:value, {seq, _, size}} when seq <= n -> drop(:queue.drop(queue), n, used - size)
      _ -> {queue, used}
    end
  end

  @doc "The casts sent and not acknowledged, oldest first."
  @spec unacknowledged(sender()) :: [term()]
  def unacknowledged(%{unacked: unacked}),
    do: for({_seq, message, _size} <- :queue.to_list(unacked), do: message)

  @doc "Whether every cast up to `seq` has been acknowledged."
  @spec settled?(sender(), non_neg_integer()) :: boolean()
  def settled?(%{acked: acked}, seq), do: acked >= seq

  # ---- receiving ----

  @doc """
  A connection's receiver, which holds up to `window` casts and `bytes`
  bytes of them unhandled (this side's `max_casts:` and
  `max_cast_bytes:`, as it said in the handshake).
  """
  @spec receiver(pos_integer(), pos_integer()) :: receiver()
  def receiver(window, bytes)
      when is_integer(window) and window > 0 and is_integer(bytes) and bytes > 0,
      do: %{
        received: 0,
        handled: 0,
        told: 0,
        window: window,
        bytes: bytes,
        used: 0,
        sizes: :queue.new()
      }

  @doc """
  A cast numbered `seq`, of `size` bytes as it came, has come. Any number
  but the next is `{:error, :gap}`; one that would leave more than the
  window holds unhandled, in casts or in bytes, is `{:error, :overloaded}`
  (the sender ignored the window it was given).
  """
  @spec arrived(receiver(), term(), non_neg_integer()) ::
          {:ok, receiver()} | {:error, :gap | :overloaded}
  def arrived(%{received: received, handled: handled, window: window} = r, seq, size)
      when is_integer(size) and size >= 0 do
    cond do
      seq !== received + 1 ->
        {:error, :gap}

      received - handled >= window or r.used + size > r.bytes ->
        {:error, :overloaded}

      true ->
        {:ok, %{r | received: seq, used: r.used + size, sizes: :queue.in(size, r.sizes)}}
    end
  end

  @doc """
  The sender says it has sent `sent` casts so far (on a heartbeat). Over
  a link that keeps order, all of them are here by now; fewer is a gap,
  even when the cast lost was the last one sent.
  """
  @spec check(receiver(), term()) :: :ok | {:error, :gap}
  def check(%{received: received}, sent), do: if(sent === received, do: :ok, else: {:error, :gap})

  @doc """
  Cast `seq` has been handled, and its bytes are let go. They are handled
  in order, one at a time.
  """
  @spec handled(receiver(), pos_integer()) :: receiver()
  def handled(%{handled: handled, received: received} = r, seq)
      when seq == handled + 1 and seq <= received do
    {:value, size} = :queue.peek(r.sizes)
    %{r | handled: seq, used: r.used - size, sizes: :queue.drop(r.sizes)}
  end

  @doc """
  The acknowledgement to send now, if one is due: when everything
  received has been handled (so a sender waiting on the last cast of a
  burst hears at once), or when half a window has been handled since the
  last one (so a sender in a flood is never held at a full window for a
  heartbeat).
  """
  @spec due(receiver()) :: {:ack, pos_integer(), receiver()} | nil
  def due(%{handled: handled, told: told, received: received, window: window} = r) do
    if handled > told and (handled == received or handled - told >= max(div(window, 2), 1)),
      do: {:ack, handled, %{r | told: handled}},
      else: nil
  end

  @doc "What a heartbeat carries: how far this side has handled. Counts as told."
  @spec heartbeat(receiver()) :: {non_neg_integer(), receiver()}
  def heartbeat(%{handled: handled} = r), do: {handled, %{r | told: handled}}
end
