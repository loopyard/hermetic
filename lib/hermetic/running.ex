defmodule Hermetic.Running do
  @moduledoc false
  # The calls this side is answering on one connection, as data: which
  # handler runs which call, by the call's number. No process, no timers:
  # `Hermetic.Peer` does what these functions say.
  #
  # The other side numbers its calls, and a real peer's numbers only grow on
  # a connection (`Hermetic.Calls`). So a number seen is never run again:
  # `seen/2` refuses one that isn't higher than every number before it, and
  # a call can't be made to run twice by saying it twice.
  #
  # What it keeps true, each one checked in test/running_test.exs:
  #
  #   * no more than `limit` (`max_calls:`) run at once;
  #   * a number runs at most once, by one handler;
  #   * a handler is taken out exactly once, however its call ends:
  #     it answered or died (`finish/2`), its caller cancelled it
  #     (`cancel/2`), or its time ran out (`expire/2`); and after that the
  #     other two find nothing.

  @type ref :: non_neg_integer()

  @typedoc "What stands for a handler: its pid, or a number the peer keeps for it."
  @type handler :: term()

  @typedoc """
  `handlers`: each handler's call number and what the peer keeps for it;
  `refs`: each running number's handler; `highest`: the highest number seen.
  """
  @type t :: %{
          handlers: %{optional(handler()) => {ref(), term()}},
          refs: %{optional(ref()) => handler()},
          highest: integer(),
          limit: pos_integer()
        }

  @doc "Nothing running. At most `limit` at once."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0,
    do: %{handlers: %{}, refs: %{}, highest: -1, limit: limit}

  @doc """
  A call numbered `ref` has come. `{:error, :again}` for a number that
  isn't higher than every one before it: a real peer never says one, and
  it is never run.
  """
  @spec seen(t(), term()) :: {:ok, t()} | {:error, :again}
  def seen(%{highest: highest} = running, ref) when is_integer(ref) and ref > highest,
    do: {:ok, %{running | highest: ref}}

  def seen(_running, _ref), do: {:error, :again}

  @doc "Whether `limit` handlers run already: the next call is `:busy`."
  @spec full?(t()) :: boolean()
  def full?(%{handlers: handlers, limit: limit}), do: map_size(handlers) >= limit

  @doc """
  Call `ref` (just `seen/2`) runs in `handler`, with `kept` for the peer.
  Only below the limit, and only for a number seen last and not running.
  """
  @spec start(t(), ref(), handler(), term()) :: t()
  def start(
        %{handlers: handlers, refs: refs, highest: ref, limit: limit} = running,
        ref,
        handler,
        kept
      )
      when is_integer(ref) and ref >= 0 and map_size(handlers) < limit and
             not is_map_key(refs, ref) and
             not is_map_key(handlers, handler),
      do: %{
        running
        | handlers: Map.put(handlers, handler, {ref, kept}),
          refs: Map.put(refs, ref, handler)
      }

  @doc """
  `handler` has ended: its answer came, or it died. Its number and what
  was kept, or nil if it runs no more (cancelled, expired, finished).
  """
  @spec finish(t(), handler()) :: {{ref(), term()} | nil, t()}
  def finish(%{handlers: handlers, refs: refs} = running, handler) do
    case handlers do
      %{^handler => {ref, _kept} = taken} ->
        {taken, %{running | handlers: Map.delete(handlers, handler), refs: Map.delete(refs, ref)}}

      _ ->
        {nil, running}
    end
  end

  @doc "`handler`'s time ran out: taken out as by `finish/2`, for the peer to stop it."
  @spec expire(t(), handler()) :: {{ref(), term()} | nil, t()}
  def expire(running, handler), do: finish(running, handler)

  @doc """
  The caller of call `ref` has stopped waiting: its handler and what was
  kept, taken out for the peer to stop, or nil for a number not running
  (never seen, or ended already: `ref` may be anything the other side
  sent).
  """
  @spec cancel(t(), term()) :: {{handler(), term()} | nil, t()}
  def cancel(%{refs: refs} = running, ref) do
    case refs do
      %{^ref => handler} ->
        {{_ref, kept}, running} = finish(running, handler)
        {{handler, kept}, running}

      _ ->
        {nil, running}
    end
  end

  @doc "Whether `handler` runs a call."
  @spec running?(t(), handler()) :: boolean()
  def running?(%{handlers: handlers}, handler), do: is_map_key(handlers, handler)

  @doc "Every handler running, with its number and what was kept."
  @spec handlers(t()) :: [{handler(), {ref(), term()}}]
  def handlers(%{handlers: handlers}), do: Map.to_list(handlers)

  @doc "How many run."
  @spec size(t()) :: non_neg_integer()
  def size(%{handlers: handlers}), do: map_size(handlers)
end
