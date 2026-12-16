defmodule Hermetic.CallsRulesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Calls

  defp ask(calls, who, kept \\ nil) do
    {:ok, ref} = Calls.next(calls)
    {ref, Calls.asked(calls, ref, who, kept)}
  end

  test "a call is taken once: by its answer, and then there is none" do
    {ref, calls} = ask(Calls.new(10), :a, :kept)
    assert {{:a, :kept}, calls} = Calls.answered(calls, ref)
    assert {nil, ^calls} = Calls.answered(calls, ref)
    assert Calls.size(calls) == 0
  end

  test "an answer to a call never asked, or to nonsense, takes nothing" do
    {_ref, calls} = ask(Calls.new(10), :a)

    for ref <- [7, -1, 0.0, :zero, "0", nil],
        do: assert({nil, ^calls} = Calls.answered(calls, ref))
  end

  test "no more than the limit wait" do
    {_, calls} = ask(Calls.new(2), :a)
    {ref, calls} = ask(calls, :b)
    assert {:error, :busy} = Calls.next(calls)
    # Found by the Lean proof: asking without looking could go past the limit.
    assert_raise FunctionClauseError, fn -> Calls.asked(calls, calls.next, :c, nil) end
    {_, calls} = Calls.answered(calls, ref)
    assert {:ok, 2} = Calls.next(calls)
  end

  test "a caller gone takes its calls and no one else's" do
    {a1, calls} = ask(Calls.new(10), :a, 1)
    {_b, calls} = ask(calls, :b, 2)
    {a2, calls} = ask(calls, :a, 3)
    assert {theirs, calls} = Calls.gone(calls, :a)
    assert Enum.sort(theirs) == [{a1, 1}, {a2, 3}]
    assert Calls.size(calls) == 1
    assert {[], ^calls} = Calls.gone(calls, :a)
  end

  test "a connection ending takes every call, and the next one's numbers are new" do
    {r0, calls} = ask(Calls.new(10), :a)
    {r1, calls} = ask(calls, :b)
    assert {[{^r0, :a, nil}, {^r1, :b, nil}], calls} = Calls.ended(calls)
    assert Calls.size(calls) == 0
    {r2, _} = ask(calls, :c)
    assert r2 not in [r0, r1]
  end

  # Any run of asking, answering, callers dying and connections ending,
  # checked against the simplest thing that could be right: a list.
  property "whatever happens, every call is taken exactly once, and numbers are never reused" do
    step =
      one_of([
        tuple({constant(:ask), member_of([:a, :b, :c])}),
        tuple({constant(:answer), integer(-1..40)}),
        tuple({constant(:gone), member_of([:a, :b, :c])}),
        constant(:ended)
      ])

    check all(steps <- list_of(step, max_length: 60), limit <- integer(1..5)) do
      {calls, model, used, taken} =
        Enum.reduce(steps, {Calls.new(limit), [], [], []}, fn
          {:ask, who}, {calls, model, used, taken} ->
            case Calls.next(calls) do
              {:ok, ref} ->
                assert length(model) < limit
                refute ref in used
                {Calls.asked(calls, ref, who, ref), [{ref, who} | model], [ref | used], taken}

              {:error, :busy} ->
                assert length(model) == limit
                {calls, model, used, taken}
            end

          {:answer, ref}, {calls, model, used, taken} ->
            {got, calls} = Calls.answered(calls, ref)

            case List.keyfind(model, ref, 0) do
              {^ref, who} ->
                assert got == {who, ref}
                {calls, List.keydelete(model, ref, 0), used, [ref | taken]}

              nil ->
                assert got == nil
                {calls, model, used, taken}
            end

          {:gone, who}, {calls, model, used, taken} ->
            {theirs, calls} = Calls.gone(calls, who)
            {mine, others} = Enum.split_with(model, fn {_ref, asker} -> asker == who end)

            assert Enum.sort(for({ref, _} <- theirs, do: ref)) ==
                     Enum.sort(for({ref, _} <- mine, do: ref))

            {calls, others, used, for({ref, _} <- mine, do: ref) ++ taken}

          :ended, {calls, model, used, taken} ->
            {all, calls} = Calls.ended(calls)

            assert for({ref, _who, _kept} <- all, do: ref) ==
                     Enum.sort(for({ref, _} <- model, do: ref))

            assert Calls.size(calls) == 0
            {calls, [], used, for({ref, _} <- model, do: ref) ++ taken}
        end)

      assert Calls.size(calls) == length(model)
      assert Calls.size(calls) <= limit
      # Taken exactly once: no number was taken twice, and all the rest still wait.
      assert taken == Enum.uniq(taken)
      assert Enum.sort(taken ++ for({ref, _} <- model, do: ref)) == Enum.sort(used)
    end
  end
end
