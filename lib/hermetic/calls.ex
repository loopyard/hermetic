defmodule Hermetic.Calls do
  @moduledoc false
  # The calls one connection is waiting on, as data: who asked each, and
  # under which number. No process, no timers, no socket: `Hermetic.Peer`
  # does what these functions say.
  #
  # What it keeps true, each one a law in `laws/calls_laws_test.exs`:
  #
  #   * a call is answered at most once: whatever takes it (`answered/2`,
  #     a timeout, its caller dying, the connection ending) takes it out,
  #     and a second answer under the same number finds nothing;
  #   * when a connection ends, `ended/1` gives back every call still
  #     waiting and leaves none, so nothing is carried into the next one;
  #   * a number is never used twice, on this connection or a later one,
  #     so an answer that arrives late can't be taken for another call's;
  #   * no more than `limit` wait at once.

  @type ref :: non_neg_integer()

  @typedoc "`next`: the number the next call takes. `waiting`: number to who waits, and what the peer keeps for it."
  @type t :: %{next: ref(), waiting: %{optional(ref()) => {term(), term()}}, limit: pos_integer()}

  @doc "No calls waiting. At most `limit` may wait at once."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0, do: %{next: 0, waiting: %{}, limit: limit}

  @doc "The number the next call would take, or `:busy` when `limit` are waiting."
  @spec next(t()) :: {:ok, ref()} | {:error, :busy}
  def next(%{next: next, waiting: waiting, limit: limit}),
    do: if(map_size(waiting) < limit, do: {:ok, next}, else: {:error, :busy})

  @doc "Call `ref` (from `next/1`) was sent for `who`, with `kept` to hand back when it is taken."
  @spec asked(t(), ref(), term(), term()) :: t()
  def asked(%{next: ref, waiting: waiting, limit: limit} = calls, ref, who, kept)
      when map_size(waiting) < limit,
      do: %{calls | next: ref + 1, waiting: Map.put(waiting, ref, {who, kept})}

  @doc """
  Takes call `ref`: its answer came, or its time ran out. `nil` if no
  such call waits (answered already, or never asked: `ref` may be
  anything the other side sent).
  """
  @spec answered(t(), term()) :: {{term(), term()} | nil, t()}
  def answered(%{waiting: waiting} = calls, ref) do
    case waiting do
      %{^ref => taken} -> {taken, %{calls | waiting: Map.delete(waiting, ref)}}
      _ -> {nil, calls}
    end
  end

  @doc "`who` is gone: takes every call it waits on."
  @spec gone(t(), term()) :: {[{ref(), term()}], t()}
  def gone(%{waiting: waiting} = calls, who) do
    {theirs, others} = Enum.split_with(waiting, fn {_ref, {asker, _kept}} -> asker === who end)
    {for({ref, {_who, kept}} <- theirs, do: {ref, kept}), %{calls | waiting: Map.new(others)}}
  end

  @doc "The connection ended: takes every call, in the order asked. Numbers go on from where they were."
  @spec ended(t()) :: {[{ref(), term(), term()}], t()}
  def ended(%{waiting: waiting} = calls) do
    taken = for {ref, {who, kept}} <- Enum.sort(:maps.to_list(waiting)), do: {ref, who, kept}
    {taken, %{calls | waiting: %{}}}
  end

  @doc "How many wait."
  @spec size(t()) :: non_neg_integer()
  def size(%{waiting: waiting}), do: map_size(waiting)
end
