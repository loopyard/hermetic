defmodule Hermetic.OutboxTest do
  @moduledoc """
  `Hermetic.Outbox`: what a connection has handed its writer and not yet
  seen written, counted against `max_send_queue_bytes:`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Outbox

  test "counts what is handed over, and lets go what is written" do
    o = Outbox.new(100)
    assert Outbox.pending(o) == 0
    o = o |> Outbox.queued(60) |> Outbox.queued(30)
    assert Outbox.pending(o) == 90
    o = Outbox.written(o, 60)
    assert Outbox.pending(o) == 30
  end

  test "has room for a call or cast that fits under the limit, or when nothing waits" do
    o = Outbox.new(100)
    # A frame bigger than the limit still goes, alone; not one that would
    # put it over at once (twice the limit).
    assert Outbox.room?(o, 200)
    refute Outbox.room?(o, 201)
    o = Outbox.queued(o, 60)
    assert Outbox.room?(o, 40)
    refute Outbox.room?(o, 41)
    o = Outbox.written(o, 60)
    assert Outbox.room?(o, 41)
  end

  test "is over at more than twice the limit, not at it" do
    o = Outbox.queued(Outbox.new(100), 200)
    refute Outbox.over?(o)
    o = Outbox.queued(o, 1)
    assert Outbox.over?(o)
    refute Outbox.over?(Outbox.written(o, 1))
  end

  test "the writer can't say it wrote more than it was handed" do
    o = Outbox.queued(Outbox.new(100), 10)
    assert_raise FunctionClauseError, fn -> Outbox.written(o, 11) end
    assert_raise FunctionClauseError, fn -> Outbox.written(o, -1) end
    assert_raise FunctionClauseError, fn -> Outbox.queued(o, -1) end
  end

  property "never negative; bytes in == bytes written + pending; room and over agree with the limit" do
    check all(
            limit <- integer(1..50),
            steps <-
              list_of(one_of([tuple({constant(:queue), integer(0..40)}), constant(:write)]))
          ) do
      # The writer writes frames whole, in the order they were handed over.
      {o, frames, written} =
        Enum.reduce(steps, {Outbox.new(limit), [], 0}, fn
          {:queue, bytes}, {o, frames, written} ->
            {Outbox.queued(o, bytes), frames ++ [bytes], written}

          :write, {o, [bytes | rest], written} ->
            {Outbox.written(o, bytes), rest, written + bytes}

          :write, acc ->
            acc
        end)

      queued = Enum.sum(for {:queue, bytes} <- steps, do: bytes)
      assert Outbox.pending(o) >= 0
      assert Outbox.pending(o) == Enum.sum(frames)
      assert queued == written + Outbox.pending(o)
      assert Outbox.over?(o) == Outbox.pending(o) > 2 * limit

      for bytes <- [0, 1, limit, limit + 1] do
        assert Outbox.room?(o, bytes) ==
                 (Outbox.pending(o) == 0 or Outbox.pending(o) + bytes <= limit)
      end
    end
  end
end
