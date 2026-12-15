defmodule Hermetic.RegistryTest do
  @moduledoc """
  The listener's rules, as data: direct cases, and properties over random
  runs of register, down and forget.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Listener.Registry

  # Pids that need no process: the registry only keeps and compares them.
  defp pid(n), do: :erlang.list_to_pid(~c"<0.#{100_000 + n}.0>")

  describe "register" do
    test "an id maps to its newest pid, and the older is replaced" do
      reg = Registry.new()
      {:ok, reg, [{:monitor, p1}]} = Registry.register(reg, "x", pid(1), pid(91), "a")
      assert p1 == pid(1)
      assert Registry.whereis(reg, "x") == pid(1)

      assert {:ok, reg, [{:replace, old, old_reaper}, {:monitor, _}]} =
               Registry.register(reg, "x", pid(2), pid(92), "b")

      assert {old, old_reaper} == {pid(1), pid(91)}
      assert Registry.whereis(reg, "x") == pid(2)
      assert Registry.peers(reg) == [{"x", pid(2)}]
      assert reg.retired == %{"x" => ["a"]}
    end

    test "a run replaced is refused while its id is here" do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      {:ok, reg, _} = Registry.register(reg, "x", pid(2), nil, "b")
      assert {:error, :replaced, ^reg} = Registry.register(reg, "x", pid(3), nil, "a")
      # Under another id it is a stranger.
      assert {:ok, _, _} = Registry.register(reg, "y", pid(3), nil, "a")
    end

    test "a run replacing its own stale connection, or one with no instance, isn't retired" do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      {:ok, reg, [{:replace, _, _}, _]} = Registry.register(reg, "x", pid(2), nil, "a")
      assert reg.retired == %{}

      {:ok, reg, _} = Registry.register(reg, "y", pid(3), nil, nil)
      {:ok, reg, _} = Registry.register(reg, "y", pid(4), nil, "b")
      assert reg.retired == %{}
    end

    test "the same pid again replaces nothing" do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      assert {:ok, _, [{:monitor, _}]} = Registry.register(reg, "x", pid(1), nil, "a")
    end

    test "at most 16 runs per id are remembered" do
      reg =
        Enum.reduce(1..40, Registry.new(), fn n, reg ->
          {:ok, reg, _} = Registry.register(reg, "x", pid(n), nil, "run#{n}")
          reg
        end)

      assert length(reg.retired["x"]) == 16
      assert hd(reg.retired["x"]) == "run39"
    end
  end

  describe "check" do
    test "says what register would, and registers nothing" do
      reg = Registry.new()
      assert Registry.check(reg, :shop, "run1") == :ok
      assert Registry.whereis(reg, :shop) == nil

      {:ok, reg, _} = Registry.register(reg, :shop, pid(1), nil, "run1")
      {:ok, reg, _} = Registry.register(reg, :shop, pid(2), nil, "run2")

      # run1 was replaced under :shop: turned away there, and nowhere else.
      assert Registry.check(reg, :shop, "run1") == {:error, :replaced}
      assert {:error, :replaced, ^reg} = Registry.register(reg, :shop, pid(3), nil, "run1")
      assert Registry.check(reg, :bank, "run1") == :ok
      # The run that holds the id, a new run, and one that names none.
      assert Registry.check(reg, :shop, "run2") == :ok
      assert Registry.check(reg, :shop, "run3") == :ok
      assert Registry.check(reg, :shop, nil) == :ok
      # Asking changed nothing: pid(2) still holds the id.
      assert Registry.whereis(reg, :shop) == pid(2)
    end
  end

  describe "down and forget" do
    setup do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      {:ok, reg, _} = Registry.register(reg, "x", pid(2), nil, "b")
      %{reg: reg}
    end

    test "a replaced pid going changes nothing about its id", %{reg: reg} do
      assert {reg, []} = Registry.down(reg, pid(1))
      assert Registry.whereis(reg, "x") == pid(2)
      assert reg.away == %{}
    end

    test "the id's pid going keeps its retired runs for the grace", %{reg: reg} do
      {reg, [{:forget_after, "x", mark}]} = Registry.down(reg, pid(2))
      assert Registry.whereis(reg, "x") == nil
      assert {:error, :replaced, _} = Registry.register(reg, "x", pid(3), nil, "a")

      reg = Registry.forget(reg, "x", mark)
      assert reg.retired == %{} and reg.away == %{}
      assert {:ok, _, _} = Registry.register(reg, "x", pid(3), nil, "a")
    end

    test "only the last going's forget forgets", %{reg: reg} do
      {reg, [{:forget_after, "x", first}]} = Registry.down(reg, pid(2))
      {:ok, reg, _} = Registry.register(reg, "x", pid(3), nil, "b")
      {reg, [{:forget_after, "x", last}]} = Registry.down(reg, pid(3))
      assert first != last

      reg = Registry.forget(reg, "x", first)
      assert {:error, :replaced, _} = Registry.register(reg, "x", pid(4), nil, "a")
      reg = Registry.forget(reg, "x", last)
      assert {:ok, _, _} = Registry.register(reg, "x", pid(4), nil, "a")
    end

    test "a forget while the id is back forgets nothing", %{reg: reg} do
      {reg, [{:forget_after, "x", mark}]} = Registry.down(reg, pid(2))
      {:ok, reg, _} = Registry.register(reg, "x", pid(3), nil, "b")
      assert Registry.forget(reg, "x", mark) == reg
    end

    test "an id with nothing retired sets no timer" do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      assert {reg, []} = Registry.down(reg, pid(1))
      assert reg == %{Registry.new() | marks: reg.marks}
    end

    test "an unknown pid going changes nothing" do
      {:ok, reg, _} = Registry.register(Registry.new(), "x", pid(1), nil, "a")
      assert {^reg, []} = Registry.down(reg, pid(9))
    end
  end

  # ---- properties ----

  # One step of a run: a fresh peer registering (each peer registers
  # once, as a server peer does), a live peer going, or a pending forget
  # firing (by index, so any order, early or late, is tried).
  defp step(instances, ids \\ 0..2, weights \\ {1, 1, 1}) do
    {r, d, f} = weights

    frequency([
      {r, tuple({constant(:register), integer(ids), member_of([nil | instances])})},
      {d, tuple({constant(:down), integer(0..1_000)})},
      {f, tuple({constant(:forget), integer(0..1_000)})}
    ])
  end

  defp run(steps), do: Enum.reduce(steps, start(), &apply_step/2)

  defp start,
    do: %{
      reg: Registry.new(),
      next: 0,
      live: [],
      pending: [],
      # Who holds each id: told nothing, not gone.
      holders: %{},
      # The test's own account of runs replaced and not yet forgotten (the
      # last 16 per id), and of each id's last going.
      replaced: %{},
      last_going: %{},
      history: []
    }

  defp apply_step({:register, id, instance}, s) do
    pid = pid(s.next)
    s = %{s | next: s.next + 1, history: [{:register, id, instance} | s.history]}
    retired_before = Map.get(s.reg.retired, id, [])

    case Registry.register(s.reg, id, pid, nil, instance) do
      {:error, :replaced, reg} ->
        assert reg == s.reg
        assert instance != nil and instance in retired_before

        assert instance in Map.get(s.replaced, id, []),
               "a run refused that wasn't replaced: #{inspect(Enum.reverse(s.history))}"

        s

      {:ok, reg, effects} ->
        # (b) a run the test saw replaced, not since forgotten, is refused.
        refute instance != nil and instance in Map.get(s.replaced, id, []),
               "a replaced run came back: #{inspect(Enum.reverse(s.history))}"

        # (c) a run re-registering its own instance is never retired.
        refute instance != nil and instance in Map.get(reg.retired, id, [])

        assert List.last(effects) == {:monitor, pid}

        {holders, replaced} =
          case Map.get(s.holders, id) do
            nil ->
              assert effects == [{:monitor, pid}]
              {Map.put(s.holders, id, {pid, instance}), s.replaced}

            {old, old_instance} ->
              assert {:replace, old, nil} in effects

              replaced =
                if old_instance != nil and old_instance != instance,
                  do:
                    Map.update(
                      s.replaced,
                      id,
                      [old_instance],
                      &Enum.take([old_instance | &1], 16)
                    ),
                  else: s.replaced

              {Map.put(s.holders, id, {pid, instance}), replaced}
          end

        %{s | reg: reg, live: [pid | s.live], holders: holders, replaced: replaced}
    end
    |> invariants()
  end

  defp apply_step({:down, _}, %{live: []} = s), do: s

  defp apply_step({:down, n}, s) do
    pid = Enum.at(s.live, rem(n, length(s.live)))
    {reg, effects} = Registry.down(s.reg, pid)

    holders = Map.reject(s.holders, fn {_id, {holder, _}} -> holder == pid end)

    # Each going numbered by the test itself, not by the registry's marks,
    # so marks that fail to tell goings apart are caught.
    goings = Enum.map(effects, fn {:forget_after, id, mark} -> {id, mark, length(s.history)} end)
    pending = goings ++ s.pending
    last_going = Map.merge(s.last_going, Map.new(goings, fn {id, _, n} -> {id, n} end))

    %{
      s
      | reg: reg,
        live: List.delete(s.live, pid),
        holders: holders,
        pending: pending,
        last_going: last_going,
        history: [{:down, pid} | s.history]
    }
    |> invariants()
  end

  defp apply_step({:forget, _}, %{pending: []} = s), do: s

  defp apply_step({:forget, n}, s) do
    {id, mark, going} = Enum.at(s.pending, rem(n, length(s.pending)))
    reg = Registry.forget(s.reg, id, mark)

    # The test's own account: a forget of the id's last going, while it
    # is still away, forgets it.
    replaced =
      if not is_map_key(s.holders, id) and Map.get(s.last_going, id) == going,
        do: Map.delete(s.replaced, id),
        else: s.replaced

    %{
      s
      | reg: reg,
        pending: List.delete(s.pending, {id, mark, going}),
        replaced: replaced,
        history: [{:forget, id, mark} | s.history]
    }
    |> invariants()
  end

  defp invariants(s) do
    # (a) an id maps to at most one pid, the one holding it, and each pid
    # it maps to knows it by that id.
    assert Map.new(s.holders, fn {id, {pid, _}} -> {id, pid} end) == s.reg.ids

    for {id, pid} <- s.reg.ids do
      assert {^id, _, _} = Map.fetch!(s.reg.pids, pid)
    end

    # (d) at most 16 runs per id.
    for {_id, runs} <- s.reg.retired, do: assert(length(runs) <= 16)

    s
  end

  property "(a)-(c): one pid per id, replaced runs refused for the grace, own runs never retired" do
    check all(steps <- list_of(step(["a", "b", "c"]), max_length: 80), max_runs: 500) do
      run(steps)
    end
  end

  property "(d): no more than 16 runs per id are remembered" do
    instances = Enum.map(1..40, &"run#{&1}")

    # One id, mostly registering: its retired runs pile up past 16.
    check all(steps <- list_of(step(instances, 0..0, {8, 1, 1}), max_length: 200), max_runs: 200) do
      run(steps)
    end
  end

  property "(e): once every peer is gone and every forget has fired, nothing is left" do
    check all(steps <- list_of(step(["a", "b", "c", "d"]), max_length: 80), max_runs: 500) do
      s = run(steps)
      s = Enum.reduce(s.live, s, fn _, s -> apply_step({:down, 0}, s) end)
      s = Enum.reduce(s.pending, s, fn _, s -> apply_step({:forget, 0}, s) end)

      assert s.reg == %{Registry.new() | marks: s.reg.marks},
             "left behind: #{inspect(s.reg)} after #{inspect(Enum.reverse(s.history))}"
    end
  end
end
