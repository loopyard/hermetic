defmodule Hermetic.BackoffTest do
  @moduledoc """
  How long a client waits before it dials again: anywhere from the floor
  up to a cap that doubles with each failed dial, never past the most it
  may wait; and the wait starts again from the floor only after a
  connection has been up a whole heartbeat.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  describe "the wait before a dial" do
    test "wait: full jitter between the floor and the cap" do
      assert Hermetic.Backoff.wait(0, 100, 30_000, 0.0) == 100
      assert Hermetic.Backoff.wait(0, 100, 30_000, 1.0) == 100
      assert Hermetic.Backoff.wait(3, 100, 30_000, 0.0) == 100
      assert Hermetic.Backoff.wait(3, 100, 30_000, 1.0) == 800
      assert Hermetic.Backoff.wait(50, 100, 30_000, 1.0) == 30_000
      assert Hermetic.Backoff.wait(50, 100, 30_000, 0.5) == 15_050
    end

    property "a wait is never under the floor nor over the cap" do
      check all(
              attempt <- StreamData.integer(0..100),
              min <- StreamData.integer(1..10_000),
              extra <- StreamData.integer(0..100_000),
              rand <- StreamData.float(min: 0.0, max: 1.0)
            ) do
        max = min + extra
        wait = Hermetic.Backoff.wait(attempt, min, max, rand)
        cap = min(max, min * Integer.pow(2, min(attempt, 20)))
        assert is_integer(wait)
        assert wait >= min and wait <= cap
      end
    end
  end

  describe "starting again from the floor" do
    test "reset?: up for a whole heartbeat" do
      refute Hermetic.Backoff.reset?(nil, 100, 10)
      refute Hermetic.Backoff.reset?(95, 100, 10)
      assert Hermetic.Backoff.reset?(90, 100, 10)
      assert Hermetic.Backoff.reset?(0, 100, 10)
    end
  end
end
