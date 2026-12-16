defmodule Hermetic.Test.Whole.Handlers do
  @moduledoc false
  # What the whole-connection tests speak, the protocol "whole": calls
  # and casts both ways, each numbered by the test so its handler can say
  # it ran. Every handler writes down that it ran, first thing, in the
  # test's table (`peer.assigns.tab`, a duplicate bag): {{:ran, n}, peer}
  # for a call, {{:handled, n}, peer, order} for a cast.

  defguard ask?(n, how, ms)
           when is_integer(n) and how in [:answer, :slow, :raise, :bad, :hang] and
                  is_integer(ms) and ms in 0..20_000

  def run(n, how, ms, peer) do
    :ets.insert(peer.assigns.tab, {{:ran, n}, peer.pid})

    case how do
      :answer ->
        {:echo, n}

      :raise ->
        raise "whole: a handler that raises"

      # Not plain data: its caller is told :bad_reply.
      :bad ->
        {:not_plain, n, self()}

      # A handler that takes `ms` to answer: the work, not a wait.
      slow when slow in [:slow, :hang] ->
        Process.sleep(ms)
        {:echo, n}
    end
  end

  def handle(n, ms, peer) do
    :ets.insert(peer.assigns.tab, {{:handled, n}, peer.pid, System.unique_integer([:monotonic])})
    # A handler that takes `ms`: the work, not a wait.
    if ms > 0, do: Process.sleep(ms)
    :ok
  end
end

defmodule Hermetic.Test.Whole.Server do
  @moduledoc false
  # The listener's side of "whole". It understands :extra and
  # :extra_note with one field, as version 1 of the protocol has them; a
  # client that says them with a tag as well (as `ClientB`'s tests do) is
  # told :not_understood.
  @behaviour Hermetic.Handler
  import Hermetic.Test.Whole.Handlers

  @impl true
  def handle_call({:ask, n, how, ms}, peer) when ask?(n, how, ms), do: run(n, how, ms, peer)
  def handle_call({:extra, n}, peer) when is_integer(n), do: run(n, :answer, 0, peer)

  @impl true
  def handle_cast({:note, n, ms}, peer) when is_integer(n) and ms in 0..20_000,
    do: handle(n, ms, peer)

  def handle_cast({:extra_note, n}, peer) when is_integer(n), do: handle(n, 0, peer)
end

defmodule Hermetic.Test.Whole.Client do
  @moduledoc false
  # The dialing side of "whole".
  @behaviour Hermetic.Handler
  import Hermetic.Test.Whole.Handlers

  @impl true
  def handle_call({:ask_back, n, how, ms}, peer) when ask?(n, how, ms),
    do: run(n, how, ms, peer)

  @impl true
  def handle_cast({:tell, n, ms}, peer) when is_integer(n) and ms in 0..20_000,
    do: handle(n, ms, peer)
end

defmodule Hermetic.Test.Whole.Ledger do
  @moduledoc """
  What a test asked of the library, what came back, and what the handlers
  say ran; and the library's guarantees (docs/spec.md C1-C5, L1, L4, L5,
  F2) checked of all three together.

  A ledger is a map: `calls` by number, `casts` in the order sent, and
  the peers killed outright (whose unacknowledged casts nothing can hand
  back: F2). Events are everything the test process received, in order:
  `{:hermetic, pid, event}` from watching, and `{:whole_synced, sender,
  upto, handled}` it put there itself when a `sync/2` said `:ok`, and
  `{:whole_listener_restarted}` before it stopped or killed the listener.
  """

  @never_sent [:disconnected, :busy, :not_understood, :refused]
  @errors [
    :timeout,
    :interrupted,
    :disconnected,
    :refused,
    :busy,
    :raised,
    :bad_reply,
    :failed,
    :not_understood
  ]

  def new, do: %{calls: %{}, casts: [], killed: MapSet.new()}

  def call(ledger, n, info), do: put_in(ledger, [:calls, n], Map.put(info, :result, :pending))

  def answered(ledger, n, result, elapsed),
    do:
      update_in(ledger, [:calls, n], fn
        %{result: :pending} = c -> %{c | result: result} |> Map.put(:elapsed, elapsed)
        c -> Map.update(c, :twice, [result], &[result | &1])
      end)

  def cast(ledger, n, info), do: %{ledger | casts: [Map.put(info, :n, n) | ledger.casts]}
  def killed(ledger, pid), do: %{ledger | killed: MapSet.put(ledger.killed, pid)}

  @doc "Every way the ledger, the events and the handlers' table disagree with the guarantees."
  def violations(ledger, events, rows) do
    ran =
      for {{:ran, n}, pid} <- rows,
          reduce: %{},
          do: (acc -> Map.update(acc, n, [pid], &[pid | &1]))

    handled =
      for({{:handled, n}, pid, order} <- rows, do: {:handled, n, pid, order})
      |> Enum.sort_by(&elem(&1, 3))

    calls(ledger, ran) ++ casts(ledger, events, handled) ++ watchers(events)
  end

  # ---- calls ----

  defp calls(ledger, ran) do
    Enum.flat_map(Enum.sort(ledger.calls), fn {n, c} ->
      call_violations(n, c, Map.get(ran, n, []))
    end) ++
      for {n, pids} <- ran, length(pids) > 1, do: "call #{n} ran #{length(pids)} times (C5)"
  end

  defp call_violations(n, c, ran) do
    ran? = ran != []
    what = "call #{n} (#{inspect(c.message)}, timeout #{inspect(c.timeout)})"

    [
      if(Map.has_key?(c, :twice), do: "#{what} returned more than once: #{inspect(c.twice)}"),
      case c.result do
        :pending when c.killed? ->
          nil

        :pending ->
          "#{what} never returned (C1)"

        {:ok, {:echo, ^n}} when ran? and c.how in [:answer, :slow] ->
          nil

        {:ok, {:echo, ^n}} when not ran? ->
          "#{what} answered {:ok, _} but its handler never ran (C3)"

        {:ok, other} ->
          "#{what} answered #{inspect({:ok, other})}: not its own answer, or from a handler that can't answer (C2)"

        {:error, {:invalid, _}} when ran? ->
          "#{what} said {:invalid, _} (never sent) but its handler ran (C3)"

        {:error, {:invalid, _}} ->
          nil

        {:error, reason} when reason in @never_sent and ran? ->
          "#{what} said #{inspect(reason)} (never sent / not run) but its handler ran (C3)"

        # The other side's max_calls were running (L2): answered, and
        # not run, on its word (C3).
        {:error, {:remote, :busy}} when ran? ->
          "#{what} said {:remote, :busy} (not run, on the other side's word) but its handler ran (C3)"

        {:error, {:remote, :busy}} ->
          nil

        {:error, reason} when reason in [:raised, :bad_reply] and not ran? ->
          "#{what} said #{inspect(reason)} (it ran, and failed) but its handler never ran"

        {:error, :raised} when c.how not in [:raise] ->
          "#{what} said :raised, but its handler (#{c.how}) does not raise"

        {:error, :bad_reply} when c.how != :bad ->
          "#{what} said :bad_reply, but its handler (#{c.how}) answers plain data"

        {:error, :not_understood} when c.how != :not_understood ->
          "#{what} said :not_understood, but its handler has a clause for it"

        {:error, reason} when reason in [:failed, :refused] ->
          "#{what} said #{inspect(reason)}, which honest peers with handlers never say"

        {:error, reason} when reason in @errors ->
          nil

        other ->
          "#{what} returned #{inspect(other)}, outside the documented vocabulary"
      end,
      late(what, c)
    ]
    |> Enum.reject(&is_nil/1)
  end

  # C1: within its timeout plus a second (and a little for the machine).
  defp late(what, %{elapsed: ms, timeout: t}) when is_integer(t) and ms > t + 1_500,
    do: "#{what} took #{ms} ms, past its timeout plus a second (C1)"

  defp late(_what, _c), do: nil

  # ---- casts ----

  defp casts(ledger, events, handled) do
    sent = Enum.reverse(ledger.casts)
    by_n = Map.new(sent, &{&1.n, &1})
    # Taken by cast/2. One no clause of the other side's handler matches
    # (`understood?: false`) is taken too, and then dropped there: it is
    # acknowledged, and never handled.
    taken = Enum.filter(sent, &(&1.result == :ok))
    ok = Enum.filter(taken, &Map.get(&1, :understood?, true))
    ok_by_sender = Enum.group_by(ok, & &1.sender, & &1.n)
    taken_by_sender = Enum.group_by(taken, & &1.sender, & &1.n)

    dropped =
      for c <- taken,
          not Map.get(c, :understood?, true),
          do: c.n

    positions =
      Map.new(ok_by_sender, fn {pid, ns} -> {pid, ns |> Enum.with_index() |> Map.new()} end)

    handed =
      for {:hermetic, pid, {:unacknowledged, list}} <- events,
          do: {pid, Enum.map(list, &cast_n/1)}

    handed_by_sender =
      Enum.reduce(handed, %{}, fn {pid, ns}, acc -> Map.update(acc, pid, ns, &(&1 ++ ns)) end)

    handled_ns = Enum.map(handled, &elem(&1, 1))
    handled_set = MapSet.new(handled_ns)
    handed_set = handed |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()

    dupes =
      for {n, k} <- Enum.frequencies(handled_ns),
          k > 1,
          do: "cast #{n} was handled #{k} times (L1: at most once)"

    not_ok =
      for n <- handled_ns,
          c = by_n[n],
          c.result != :ok,
          do: "cast #{n} was handled, but cast/2 said #{inspect(c.result)} (never sent)"

    unknown =
      for n <- handled_ns, not Map.has_key?(by_n, n), do: "cast #{n} was handled, never cast"

    misunderstood =
      for n <- dropped,
          MapSet.member?(handled_set, n),
          do: "cast #{n} was handled, but no clause of the other side's handler matches it"

    # Handled on one connection: in the order sent, none skipped. A
    # connection is the server peer: the one that handled it (casts from
    # a client) or that sent it (casts from the server).
    groups =
      handled
      |> Enum.filter(fn {:handled, n, _, _} -> by_n[n] && by_n[n].result == :ok end)
      |> Enum.group_by(fn {:handled, n, pid, _} ->
        c = by_n[n]
        if c.dir == :c2s, do: {:c2s, pid}, else: {:s2c, c.sender}
      end)

    order =
      Enum.flat_map(groups, fn {conn, rows} ->
        ns = Enum.map(rows, &elem(&1, 1))
        senders = ns |> Enum.map(&by_n[&1].sender) |> Enum.uniq()

        cond do
          length(senders) > 1 ->
            ["casts from #{length(senders)} senders handled on one connection #{inspect(conn)}"]

          ns != Enum.sort(ns) ->
            ["casts handled out of order on #{inspect(conn)}: #{inspect(ns)} (L1)"]

          true ->
            # Where each is among its sender's casts taken: one after
            # another, none between left out.
            index = Map.fetch!(positions, hd(senders))
            at = Enum.map(ns, &Map.fetch!(index, &1))

            if at == Enum.to_list(hd(at)..(hd(at) + length(at) - 1)//1),
              do: [],
              else: [
                "casts handled on #{inspect(conn)} skip one sent between: handled #{inspect(ns)} (L1)"
              ]
        end
      end)

    back =
      Enum.flat_map(handed_by_sender, fn {pid, ns} ->
        oks = MapSet.new(Map.get(taken_by_sender, pid, []))

        [
          if(ns != Enum.sort(ns) or ns != Enum.uniq(ns),
            do:
              "casts handed back by #{inspect(pid)} not oldest first, or twice: #{inspect(ns)} (L5)"
          ),
          case Enum.reject(ns, &MapSet.member?(oks, &1)) do
            [] ->
              nil

            odd ->
              said = for n <- odd, do: {n, by_n[n] && Map.take(by_n[n], [:sender, :result])}

              "casts handed back by #{inspect(pid)} that cast/2 never said :ok to: #{inspect(said)}"
          end
        ]
      end)
      |> Enum.reject(&is_nil/1)

    vanished =
      for c <- ok,
          not MapSet.member?(handled_set, c.n),
          not MapSet.member?(handed_set, c.n),
          not MapSet.member?(ledger.killed, c.sender),
          do:
            "cast #{c.n} (#{c.dir}, by #{inspect(c.sender)}) was taken (:ok) and then neither handled nor handed back (L5)"

    dupes ++
      not_ok ++
      unknown ++ misunderstood ++ order ++ back ++ vanished ++ syncs(events, ok_by_sender)
  end

  # After sync/2 said :ok, every cast sent before it was handled by then,
  # or handed back before (from an earlier connection); and none of them
  # is handed back later: it was acknowledged.
  #
  # Linear: what was handled stays handled, so each marker checks only
  # the casts since the one before. A marker whose snapshot is :checked
  # was checked for the first already, by whoever synced.
  defp syncs(events, ok_by_sender) do
    start = %{problems: [], handed: %{}, marks: %{}, left: ok_by_sender}

    events
    |> Enum.reduce(start, fn
      {:hermetic, pid, {:unacknowledged, list}}, acc ->
        ns = Enum.map(list, &cast_n/1)
        mark = Map.get(acc.marks, pid, 0)

        acc =
          case Enum.filter(ns, &(&1 <= mark)) do
            [] ->
              acc

            old ->
              problem(
                acc,
                "casts #{inspect(old)} handed back by #{inspect(pid)} after sync/2 said :ok to them (L5)"
              )
          end

        handed = acc.handed |> Map.get(pid, MapSet.new()) |> MapSet.union(MapSet.new(ns))
        %{acc | handed: Map.put(acc.handed, pid, handed)}

      {:whole_synced, pid, upto, snapshot}, acc ->
        {now, later} = acc.left |> Map.get(pid, []) |> Enum.split_while(&(&1 <= upto))
        back = Map.get(acc.handed, pid, MapSet.new())

        missing =
          if snapshot == :checked,
            do: [],
            else: Enum.reject(now, &(MapSet.member?(snapshot, &1) or MapSet.member?(back, &1)))

        acc =
          if missing == [],
            do: acc,
            else:
              problem(
                acc,
                "sync/2 on #{inspect(pid)} said :ok, but casts #{inspect(missing)} sent before it were neither handled nor handed back"
              )

        %{
          acc
          | marks: Map.put(acc.marks, pid, max(upto, Map.get(acc.marks, pid, 0))),
            left: Map.put(acc.left, pid, later)
        }

      _other, acc ->
        acc
    end)
    |> Map.fetch!(:problems)
    |> Enum.reverse()
  end

  defp problem(acc, text), do: %{acc | problems: [text | acc.problems]}

  defp cast_n(message) when is_tuple(message), do: elem(message, 1)

  # ---- watchers (F2, F6) ----

  # A client told :replaced stands by (F6): it is turned away while the
  # newer connection holds the id, and for the grace after it goes, so
  # its next word is :up, and only once the id was free (another client's
  # connection ended: :down) or the listener, started again, forgot it
  # (`{:whole_listener_restarted}`, put there before the listener
  # stopped). Either is looked for since the client's last :up, not its
  # :replaced: each is told by a process of its own, so the :replaced a
  # listener said before it stopped, or before the newer client went, may
  # be heard after. Each event carries whether either came between, in
  # the order the test received them.
  defp watchers(events) do
    {seen, _} =
      Enum.reduce(events, {[], %{}}, fn
        {:hermetic, pid, event}, {seen, freed} ->
          seen = [{pid, {event, Map.get(freed, pid, false)}} | seen]

          case event do
            :up -> {seen, Map.put(freed, pid, false)}
            :down -> {seen, Map.new(freed, fn {p, f} -> {p, f or p != pid} end)}
            _ -> {seen, freed}
          end

        {:whole_listener_restarted}, {seen, freed} ->
          {seen, Map.new(freed, fn {p, _} -> {p, true} end)}

        _other, acc ->
          acc
      end)

    seen
    |> Enum.reverse()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {pid, seen} -> watcher(pid, seen) end)
  end

  defp watcher(pid, annotated) do
    seen = Enum.map(annotated, &elem(&1, 0))

    {problems, _} =
      annotated
      |> Enum.with_index()
      |> Enum.reduce({[], {nil, false}}, fn {{event, freed?}, i}, {problems, {last, unacked?}} ->
        problem =
          case {event, last, unacked?} do
            {{:unacknowledged, []}, _, _} ->
              "#{inspect(pid)} handed back an empty list"

            {{:unacknowledged, _}, _, true} ->
              "#{inspect(pid)} handed back twice without a change between"

            {{:unacknowledged, _}, :replaced, _} ->
              "#{inspect(pid)} handed back casts after :replaced"

            {{:unacknowledged, _}, _, _} ->
              nil

            {:up, _, true} ->
              "#{inspect(pid)} handed back casts, then said :up instead of :down (L5)"

            {status, status, _} ->
              "#{inspect(pid)} said #{inspect(status)} twice in a row (event #{i}): #{inspect(seen)}"

            {:up, :replaced, _} when freed? ->
              nil

            {:up, :replaced, _} ->
              "#{inspect(pid)} said :up after :replaced while the id was held, " <>
                "without the listener restarting (F6): #{inspect(seen)}"

            {_, :replaced, _} ->
              "#{inspect(pid)} said #{inspect(event)} after :replaced: #{inspect(seen)}"

            _ ->
              nil
          end

        last = if match?({:unacknowledged, _}, event), do: last, else: event
        {[problem | problems], {last, match?({:unacknowledged, _}, event)}}
      end)

    trailing =
      if match?({:unacknowledged, _}, List.last(seen)),
        do: ["#{inspect(pid)} handed back casts and then said nothing (L5: before :down)"],
        else: []

    (problems |> Enum.reject(&is_nil/1) |> Enum.reverse()) ++ trailing
  end
end

defmodule Hermetic.Test.Whole.Leaks do
  @moduledoc """
  What a test holds of the BEAM, before and after: processes, ports,
  ETS tables, registered names, its own links and monitors, and what the
  three Registries Hermetic starts hold.
  """

  @registries [Hermetic.Memory, Hermetic.Local, Hermetic.Listening]

  def snapshot do
    me = Process.info(self(), [:links, :monitors, :monitored_by])

    %{
      procs: MapSet.new(Process.list()),
      ports: MapSet.new(Port.list()),
      ets: MapSet.new(:ets.all()),
      registered: MapSet.new(Process.registered()),
      links: Enum.sort(me[:links]),
      monitors: Enum.sort(me[:monitors]),
      monitored_by: Enum.sort(me[:monitored_by]),
      registries: Map.new(@registries, &{&1, entries(&1)})
    }
  end

  def entries(registry),
    do:
      Registry.select(registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
      |> Enum.sort()

  @doc "What is held now that wasn't at `before`; empty when nothing leaked."
  def diff(before) do
    now = snapshot()

    %{
      procs: MapSet.difference(now.procs, before.procs) |> Enum.map(&describe/1),
      ports: MapSet.difference(now.ports, before.ports) |> Enum.map(&{&1, Port.info(&1)}),
      ets: MapSet.difference(now.ets, before.ets) |> Enum.map(&{&1, :ets.info(&1, :name)}),
      registered: MapSet.difference(now.registered, before.registered) |> Enum.to_list(),
      links: now.links -- before.links,
      monitors: now.monitors -- before.monitors,
      monitored_by: now.monitored_by -- before.monitored_by,
      registries:
        for(
          {reg, entries} <- now.registries,
          extra = entries -- before.registries[reg],
          extra != [],
          do: {reg, extra}
        ),
      nodes: Node.list()
    }
    |> Enum.reject(fn {_k, v} -> v == [] end)
    |> Map.new()
  end

  @doc "Waits, up to `ms`, for nothing to be held beyond `before`; gives what still is."
  def settle(before, ms) do
    deadline = System.monotonic_time(:millisecond) + ms
    settle_until(before, deadline)
  end

  defp settle_until(before, deadline) do
    diff = diff(before)

    cond do
      diff == %{} -> %{}
      System.monotonic_time(:millisecond) > deadline -> diff
      # Polling for the processes to settle, until the deadline.
      true -> Process.sleep(10) && settle_until(before, deadline)
    end
  end

  defp describe(pid) do
    info =
      Process.info(pid, [:initial_call, :current_function, :dictionary, :registered_name]) || []

    dict = Keyword.get(info, :dictionary, [])

    {pid,
     [
       initial_call: Keyword.get(dict, :"$initial_call", info[:initial_call]),
       current: info[:current_function],
       ancestors: Keyword.get(dict, :"$ancestors")
     ]}
  end

  @doc "Polls `fun` until it is truthy or `ms` pass: the value, or nil (see `Hermetic.Test.Helpers.eventually/2`)."
  def until(ms, fun), do: Hermetic.Test.Helpers.eventually(fun, ms) || nil
end

defmodule Hermetic.Test.Whole.Crashes do
  @moduledoc """
  A `:logger` handler for a long run: it keeps no log, only the crash
  reports in it (a process that terminated, a crash report), the first
  few in full and a count of the rest, so a soak's memory isn't its log.
  A crash whose reason is `:killed` is one a test caused, and is not
  kept.

      Crashes.attach(); ...; {count, first} = Crashes.detach()
  """

  @keep 20

  def attach do
    tab = :ets.new(:whole_crashes, [:public, :ordered_set])
    :ets.insert(tab, {:count, 0})
    {:ok, default} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)
    :ok = :logger.add_handler(:whole_crashes, __MODULE__, %{level: :error, config: %{tab: tab}})
    Process.put(:whole_crashes, {tab, default})
    :ok
  end

  def detach do
    {tab, default} = Process.delete(:whole_crashes)
    :ok = :logger.remove_handler(:whole_crashes)
    :ok = :logger.add_handler(:default, default.module, default)
    [{:count, count}] = :ets.lookup(tab, :count)
    first = for {{:text, _}, text} <- :ets.tab2list(tab), do: text
    :ets.delete(tab)
    {count, first}
  end

  # :logger calls this in the process that logged.
  def log(event, %{config: %{tab: tab}}) do
    text = event |> :logger_formatter.format(%{single_line: false}) |> IO.iodata_to_binary()

    if text =~ ~r/terminating|crash/i and
         not (text =~ ~r/\*\* \(stop\) killed|Reason: :killed|reason: :killed|reason: killed/) do
      n = :ets.update_counter(tab, :count, 1)
      if n <= @keep, do: :ets.insert(tab, {{:text, n}, text})
    end

    :ok
  catch
    _, _ -> :ok
  end
end
