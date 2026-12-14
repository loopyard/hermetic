defmodule Hermetic.Conformance do
  @moduledoc """
  Replays traces of the TLA+ models (formal/tla/traces/, written by
  formal/tla/traces.sh) through the pure modules they describe, step by
  step: each action of the model is mapped to the function calls it
  stands for, the results must say what the model says (busy, gap,
  overloaded, bad ack, nothing waiting), and after each step an
  abstraction of the module's data must equal the model's next state.

  `CONFORMANCE_TRACES=dir` replays another set (a fresh one, say, made
  with `formal/tla/traces.sh dir SEED`).
  """

  @formal Path.expand("../../formal/tla", __DIR__)

  @doc "The trace files to replay whose names start with `prefix`."
  def files(prefix) do
    dir = System.get_env("CONFORMANCE_TRACES") || Path.join(@formal, "traces")

    dir
    |> Path.join(prefix <> "*.json")
    |> Path.wildcard()
    |> Enum.sort()
  end

  @doc """
  One trace file: its header and its traces, each a list of
  `{action, state}` with every state whole.
  """
  def load(path) do
    data = path |> File.read!() |> JSON.decode!()

    traces =
      for trace <- data["traces"] do
        {steps, _} =
          Enum.map_reduce(trace, %{}, fn step, before ->
            {diff, action} = Map.pop!(step, "s")
            state = Map.merge(before, diff)
            {{action, state}, state}
          end)

        steps
      end

    {Map.delete(data, "traces"), traces}
  end

  @doc """
  The model files a trace file was made from that have changed since
  (their SHA-256 differs): traces of a model that is no longer the model.
  """
  def stale(header) do
    for {name, sha} <- header["sources"],
        hash(Path.join(@formal, name)) != sha,
        do: name
  end

  defp hash(path) do
    case File.read(path) do
      {:ok, bytes} -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      {:error, _} -> :missing
    end
  end

  @doc """
  Replays every trace of every file through `replayer.replay/3` (with
  `impl`, the module under test). Returns the number of traces and steps
  replayed, the actions seen, and every disagreement.
  """
  def replay_all(files, replayer, impl) do
    Enum.reduce(files, %{traces: 0, steps: 0, actions: MapSet.new(), failures: []}, fn file,
                                                                                       acc ->
      {header, traces} = load(file)

      traces
      |> Enum.with_index(1)
      |> Enum.reduce(acc, fn {trace, i}, acc ->
        acc = %{
          acc
          | traces: acc.traces + 1,
            steps: acc.steps + length(trace),
            actions: Enum.reduce(trace, acc.actions, fn {a, _}, s -> MapSet.put(s, a["a"]) end)
        }

        case replayer.replay(trace, header["constants"], impl) do
          :ok ->
            acc

          {:error, failure} ->
            %{acc | failures: [Map.merge(failure, %{file: file, trace: i}) | acc.failures]}
        end
      end)
    end)
    |> Map.update!(:failures, &Enum.reverse/1)
  end

  @doc "A disagreement, said so a person can find it in the trace file."
  def describe(%{file: file, trace: trace, step: step, action: action} = f) do
    """
    #{Path.relative_to_cwd(file)}: trace #{trace}, step #{step}, action #{inspect(action)}
      #{f.what}
      model says: #{inspect(f.expected, limit: :infinity)}
      code says:  #{inspect(f.actual, limit: :infinity)}
    """
  end

  @doc """
  Runs `steps` (a list of `{action, state}`) through `fun`, which gets
  `{action, before, after, acc}` and returns `{:ok, acc}` or
  `{:error, what, expected, actual}`; stops at the first disagreement.
  """
  def walk([{init, first} | rest], acc, fun) do
    with {:ok, acc} <- step(fun, init, nil, first, acc, 1) do
      rest
      |> Enum.with_index(2)
      |> Enum.reduce_while({first, acc}, fn {{action, now}, i}, {before, acc} ->
        case step(fun, action, before, now, acc, i) do
          {:ok, acc} -> {:cont, {now, acc}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:error, _} = error -> error
        _ -> :ok
      end
    end
  end

  defp step(fun, action, before, now, acc, i) do
    case safely(fn -> fun.(action, before, now, acc) end) do
      {:ok, acc} ->
        {:ok, acc}

      {:error, what, expected, actual} ->
        {:error, %{step: i, action: action, what: what, expected: expected, actual: actual}}
    end
  end

  # A function that raises (no clause for what the model did) is the code
  # disagreeing, not the test crashing.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, "the code raised", "no exception", Exception.format_banner(:error, e)}
  end

  @doc "`{:ok, acc}` if `expected == actual`, else a disagreement."
  def same(what, expected, actual, acc) do
    if expected == actual, do: {:ok, acc}, else: {:error, what, expected, actual}
  end

  @doc "Element `i` (1-based, as in TLA+) of a sequence."
  def at(list, i), do: Enum.at(list, i - 1)
end
