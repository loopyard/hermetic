defmodule Hermetic.Casts do
  @moduledoc """
  The rules of casts on one connection, as data: no processes, no sockets.

  A cast is not answered, so nothing says it arrived. These rules are what
  lets a sender know anyway, and they are an old design: Liskov and
  Shrira's call-streams (1988), with a window as AMQP 1.0 grants credit.
  The model in `formal/tla/Casts.tla` checks them in every order a
  connection can drop.

  On each connection, each way:

    * **Numbered.** The sender numbers its casts 1, 2, 3. The receiver
      takes them only in that order: a number skipped is a gap, and ends
      the connection, so nothing is handled past a hole.
    * **Acknowledged.** The receiver says the highest number it has
      *handled* (`{:ack, n}`, and on every heartbeat), never one it has
      only received. Acknowledgements are cumulative.
    * **Windowed.** The receiver says in the handshake how many casts it
      will hold unhandled (`max_casts:`). A sender with that many
      unacknowledged is told `{:error, :busy}` and sends nothing, before
      anything is lost.
    * **Handed back.** When the connection ends, the sender still holds
      every cast not acknowledged, in order, and is given them.

  Not acknowledged is not the same as not handled. A cast can be handled
  and its acknowledgement lost with the connection; no protocol can tell
  the sender which (Saltzer, Reed and Clark, "End-to-End Arguments",
  1984). So what is handed back *may* have been handled, and what was
  acknowledged *was*. Nothing is resent here: whether to say it again is
  for the application, which knows whether twice is harmless.

  A new connection starts both ways again from 1.
  """

  @typedoc "What one side holds of the casts it has sent on a connection."
  @type sender :: %{
          next: non_neg_integer(),
          acked: non_neg_integer(),
          window: pos_integer(),
          unacked: :queue.queue({pos_integer(), term()})
        }

  @typedoc "What one side holds of the casts it has been sent on a connection."
  @type receiver :: %{
          received: non_neg_integer(),
          handled: non_neg_integer(),
          told: non_neg_integer(),
          window: pos_integer()
        }

  # ---- sending ----

  @doc "A connection's sender, to a receiver that holds up to `window` casts unhandled."
  @spec sender(pos_integer()) :: sender()
  def sender(window) when is_integer(window) and window > 0,
    do: %{next: 0, acked: 0, window: window, unacked: :queue.new()}

  @doc """
  The number the next cast would carry, or `{:error, :busy}` when a whole
  window is unacknowledged: nothing may be sent until the receiver has
  handled some.
  """
  @spec next(sender()) :: {:ok, pos_integer()} | {:error, :busy}
  def next(%{next: next, acked: acked, window: window}) do
    if next - acked >= window, do: {:error, :busy}, else: {:ok, next + 1}
  end

  @doc "Cast `seq` was written to the connection: held until acknowledged."
  @spec sent(sender(), pos_integer(), term()) :: sender()
  def sent(%{next: next} = s, seq, message) when seq == next + 1,
    do: %{s | next: seq, unacked: :queue.in({seq, message}, s.unacked)}

  @doc """
  The receiver has handled every cast up to `n`. One it could not have
  (a number never sent, or lower than one it already said) is
  `{:error, :bad_ack}`: the other side is broken or hostile.
  """
  @spec acked(sender(), term()) :: {:ok, sender()} | {:error, :bad_ack}
  def acked(%{acked: acked, next: next} = s, n) when is_integer(n) and n >= acked and n <= next,
    do: {:ok, %{s | acked: n, unacked: drop(s.unacked, n)}}

  def acked(_sender, _n), do: {:error, :bad_ack}

  defp drop(queue, n) do
    case :queue.peek(queue) do
      {:value, {seq, _}} when seq <= n -> drop(:queue.drop(queue), n)
      _ -> queue
    end
  end

  @doc "The casts sent and not acknowledged, oldest first."
  @spec unacknowledged(sender()) :: [term()]
  def unacknowledged(%{unacked: unacked}),
    do: for({_seq, message} <- :queue.to_list(unacked), do: message)

  @doc "Whether every cast up to `seq` has been acknowledged."
  @spec settled?(sender(), non_neg_integer()) :: boolean()
  def settled?(%{acked: acked}, seq), do: acked >= seq

  # ---- receiving ----

  @doc "A connection's receiver, which holds up to `window` casts unhandled."
  @spec receiver(pos_integer()) :: receiver()
  def receiver(window) when is_integer(window) and window > 0,
    do: %{received: 0, handled: 0, told: 0, window: window}

  @doc """
  A cast numbered `seq` has come. Any number but the next is
  `{:error, :gap}`; one more than the window allows, unhandled, is
  `{:error, :overloaded}` (the sender ignored the window it was given).
  """
  @spec arrived(receiver(), term()) :: {:ok, receiver()} | {:error, :gap | :overloaded}
  def arrived(%{received: received, handled: handled, window: window} = r, seq) do
    cond do
      seq !== received + 1 -> {:error, :gap}
      received - handled >= window -> {:error, :overloaded}
      true -> {:ok, %{r | received: seq}}
    end
  end

  @doc """
  The sender says it has sent `sent` casts so far (on a heartbeat). Over
  a link that keeps order, all of them are here by now; fewer is a gap,
  even when the cast lost was the last one sent.
  """
  @spec check(receiver(), term()) :: :ok | {:error, :gap}
  def check(%{received: received}, sent), do: if(sent === received, do: :ok, else: {:error, :gap})

  @doc "Cast `seq` has been handled. They are handled in order, one at a time."
  @spec handled(receiver(), pos_integer()) :: receiver()
  def handled(%{handled: handled, received: received} = r, seq)
      when seq == handled + 1 and seq <= received,
      do: %{r | handled: seq}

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
