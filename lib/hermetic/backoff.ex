defmodule Hermetic.Backoff do
  @moduledoc false
  # How long a client waits before it dials again, and when it starts again
  # from the shortest wait. Pure, so the rules can be checked apart from
  # the clock and the dice.
  #
  # The wait is "full jitter": anywhere from the floor (`min`) up to a cap
  # that doubles with each failed dial (`min`, `2 * min`, `4 * min`, ...)
  # until it reaches `max`. So clients that lost the same server at the
  # same moment spread out across the whole wait, instead of coming back
  # together at its midpoint. The core counts dials from 1, so even the
  # first wait after a drop is spread, from `min` to twice it.

  @doc """
  The wait before dial number `attempt` (0 for the first after a drop),
  given `rand`, a number from 0.0 to 1.0: from `min` (at 0.0) to the cap
  (at 1.0), the cap being `min * 2^attempt`, no more than `max`.
  """
  @spec wait(non_neg_integer(), pos_integer(), pos_integer(), float()) :: pos_integer()
  def wait(attempt, min, max, rand)
      when is_integer(attempt) and attempt >= 0 and is_integer(min) and min > 0 and
             is_integer(max) and max >= min and is_number(rand) and rand >= 0 and rand <= 1 do
    cap = min(max, min * Integer.pow(2, min(attempt, 20)))
    # Never past the cap: past 2^53 the float rounds, sometimes up.
    min + min(cap - min, trunc(rand * (cap - min)))
  end

  @doc """
  Whether a connection up since `up_at` (nil if it isn't) has been up a
  whole `heartbeat` at `now`, and the backoff starts again from the
  bottom. Not before, or a server that drops each connection as soon as
  it is made would be dialed at the shortest wait forever.
  """
  @spec reset?(integer() | nil, integer(), pos_integer()) :: boolean()
  def reset?(nil, _now, _heartbeat), do: false
  def reset?(up_at, now, heartbeat), do: now - up_at >= heartbeat
end
