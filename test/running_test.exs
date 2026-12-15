defmodule Hermetic.RunningTest do
  @moduledoc """
  `Hermetic.Running`: which handler runs which of the other side's calls,
  under `max_calls:`, each number at most once, each handler taken out
  once however its call ends.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Running

  defp pid(n), do: :c.pid(0, 900, n)

  test "runs a call under its number, and takes it out when it ends" do
    {:ok, r} = Running.seen(Running.new(2), 0)
    r = Running.start(r, 0, pid(1), :kept)
    assert Running.size(r) == 1
    assert Running.running?(r, pid(1))
    assert {{0, :kept}, r} = Running.finish(r, pid(1))
    assert Running.size(r) == 0
    assert {nil, ^r} = Running.finish(r, pid(1))
  end

  test "a number not above every one before it is never run" do
    {:ok, r} = Running.seen(Running.new(2), 5)
    assert {:error, :again} = Running.seen(r, 5)
    assert {:error, :again} = Running.seen(r, 4)
    assert {:error, :again} = Running.seen(r, :five)
    assert {:error, :again} = Running.seen(r, 6.0)
    assert {:ok, _} = Running.seen(r, 6)
  end

  test "is full at the limit, and start refuses past it" do
    {:ok, r} = Running.seen(Running.new(1), 0)
    r = Running.start(r, 0, pid(1), nil)
    assert Running.full?(r)
    {:ok, r} = Running.seen(r, 1)
    assert_raise FunctionClauseError, fn -> Running.start(r, 1, pid(2), nil) end
  end

  test "a cancel takes the handler of a number that runs, and nothing for one that doesn't" do
    {:ok, r} = Running.seen(Running.new(3), 7)
    r = Running.start(r, 7, pid(1), :k)
    assert {nil, ^r} = Running.cancel(r, 8)
    assert {nil, ^r} = Running.cancel(r, "7")
    assert {{pid1, :k}, r} = Running.cancel(r, 7)
    assert pid1 == pid(1)
    # Ended already: its answer, its DOWN or its deadline finds nothing.
    assert {nil, ^r} = Running.cancel(r, 7)
    assert {nil, ^r} = Running.finish(r, pid(1))
    assert {nil, ^r} = Running.expire(r, pid(1))
  end

  # A run: calls arrive (some numbers said again), handlers end, callers
  # cancel, deadlines pass, in any order.
  defp step do
    one_of([
      tuple({constant(:call), integer(0..30)}),
      tuple({constant(:finish), integer(0..30)}),
      tuple({constant(:expire), integer(0..30)}),
      tuple({constant(:cancel), integer(0..30)})
    ])
  end

  property "never more than the limit; a number runs at most once; a handler is taken out once" do
    check all(limit <- integer(1..4), steps <- list_of(step(), max_length: 60)) do
      start = %{r: Running.new(limit), next_pid: 0, ran: [], out: [], live: %{}}

      final =
        Enum.reduce(steps, start, fn
          {:call, ref}, m ->
            case Running.seen(m.r, ref) do
              {:ok, r} ->
                if Running.full?(r) do
                  %{m | r: r}
                else
                  handler = pid(m.next_pid)
                  r = Running.start(r, ref, handler, ref)

                  %{
                    m
                    | r: r,
                      next_pid: m.next_pid + 1,
                      ran: [ref | m.ran],
                      live: Map.put(m.live, handler, ref)
                  }
                end

              {:error, :again} ->
                # Said before: never run again.
                assert ref <= m.r.highest
                m
            end

          {how, n}, m when how in [:finish, :expire] ->
            handler = pid(rem(n, max(m.next_pid, 1)))
            fun = if how == :finish, do: &Running.finish/2, else: &Running.expire/2

            case fun.(m.r, handler) do
              {nil, r} ->
                refute Map.has_key?(m.live, handler)
                %{m | r: r}

              {{ref, kept}, r} ->
                assert kept == ref
                assert m.live[handler] == ref
                %{m | r: r, out: [handler | m.out], live: Map.delete(m.live, handler)}
            end

          {:cancel, ref}, m ->
            case Running.cancel(m.r, ref) do
              {nil, r} ->
                refute ref in Map.values(m.live)
                %{m | r: r}

              {{handler, ^ref}, r} ->
                assert m.live[handler] == ref
                %{m | r: r, out: [handler | m.out], live: Map.delete(m.live, handler)}
            end
        end)
        |> tap(fn m -> assert Running.size(m.r) <= limit end)

      # Each number ran at most once; each handler was taken out at most
      # once; what still runs is exactly what wasn't taken out.
      assert Enum.uniq(final.ran) == final.ran
      assert Enum.uniq(final.out) == final.out
      assert Running.size(final.r) == map_size(final.live)
      assert Running.size(final.r) <= limit

      assert Map.new(Running.handlers(final.r), fn {h, {ref, _}} -> {h, ref} end) ==
               final.live
    end
  end
end
