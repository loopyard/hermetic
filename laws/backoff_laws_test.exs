defmodule Hermetic.BackoffLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Backoff

  @moduletag timeout: :infinity

  @two_1023 Integer.pow(2, 1023)

  # Hermetic.Backoff. reset?/3 for nil or integer up_at and integer now
  # and heartbeat: false for nil, otherwise exactly now - up_at >=
  # heartbeat. wait/4 for integer attempt >= 0 and 0 < min <= max: an
  # integer from min to max when rand is the integer 0 or 1, and when
  # rand is a float from 0.0 to 1.0 and max <= 2^1023. For any max and a
  # float rand it is that, or it raises badarith.
  #
  # Left out: that badarith comes only past 2^1023 (cap - min must not
  # fit a float, about 2^1024: wait(20, 2^1010, 2^1040, 0.5) raises), and
  # that the wait is spread evenly or the cap doubles: only the bounds.

  def reset_ok?(nil, _now, _heartbeat, reset), do: reset === false
  def reset_ok?(up_at, now, heartbeat, reset), do: reset === now - up_at >= heartbeat

  def wait_ok?(min, max, wait), do: is_integer(wait) and min <= wait and wait <= max

  # Either in range, or cap - min (or rand times it) does not fit a float.
  def wait_safe?(attempt, min, max, rand) do
    try do
      wait_ok?(min, max, Backoff.wait(attempt, min, max, rand))
    catch
      :error, :badarith -> true
    end
  end

  laws "backoff" do
    postlude("backoff_lean")
    termination_suffix(&Kernel.integer_pow/3, ~LEAN"partial_fixpoint")

    # reset?/3: false for nil, otherwise exactly now - up_at >= heartbeat.
    law(reset_exact(up_at, now, heartbeat),
      requires:
        (up_at === nil or is_integer(up_at)) and is_integer(now) and is_integer(heartbeat),
      ensures: reset_ok?(up_at, now, heartbeat, Backoff.reset?(up_at, now, heartbeat)),
      proof: ~LEAN"exact t_reset_exact up_at now heartbeat requires"
    )

    # wait/4 with rand 0 or 1 is an integer from min to max.
    law(wait_integer(attempt, min, max, rand),
      requires:
        is_integer(attempt) and attempt >= 0 and is_integer(min) and min > 0 and
          is_integer(max) and max >= min and (rand === 0 or rand === 1),
      ensures: wait_ok?(min, max, Backoff.wait(attempt, min, max, rand)),
      proof: ~LEAN"exact t_wait_integer attempt min max rand requires"
    )

    # wait/4 with a float rand from 0.0 to 1.0 and max <= 2^1023 (so that
    # cap - min converts to a float) is an integer from min to max.
    law(wait_float(attempt, min, max, rand),
      requires:
        is_integer(attempt) and attempt >= 0 and is_integer(min) and min > 0 and
          is_integer(max) and max >= min and max <= @two_1023 and is_float(rand) and
          rand >= 0 and rand <= 1,
      ensures: wait_ok?(min, max, Backoff.wait(attempt, min, max, rand)),
      proof: ~LEAN"exact t_wait_float attempt min max rand requires"
    )

    # For any max, with a float rand from 0.0 to 1.0: an integer from min
    # to max, or badarith when cap - min is too big for a float.
    law(wait_float_any(attempt, min, max, rand),
      requires:
        is_integer(attempt) and attempt >= 0 and is_integer(min) and min > 0 and
          is_integer(max) and max >= min and is_float(rand) and rand >= 0 and rand <= 1,
      ensures: wait_safe?(attempt, min, max, rand),
      proof: ~LEAN"exact t_wait_float_any attempt min max rand requires"
    )
  end
end
