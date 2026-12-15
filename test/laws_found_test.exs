defmodule Hermetic.LawsFoundTest do
  @moduledoc """
  Four bugs the Lean laws (laws/) found: each law could not be proved
  because it was false. All four are fixed, and the laws now state the
  stronger truth. These tests keep them fixed, with the input that
  showed each one.
  """
  use ExUnit.Case, async: true

  alias Hermetic.{Backoff, Outbox, Running}
  alias Hermetic.Listener.Registry

  # Past 2^53, cap - min was rounded to a float, sometimes up, and the
  # wait went past max. Fixed by never adding more than cap - min.
  test "Backoff.wait/4 is never more than max" do
    min = Integer.pow(2, 35)
    max = min + Integer.pow(2, 54) + 3
    assert Backoff.wait(20, min, max, 1.0) <= max
  end

  # forget/3 compared the mark with ==, so 0.0 forgot the going marked
  # 0. Fixed by comparing exactly.
  test "Registry.forget/3 forgets only for the mark it was given" do
    {p1, p2} = {spawn(fn -> :ok end), spawn(fn -> :ok end)}
    {:ok, reg, _} = Registry.register(Registry.new(), "x", p1, nil, "a")
    {:ok, reg, _} = Registry.register(reg, "x", p2, nil, "b")
    {reg, [{:forget_after, "x", 0}]} = Registry.down(reg, p2)

    reg = Registry.forget(reg, "x", 0.0)
    assert {:error, :replaced, _} = Registry.register(reg, "x", p1, nil, "a")
  end

  # On a fresh state highest is -1, and start/4 took it as the call
  # number, so call -1, never seen, ran. Fixed by guarding ref >= 0.
  test "Running.start/4 runs only a number seen/2 let through" do
    assert_raise FunctionClauseError, fn -> Running.start(Running.new(2), -1, self(), :kept) end
  end

  # room?/2 let one frame of any size go when nothing was pending, and
  # one bigger than twice the limit was then over?/1 at once: a call or
  # cast on an idle connection closed it as :overloaded instead of being
  # :busy (B2). Fixed by letting a lone frame go only up to twice the
  # limit.
  test "Outbox: a call or cast room?/2 lets go never closes the connection" do
    o = Outbox.new(10)
    assert not Outbox.room?(o, 25) or not Outbox.over?(Outbox.queued(o, 25))
  end
end
