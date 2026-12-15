defmodule Hermetic.Listener.Admission do
  @moduledoc """
  Which of a listener's peers are still in their handshake, and whether
  one more connection may start its own: data only, no processes.

  A connection that is accepted gets a peer, which is in its handshake
  until it registers under an id (`Hermetic.Listener.Registry`) or goes.
  Until then it has proven nothing, so those are held to a number of
  their own, `max_handshakes:`, apart from how many peers there may be:
  sockets that connect and say nothing can't use up the peers.

  What it keeps true, each one checked in test/admission_test.exs:

    * no more than `limit` are in their handshake at once: `admit/1`
      refuses the next, and `admitted/2` takes one only below the limit;
    * a peer leaves when its handshake is over (`settled/2`), however it
      ended, and one that was not there changes nothing.
  """

  @typedoc "`handshaking`: the peers in their handshake. `limit`: `max_handshakes:`."
  @type t :: %{handshaking: %{optional(pid()) => true}, limit: pos_integer()}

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

  @doc "How many are in their handshake."
  @spec size(t()) :: non_neg_integer()
  def size(%{handshaking: handshaking}), do: map_size(handshaking)
end
