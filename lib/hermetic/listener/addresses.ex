defmodule Hermetic.Listener.Addresses do
  @moduledoc false
  # How many of a listener's peers came from each address, and whether
  # one more may: data only, no processes.
  #
  # A peer is counted from when its connection is accepted until it goes,
  # whatever it is doing between: in its handshake, arriving, up, or
  # lingering after it was replaced. So one address can hold no more
  # than `limit` (`max_peers_per_address:`) of the listener's peers at
  # once, however its connections end. A link with no address (`:memory`,
  # `:local`) is not counted.
  #
  # What it keeps true, each one checked in test/addresses_test.exs:
  #
  #   * no address has more than `limit` peers: `admit/2` refuses the
  #     next, and `admitted/3` counts one only below the limit;
  #   * a peer is counted once, under the address it came from, until it
  #     goes (`gone/2`); one that was not counted changes nothing;
  #   * an address with no peers left is forgotten, so the table holds no
  #     more addresses than peers.

  @typedoc """
  `peers`: each counted peer's address. `counts`: how many peers each
  address has, only for those with one or more. `limit`:
  `max_peers_per_address:`.
  """
  @type t :: %{
          peers: %{optional(pid()) => term()},
          counts: %{optional(term()) => pos_integer()},
          limit: pos_integer()
        }

  @doc "No one counted. At most `limit` from one address at once."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0,
    do: %{peers: %{}, counts: %{}, limit: limit}

  @doc """
  Whether one more connection from `address` may have a peer: `:ok`, or
  `{:error, :too_many_from_address}`. nil (no address) is always `:ok`.
  """
  @spec admit(t(), term()) :: :ok | {:error, :too_many_from_address}
  def admit(_addresses, nil), do: :ok

  def admit(%{counts: counts, limit: limit}, address) do
    if Map.get(counts, address, 0) < limit, do: :ok, else: {:error, :too_many_from_address}
  end

  @doc """
  `pid` is a peer from `address`: counted, if it is below the limit and
  not counted already. nil is not counted.
  """
  @spec admitted(t(), pid(), term()) :: t()
  def admitted(addresses, _pid, nil), do: addresses

  def admitted(%{peers: peers, counts: counts, limit: limit} = addresses, pid, address) do
    count = Map.get(counts, address, 0)

    if is_map_key(peers, pid) or count >= limit,
      do: addresses,
      else: %{
        addresses
        | peers: Map.put(peers, pid, address),
          counts: Map.put(counts, address, count + 1)
      }
  end

  @doc "`pid` has gone: no longer counted against its address."
  @spec gone(t(), pid()) :: t()
  def gone(%{peers: peers, counts: counts} = addresses, pid) do
    case Map.pop(peers, pid) do
      {nil, _} ->
        addresses

      {address, peers} ->
        counts =
          case Map.fetch!(counts, address) do
            1 -> Map.delete(counts, address)
            n -> Map.put(counts, address, n - 1)
          end

        %{addresses | peers: peers, counts: counts}
    end
  end

  @doc "How many peers `address` has."
  @spec count(t(), term()) :: non_neg_integer()
  def count(%{counts: counts}, address), do: Map.get(counts, address, 0)
end
