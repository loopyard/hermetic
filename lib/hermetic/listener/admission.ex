defmodule Hermetic.Listener.Admission do
  @moduledoc false
  # Which of a listener's peers are still in their handshake, and whether
  # one more connection may start its own: data only, no processes.
  #
  # A connection that is accepted gets a peer, which is in its handshake
  # until it registers under an id (`Hermetic.Listener.Registry`) or goes.
  # It registers when its client says `:here`, after the handshake's last
  # frame; between the two it is arriving under the id it proved, and
  # still counted here. Until it registers it holds nothing, so those are
  # held to a number of their own, `max_handshakes:`, apart from how many
  # peers there may be: sockets that connect and say nothing, or stop
  # short of `:here`, can't use up the peers.
  #
  # What it keeps true, each one checked in test/admission_test.exs:
  #
  #   * no more than `limit` are in their handshake at once: `admit/1`
  #     refuses the next, and `admitted/2` takes one only below the limit;
  #   * a peer leaves when its handshake is over (`settled/2`), however it
  #     ended, and one that was not there changes nothing;
  #   * when a connection registers under an id, every other one arriving
  #     under that id is overtaken (`overtaken/3`), and stays so
  #     (`overtaken?/2`): its client said `:here`, if it did, before the
  #     one that registered had finished its handshake, so it is from
  #     before it, and must not take the id from it.

  @typedoc """
  `handshaking`: the peers in their handshake, each `true`, `{:arriving,
  id}` once it has proven `id`, or `:overtaken`. `limit`:
  `max_handshakes:`.
  """
  @type t :: %{
          handshaking: %{optional(pid()) => true | {:arriving, term()} | :overtaken},
          limit: pos_integer()
        }

  @doc "No one in a handshake. At most `limit` may be at once."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0, do: %{handshaking: %{}, limit: limit}

  @doc "Whether one more connection may start its handshake."
  @spec admit(t()) :: :ok | {:error, :too_many_handshakes}
  def admit(%{handshaking: handshaking, limit: limit}),
    do: if(map_size(handshaking) < limit, do: :ok, else: {:error, :too_many_handshakes})

  @doc "`pid` was started for a connection `admit/1` let in: it is in its handshake."
  @spec admitted(t(), pid()) :: t()
  def admitted(%{handshaking: handshaking, limit: limit} = admission, pid)
      when map_size(handshaking) < limit,
      do: %{admission | handshaking: Map.put(handshaking, pid, true)}

  @doc "`pid`'s handshake is over: it registered, was turned away, or went."
  @spec settled(t(), pid()) :: t()
  def settled(%{handshaking: handshaking} = admission, pid),
    do: %{admission | handshaking: Map.delete(handshaking, pid)}

  @doc """
  `pid`'s handshake has proven `id`: it is arriving under it, until its
  client says `:here`. One that is not in its handshake, or was
  overtaken, is left as it is.
  """
  @spec arriving(t(), pid(), term()) :: t()
  def arriving(%{handshaking: handshaking} = admission, pid, id) do
    case :maps.find(pid, handshaking) do
      {:ok, :overtaken} -> admission
      {:ok, _} -> %{admission | handshaking: Map.put(handshaking, pid, {:arriving, id})}
      :error -> admission
    end
  end

  @doc """
  `pid` has registered under `id`: every other peer arriving under `id`
  is overtaken. Gives them, in order, and the state with each marked.
  """
  @spec overtaken(t(), pid(), term()) :: {[pid()], t()}
  def overtaken(%{handshaking: handshaking} = admission, pid, id) do
    others = others(:lists.sort(:maps.to_list(handshaking)), pid, id)
    {others, %{admission | handshaking: mark(others, handshaking)}}
  end

  defp others([], _pid, _id), do: []

  defp others([{other, {:arriving, other_id}} | rest], pid, id)
       when other !== pid and other_id === id,
       do: [other | others(rest, pid, id)]

  defp others([_ | rest], pid, id), do: others(rest, pid, id)

  defp mark([], handshaking), do: handshaking
  defp mark([pid | rest], handshaking), do: mark(rest, Map.put(handshaking, pid, :overtaken))

  @doc "Whether `pid` was overtaken while it arrived: it may not register."
  @spec overtaken?(t(), pid()) :: boolean()
  def overtaken?(%{handshaking: handshaking}, pid),
    do: :maps.find(pid, handshaking) === {:ok, :overtaken}

  @doc "How many are in their handshake."
  @spec size(t()) :: non_neg_integer()
  def size(%{handshaking: handshaking}), do: map_size(handshaking)
end
