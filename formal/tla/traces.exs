# Turns the trace modules TLC writes in simulation mode (-simulate
# file=DIR/tr) into one JSON file, for the conformance tests to replay.
#
#   elixir traces.exs SPEC.tla CONFIG.cfg SEED DEPTH TRDIR OUT.json SOURCE...
#
# Each trace is a list of steps: the trace module's `act` (its "a" is the
# action's name, the rest its arguments) with "s", the state after it.
# The first step's "s" is the whole initial state, each later one only
# the variables that changed. Variables named in $DROP (history kept only
# for the model's own invariants) are left out, to keep the files small.
# SOURCE files are hashed into the output, so a test can tell traces made
# from a model that has since changed.

defmodule TlaValue do
  @moduledoc false

  # TLC's printed values: <<seq>>, {set}, [rec |-> v], (k :> v @@ ...),
  # strings, integers, TRUE/FALSE and model values.
  def parse_state(text) do
    {pairs, []} = conj(tokens(text), [])
    Map.new(pairs)
  end

  def parse(text) do
    {v, []} = value(tokens(text))
    v
  end

  defp conj([], acc), do: {Enum.reverse(acc), []}

  defp conj([:and, {:id, name}, :eq | rest], acc) do
    {v, rest} = value(rest)
    conj(rest, [{name, v} | acc])
  end

  defp value([:lseq, :rseq | rest]), do: {[], rest}
  defp value([:lseq | rest]), do: list(rest, :rseq, [])
  defp value([:lset, :rset | rest]), do: {[], rest}
  defp value([:lset | rest]), do: list(rest, :rset, [])
  defp value([:lrec | rest]), do: record(rest, [])
  defp value([:lpar | rest]), do: function(rest, [])
  defp value([{:str, s} | rest]), do: {s, rest}
  defp value([{:int, i} | rest]), do: {i, rest}
  defp value([{:id, "TRUE"} | rest]), do: {true, rest}
  defp value([{:id, "FALSE"} | rest]), do: {false, rest}
  defp value([{:id, name} | rest]), do: {name, rest}

  defp list(tokens, close, acc) do
    {v, rest} = value(tokens)

    case rest do
      [:comma | rest] -> list(rest, close, [v | acc])
      [^close | rest] -> {Enum.reverse([v | acc]), rest}
    end
  end

  defp record([{:id, field}, :maps | rest], acc) do
    {v, rest} = value(rest)

    case rest do
      [:comma | rest] -> record(rest, [{field, v} | acc])
      [:rrec | rest] -> {Map.new([{field, v} | acc]), rest}
    end
  end

  defp function(tokens, acc) do
    {k, [:colon_gt | rest]} = value(tokens)
    {v, rest} = value(rest)

    case rest do
      [:atat | rest] -> function(rest, [{key(k), v} | acc])
      [:rpar | rest] -> {Map.new([{key(k), v} | acc]), rest}
    end
  end

  defp key(k) when is_integer(k), do: Integer.to_string(k)
  defp key(k) when is_binary(k), do: k

  defp tokens(text), do: tokens(text, [])
  defp tokens("", acc), do: Enum.reverse(acc)
  defp tokens(<<c, rest::binary>>, acc) when c in ~c" \t\r\n", do: tokens(rest, acc)
  defp tokens("<<" <> rest, acc), do: tokens(rest, [:lseq | acc])
  defp tokens(">>" <> rest, acc), do: tokens(rest, [:rseq | acc])
  defp tokens("|->" <> rest, acc), do: tokens(rest, [:maps | acc])
  defp tokens(":>" <> rest, acc), do: tokens(rest, [:colon_gt | acc])
  defp tokens("@@" <> rest, acc), do: tokens(rest, [:atat | acc])
  defp tokens("/\\" <> rest, acc), do: tokens(rest, [:and | acc])
  defp tokens("{" <> rest, acc), do: tokens(rest, [:lset | acc])
  defp tokens("}" <> rest, acc), do: tokens(rest, [:rset | acc])
  defp tokens("[" <> rest, acc), do: tokens(rest, [:lrec | acc])
  defp tokens("]" <> rest, acc), do: tokens(rest, [:rrec | acc])
  defp tokens("(" <> rest, acc), do: tokens(rest, [:lpar | acc])
  defp tokens(")" <> rest, acc), do: tokens(rest, [:rpar | acc])
  defp tokens("," <> rest, acc), do: tokens(rest, [:comma | acc])
  defp tokens("=" <> rest, acc), do: tokens(rest, [:eq | acc])

  defp tokens("\"" <> rest, acc) do
    {s, rest} = string(rest, "")
    tokens(rest, [{:str, s} | acc])
  end

  defp tokens(text, acc) do
    case Regex.run(~r/\A(-?\d+)|\A([A-Za-z_][A-Za-z0-9_]*)/, text) do
      [m, int] when int != "" ->
        tokens(binary_part(text, byte_size(m), byte_size(text) - byte_size(m)), [
          {:int, String.to_integer(int)} | acc
        ])

      [m, _, id] ->
        tokens(binary_part(text, byte_size(m), byte_size(text) - byte_size(m)), [{:id, id} | acc])
    end
  end

  defp string("\\\"" <> rest, acc), do: string(rest, acc <> "\"")
  defp string("\\\\" <> rest, acc), do: string(rest, acc <> "\\")
  defp string("\"" <> rest, acc), do: {acc, rest}
  defp string(<<c::utf8, rest::binary>>, acc), do: string(rest, acc <> <<c::utf8>>)
end

[spec, cfg, seed, depth, dir, out | sources] = System.argv()

constants =
  File.read!(cfg)
  |> String.split("\n")
  |> Enum.map(&String.trim/1)
  |> Enum.drop_while(&(&1 != "CONSTANTS"))
  |> Enum.drop(1)
  |> Enum.take_while(&String.contains?(&1, "="))
  |> Map.new(fn line ->
    [k, v] = String.split(line, "=", parts: 2)
    {String.trim(k), TlaValue.parse(v)}
  end)

states = fn path ->
  File.read!(path)
  |> String.split(~r/^STATE_\d+ == *$/m)
  |> tl()
  |> Enum.map(fn chunk ->
    chunk |> String.split(~r/^=+$/m) |> hd() |> TlaValue.parse_state()
  end)
end

drop = String.split(System.get_env("DROP", ""))

steps = fn states ->
  {steps, _} =
    Enum.map_reduce(states, %{}, fn state, before ->
      {act, vars} = Map.pop!(state, "act")
      vars = Map.drop(vars, drop)
      changed = for {k, v} <- vars, Map.get(before, k, :none) != v, into: %{}, do: {k, v}
      {Map.put(act, "s", changed), vars}
    end)

  steps
end

files =
  File.ls!(dir)
  |> Enum.filter(&String.starts_with?(&1, "tr_"))
  |> Enum.sort_by(fn name ->
    name |> String.split("_") |> tl() |> Enum.map(&String.to_integer/1)
  end)

traces = for f <- files, do: steps.(states.(Path.join(dir, f)))

hashes =
  Map.new(sources, fn path ->
    {Path.basename(path), :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)}
  end)

header = %{
  "spec" => Path.basename(spec),
  "config" => Path.basename(cfg),
  "seed" => String.to_integer(seed),
  "depth" => String.to_integer(depth),
  "constants" => constants,
  "dropped" => drop,
  "sources" => hashes
}

# One step per line, so a changed trace shows as a readable diff.
body =
  traces
  |> Enum.map(fn trace -> "[\n" <> Enum.map_join(trace, ",\n", &JSON.encode!/1) <> "\n]" end)
  |> Enum.join(",\n")

head = header |> JSON.encode!() |> String.trim_trailing("}")
File.write!(out, head <> ",\"traces\":[\n" <> body <> "\n]}\n")
IO.puts("#{out}: #{length(traces)} traces, #{Enum.sum(Enum.map(traces, &length/1))} steps")
