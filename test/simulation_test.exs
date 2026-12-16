defmodule Hermetic.SimulationTest do
  @moduledoc """
  The client and its server peers, as their cores, over a simulated
  network that is slow, one-way, lossy and paused, under virtual time
  (`Hermetic.Test.Simulation`), for many seeds. Each run is held to the
  ledger of `test/whole_test.exs` and to the limits a core keeps.

  `SIM_SEEDS=n` runs n seeds (default: a few seconds' worth), from
  `SIM_FROM` (default 1). `SIM_SEED=s` runs one seed, the way a failure
  says to replay it. `SIM_STATS=1` prints what the
  runs did. `mix test --only simulation` runs the long version.
  """
  # It runs on every scheduler: alone, so the tests that wait on real
  # time are not starved while it does.
  use ExUnit.Case, async: false

  alias Hermetic.Conformance.Mutants
  alias Hermetic.Test.Simulation

  @moduletag timeout: :infinity

  @seeds String.to_integer(System.get_env("SIM_SEEDS", "200"))
  @from String.to_integer(System.get_env("SIM_FROM", "1"))

  # Seeds that found a bug, and the issue it is filed under: they are
  # skipped by the default run until it is fixed, and run alone by
  # SIM_SEED.
  @known %{}

  test "a client and its server peers keep every promise over a network that misbehaves" do
    seeds =
      case System.get_env("SIM_SEED") do
        nil -> Enum.to_list(@from..(@from + @seeds - 1)//1) -- Map.keys(@known)
        seed -> [String.to_integer(seed)]
      end

    results = run_all(seeds, [])
    if System.get_env("SIM_STATS"), do: IO.puts(stats(results))

    case Enum.filter(results, &(&1.violations != [])) do
      [] ->
        :ok

      [first | _] = failed ->
        flunk(
          "#{length(failed)} of #{length(seeds)} seeds broke a promise " <>
            "(#{Enum.map_join(Enum.take(failed, 10), ", ", & &1.seed)}).\n\n" <>
            Simulation.report(first)
        )
    end

    # A simulation that never reaches a limit or a fault checks nothing
    # there: over the default run, each is reached.
    if length(seeds) >= 100 do
      totals = totals(results)

      for key <- [
            {:call, :ok},
            {:call, :timeout},
            {:call, :interrupted},
            {:call, :busy},
            {:call, :remote_busy},
            {:call, :raised},
            {:call, :bad_reply},
            {:call, :not_understood},
            {:call, :disconnected},
            {:cast, :ok},
            {:cast, :busy},
            {:sync, :ok},
            {:connection, :down, :silent},
            {:connection, :down, :closed},
            {:connection, :down, :stuck},
            :handed_back,
            :progress,
            :caller_died,
            :frame_lost,
            {:parts, :call},
            {:parts, :cast},
            {:parts, :reply}
          ] do
        assert Map.get(totals, key, 0) > 0, "no run reached #{inspect(key)}: #{stats(results)}"
      end
    end
  end

  # Each copy of the core with one deliberate mistake
  # (test/support/conformance_mutants.ex) is caught within a few seeds:
  # the checks have teeth.
  for mutant <- [
        Mutants.CoreForgetsCall,
        Mutants.CoreKeepsHandlers,
        Mutants.CoreCallsWhileDown,
        Mutants.CoreSilentClient,
        Mutants.CoreUpAtReady
      ] do
    test "#{inspect(mutant)} is caught" do
      caught =
        Enum.find_value(1..40, fn seed ->
          result = Simulation.run(seed, impl: unquote(mutant), length: 5_000)
          result.violations != [] and result
        end)

      assert caught, "#{inspect(unquote(mutant))} kept every promise for 40 seeds"
    end
  end

  @tag :simulation
  test "many more seeds, and longer runs" do
    seeds = Enum.to_list(@from..(@from + 2_000 - 1)//1) -- Map.keys(@known)
    results = run_all(seeds, length: 60_000)
    IO.puts(stats(results))
    failed = Enum.filter(results, &(&1.violations != []))
    assert failed == [], Simulation.report(hd(failed))
  end

  defp run_all(seeds, opts) do
    seeds
    |> Task.async_stream(&Simulation.run(&1, opts), timeout: :infinity, ordered: true)
    |> Enum.map(fn {:ok, result} -> %{result | trace: trace(result)} end)
  end

  # Only a failed run keeps its trace.
  defp trace(%{violations: []}), do: []
  defp trace(%{trace: trace}), do: trace

  defp totals(results) do
    Enum.reduce(results, %{}, fn r, acc ->
      Map.merge(acc, normalise(r.stats), fn _k, a, b -> a + b end)
    end)
  end

  defp normalise(stats) do
    Map.new(stats, fn
      {{:call, {:remote, :busy}}, v} -> {{:call, :remote_busy}, v}
      other -> other
    end)
  end

  defp stats(results) do
    results
    |> totals()
    |> Enum.sort()
    |> Enum.map_join("\n", fn {k, v} -> "  #{inspect(k)}: #{v}" end)
    |> then(&"#{length(results)} runs:\n#{&1}")
  end
end
