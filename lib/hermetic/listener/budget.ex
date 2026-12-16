defmodule Hermetic.Listener.Budget do
  @moduledoc false
  # The bytes all of a listener's peers hold of what their clients sent
  # them, at once: calls being handled and casts not yet handled, as they
  # came on the wire. Each connection is held to its own `max_call_bytes:`
  # and `max_cast_bytes:`; this holds them all together to
  # `max_listener_bytes:`, so a thousand connections each within its own
  # limits can't together take the machine's memory.
  #
  # One counter for the listener (`:atomics`), taken from and given back
  # by each peer as it starts a handler or hands a cast to its inbox, and
  # one row a peer (ETS) saying how much of it that peer holds. A peer
  # that ends, however, holds nothing any more: the registrar, which
  # watches every peer, gives back what its row says (`gone/2`). Taking
  # is one atomic add, undone if it went past the limit, so the total is
  # never over, however many peers take at once.
  #
  # A client's peers have none (`nil`): what one connection holds is held
  # by its own limits.

  @typedoc "A listener's budget: its limit, the total held, and who holds what."
  @opaque t :: {pos_integer(), :atomics.atomics_ref(), :ets.tid()}

  @doc "Nothing held, of at most `max` bytes. The caller owns the table."
  @spec new(pos_integer()) :: t()
  def new(max) when is_integer(max) and max > 0,
    do: {max, :atomics.new(1, signed: true), :ets.new(__MODULE__, [:public, :set])}

  @doc """
  The calling peer holds `bytes` more: `:ok`, or `{:error, :busy}` (and
  nothing taken) if that would take the listener past its limit.
  """
  @spec take(t() | nil, non_neg_integer()) :: :ok | {:error, :busy}
  def take(nil, _bytes), do: :ok

  def take({max, total, held}, bytes) do
    if :atomics.add_get(total, 1, bytes) <= max do
      row(held, bytes)
    else
      :atomics.sub(total, 1, bytes)
      {:error, :busy}
    end
  end

  @doc "The calling peer holds `bytes` less."
  @spec give(t() | nil, non_neg_integer()) :: :ok
  def give(nil, _bytes), do: :ok
  def give(_budget, 0), do: :ok

  def give({_max, total, held}, bytes) do
    :atomics.sub(total, 1, bytes)
    row(held, -bytes)
  end

  # The table goes with the registrar, which stops after the peers when
  # a listener stops, and before them when it is killed outright: then
  # nothing is counted any more, and nothing need be.
  defp row(held, bytes) do
    :ets.update_counter(held, self(), bytes, {self(), 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "`pid` has ended: what it held is given back."
  @spec gone(t(), pid()) :: :ok
  def gone({_max, total, held}, pid) do
    case :ets.take(held, pid) do
      [{^pid, bytes}] -> :atomics.sub(total, 1, bytes)
      [] -> :ok
    end
  end

  @doc "How many bytes are held now."
  @spec used(t()) :: non_neg_integer()
  def used({_max, total, _held}), do: :atomics.get(total, 1)
end
