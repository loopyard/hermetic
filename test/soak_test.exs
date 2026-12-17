defmodule Hermetic.SoakTest do
  @moduledoc """
  Many clients against one listener, through faulty links, for a while,
  under chaos; then the chaos stops, and everything must come back, hold
  no more than it did, and have kept every promise on the way.

  Excluded from `mix test`; run with

      mix test --only soak test/soak_test.exs
      SOAK_SECONDS=300 SOAK_CLIENTS=20 mix test --only soak test/soak_test.exs

  Each client has a worker that calls, casts and syncs in a loop, and
  watches its client; a driver does the same from the server's side, to
  whichever peers the listener has. A chaos process cuts, stalls,
  blackholes and delays the links, kills client peers, server peers and
  callers, kills and restarts the listener (under a Supervisor), and
  starts a second client under an id already connected. A sampler keeps
  memory, processes, ports, ETS tables and the peers' mailboxes.

  What every worker and the driver saw is checked at the end against the
  same rules as test/whole_test.exs (Hermetic.Test.Whole.Ledger).

  ## Memory: a plateau, held to one

  `:erlang.memory(:total)` rises through a run: by about 15 MB in the
  default 20 seconds, by 55 MB in 90. That was measured by kind
  (processes, binaries, ETS, atoms, code) and by process, and none of it
  is held by the library:

    * Most is the test's own: every worker and the driver keep a ledger
      of every call and cast, and the `:soak` table a row for every
      handler that ran.
    * The rest is the peers' heaps, sized for the work they were doing:
      about 120 KB each mid-run against 5 KB of state. They are garbage,
      not yet collected (a busy peer does not hibernate), and collected
      they are 14 KB each again.
    * Atoms and code grow a little, once, as the run first loads a module
      (an `Inspect` protocol, `:calendar` for a log line); never with
      what peers send.

  So the check is on what is held once collected: every process but the
  test's, every ETS table but the test's, and binaries, after the chaos
  and before it, within `@plateau`. Over 20 and 90 seconds the two came
  out within a few hundred kilobytes, either way.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.Whole.{Client, Server, Ledger, Leaks, Proxy, Crashes}

  @moduletag :soak
  @moduletag timeout: :infinity

  @seconds String.to_integer(System.get_env("SOAK_SECONDS", "20"))
  @clients String.to_integer(System.get_env("SOAK_CLIENTS", "20"))
  @proxies 4
  # How much more the library may hold, collected, after the chaos than
  # before it.
  @plateau 4 * 1_048_576

  @timing [
    heartbeat_ms: 50,
    dead_after_ms: 400,
    call_handler_timeout: 250,
    cast_handler_timeout: 300,
    shutdown_grace_ms: 200,
    max_calls: 4,
    max_casts: 3
  ]

  setup_all do
    # The BEAM's resolver starts on the first lookup and stays.
    :inet.gethostbyname(~c"127.0.0.1")
    :ok
  end

  test "clients under chaos come back, hold nothing more, and keep every promise" do
    seed = ExUnit.configuration()[:seed]
    Crashes.attach()

    {report, {crashed, crashes}} =
      try do
        report = soak(seed)
        {report, Crashes.detach()}
      rescue
        e ->
          Crashes.detach()
          reraise e, __STACKTRACE__
      end

    IO.puts("""

    soak: #{@seconds} s, #{@clients} clients, seed #{seed}
      chaos: #{inspect(report.chaos)}
      calls: #{inspect(report.calls)}
      casts: #{inspect(report.casts)}
      memory (bytes, total less the test's own): first third median #{report.memory.first}, last third median #{report.memory.last}, max #{report.memory.max}
      memory (bytes, :erlang.memory(:total)): first #{report.memory.raw_first}, last #{report.memory.raw_last}
      held by the library once collected (bytes): before chaos #{inspect(report.held.before)}, after settling #{inspect(report.held.after)}
      processes: before chaos #{report.steady.procs}, after settling #{report.settled.procs}; max during #{report.max.procs}
      ports: before chaos #{report.steady.ports}, after settling #{report.settled.ports}; max during #{report.max.ports}
      ETS tables: before chaos #{report.steady.ets}, after settling #{report.settled.ets}; max during #{report.max.ets}
      longest peer mailbox seen: #{report.max.queue}
      samples: #{report.samples}
    """)

    growth = report.memory.last - report.memory.first

    memory =
      if growth > div(report.memory.first, 4) + 16 * 1_048_576,
        do: [
          "memory grew from #{report.memory.first} to #{report.memory.last} bytes (median of the first third to the last)"
        ],
        else: []

    assert report.problems == [] and report.leaks == %{} and crashed == 0 and memory == [],
           """
           seed #{seed}
           broken guarantees (#{length(report.problems)}):
           #{(memory ++ report.problems) |> Enum.take(40) |> Enum.map_join("\n", &("  - " <> &1))}

           left behind: #{inspect(report.leaks, pretty: true, limit: 50)}

           crashes logged (#{crashed}):
           #{crashes |> Enum.take(10) |> Enum.join("\n")}
           """
  end

  # ---- the run ----

  defp soak(seed) do
    :rand.seed(:exsss, {seed, 0, 0})
    tab = :ets.new(:soak, [:duplicate_bag, :public, write_concurrency: true])
    shared = :ets.new(:soak_shared, [:set, :public, write_concurrency: true])
    before = Leaks.snapshot()

    port = free_port()
    listener_sup = start_listener(port, tab)
    listener = fn -> listener(listener_sup) end

    proxies =
      for i <- 1..@proxies do
        {:ok, proxy} = Proxy.start_link(to: port, id: {:proxy, i})
        proxy
      end

    me = self()

    workers =
      for slot <- 1..@clients do
        proxy = Enum.at(proxies, rem(slot, @proxies))
        spawn_link(fn -> worker_init(me, seed, slot, Proxy.port(proxy), tab, shared) end)
      end

    for _ <- workers, do: assert_receive({:worker_up, _slot}, 10_000)

    driver = spawn_link(fn -> driver_init(me, seed, listener, tab, shared) end)

    # Steady: every client up, before any chaos.
    steady = Leaks.until(10_000, fn -> settled_counts(workers, driver) end)
    assert steady, "the clients never all came up before the chaos"

    infra = [me, driver | workers]
    held_before = held(infra, [tab, shared])
    sampler = spawn_link(fn -> sampler([me | infra], [tab, shared], []) end)

    chaos =
      spawn_link(fn -> chaos_init(me, seed, proxies, listener_sup, listener, workers, shared) end)

    for w <- [driver | workers], do: send(w, :go)

    ref = Process.monitor(chaos)
    send(chaos, {:run_for, @seconds * 1_000})
    assert_receive {:chaos_done, chaos_counts}, @seconds * 1_000 + 30_000
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000

    for proxy <- proxies do
      Proxy.mode(proxy, :pass)
      Proxy.delay(proxy, 0)
    end

    # The chaos is over: each client settles (one of its id's up, any
    # other replaced) and answers a call; the load stops.
    for w <- [driver | workers], do: send(w, {:settle, self()})

    settles =
      for w <- [driver | workers] do
        receive do
          {:settled, ^w, result} -> result
        after
          30_000 -> {:error, "a worker did not settle within 30 s"}
        end
      end

    samples = stop_sampler(sampler)

    # Each worker lets go of clients that were replaced: then a client
    # and a server peer per id, as before the chaos.
    for w <- workers, do: send(w, {:trim, self()})
    for w <- workers, do: assert_receive({:trimmed, ^w}, 10_000)

    settled =
      Leaks.until(15_000, fn ->
        counts = counts(driver)
        if counts == steady, do: counts
      end) || counts(driver)

    held_after = held(infra, [tab, shared])

    memory_problems =
      if held_after.library > held_before.library + @plateau,
        do: [
          "after the chaos and settling, and a garbage collection, the library holds " <>
            "#{held_after.library} bytes, #{held_before.library} before the chaos: " <>
            "more than #{@plateau} more"
        ],
        else: []

    count_problems =
      for key <- [:procs, :ports, :ets], settled[key] != steady[key] do
        "after the chaos and settling, #{key} is #{settled[key]}, #{steady[key]} before it"
      end

    # Everything stops; then what each saw is checked.
    for w <- workers, do: send(w, {:finish, self()})

    worker_results =
      for w <- workers do
        receive do
          {:finished, ^w, result} -> result
        after
          30_000 -> flunk("a worker did not finish")
        end
      end

    :ok = Supervisor.stop(listener_sup)
    send(driver, {:finish, self()})
    driver_result = receive(do: ({:finished, ^driver, result} -> result))
    for proxy <- proxies, do: GenServer.stop(proxy)

    leaks = Leaks.settle(before, 15_000)
    results = [driver_result | worker_results]
    rows = :ets.tab2list(tab)
    killed = for {{:killed, pid}} <- :ets.tab2list(shared), do: pid

    ledger =
      Enum.reduce(results, %{Ledger.new() | killed: MapSet.new(killed)}, fn r, acc ->
        %{acc | calls: Map.merge(acc.calls, r.ledger.calls), casts: r.ledger.casts ++ acc.casts}
      end)

    events = Enum.flat_map(results, &Enum.reverse(&1.events))
    violations = Ledger.violations(ledger, events, rows)

    settle_problems = for {:error, text} <- settles, do: text
    worker_problems = Enum.flat_map(results, & &1.problems)

    :ets.delete(tab)
    :ets.delete(shared)

    %{
      problems:
        settle_problems ++ count_problems ++ memory_problems ++ worker_problems ++ violations,
      leaks: leaks,
      chaos: chaos_counts,
      calls: ledger.calls |> Map.values() |> Enum.frequencies_by(&outcome(&1.result)),
      casts: Enum.frequencies_by(ledger.casts, &outcome(&1.result)),
      memory: memory(samples),
      held: %{before: held_before, after: held_after},
      steady: steady,
      settled: settled,
      max: maxes(samples),
      samples: length(samples)
    }
  end

  defp outcome({:ok, _}), do: :ok
  defp outcome(:ok), do: :ok
  defp outcome({:error, {:invalid, _}}), do: :invalid
  defp outcome({:error, reason}), do: reason
  defp outcome(other), do: other

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # The listener, under a Supervisor that starts it again however often
  # the chaos kills it.
  defp start_listener(port, tab) do
    opts =
      [
        transport: :tcp,
        protocol: "whole",
        handler: Server,
        anyone: true,
        port: port,
        handshake_timeout: 1_000,
        authenticate: fn hello -> {:ok, hello.id, %{tab: tab}} end
      ] ++ @timing

    {:ok, sup} =
      Supervisor.start_link(
        [Supervisor.child_spec(Hermetic.Listener.child_spec(opts), id: :listener)],
        strategy: :one_for_one,
        max_restarts: 1_000_000,
        max_seconds: 1
      )

    sup
  end

  defp listener(sup) do
    case Supervisor.which_children(sup) do
      [{:listener, pid, _, _}] when is_pid(pid) -> pid
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  # Processes, ports and ETS tables now, once nothing is in flight. The
  # driver watches whichever server peers it happened to call, so the
  # watches it holds are its own bookkeeping, not the library's: they are
  # left out, or the count after the chaos depends on which peers it
  # picked.
  defp counts(driver),
    do: %{
      procs: length(Process.list()) - length(watches_of(driver)),
      ports: length(Port.list()),
      ets: length(:ets.all())
    }

  defp watches_of(watcher),
    do:
      Registry.select(Hermetic.Watchers, [{{:_, :"$1", :"$2"}, [{:==, :"$2", watcher}], [:"$1"]}])

  # What the library holds, once every process has collected its garbage:
  # the memory of every process but the test's own, of every ETS table
  # but the test's own, and of binaries off the heaps. Not
  # :erlang.memory(:total) less the test's own: the test's ledger grows by
  # tens of megabytes in a long run, and what the allocators keep of
  # freed memory moves by megabytes either way, which drowns what is
  # being measured. Atoms are counted for the report: nothing from a
  # peer may become one.
  defp held(infra, tables) do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    words = :erlang.system_info(:wordsize)

    processes =
      Enum.sum(
        for pid <- Process.list(),
            pid not in infra,
            {:memory, m} <- [Process.info(pid, :memory)],
            do: m
      )

    ets =
      Enum.sum(
        for t <- :ets.all(),
            t not in tables,
            w = :ets.info(t, :memory),
            is_integer(w),
            do: w * words
      )

    binary = :erlang.memory(:binary)

    %{
      library: processes + ets + binary,
      processes: processes,
      ets: ets,
      binary: binary,
      atoms: :erlang.system_info(:atom_count)
    }
  end

  defp own(infra, tables),
    do:
      Enum.sum(for pid <- infra, {:memory, m} <- [Process.info(pid, :memory)], do: m) +
        Enum.sum(for t <- tables, w = :ets.info(t, :memory), is_integer(w), do: w) *
          :erlang.system_info(:wordsize)

  # Every worker's client up and the driver idle: the counts then.
  defp settled_counts(workers, driver) do
    ups =
      for w <- workers do
        send(w, {:status, self()})

        receive do
          {:status, ^w, status} -> status
        after
          5_000 -> :unknown
        end
      end

    if Enum.all?(ups, &(&1 == :up)), do: counts(driver)
  end

  # ---- sampling ----

  defp sampler(infra, tables, samples) do
    receive do
      {:stop, from} -> send(from, {:samples, Enum.reverse(samples)})
    after
      250 -> sampler(infra, tables, [sample(infra, tables) | samples])
    end
  end

  defp stop_sampler(sampler) do
    send(sampler, {:stop, self()})
    receive(do: ({:samples, samples} -> samples))
  end

  # The test's own processes and tables grow with what they record; what
  # is left is the library's (and the BEAM's).
  defp sample(infra, tables) do
    total = :erlang.memory(:total)
    own = own(infra, tables)

    queue =
      Process.list()
      |> Enum.reject(&(&1 in infra))
      |> Enum.map(fn pid ->
        case Process.info(pid, [:message_queue_len, :dictionary]) do
          [message_queue_len: n, dictionary: d] ->
            if match?({Hermetic.Peer, _, _}, d[:"$initial_call"]), do: n, else: 0

          _ ->
            0
        end
      end)
      |> Enum.max(fn -> 0 end)

    %{
      raw: total,
      memory: total - own,
      procs: length(Process.list()),
      ports: length(Port.list()),
      ets: length(:ets.all()),
      queue: queue
    }
  end

  defp memory(samples) do
    third = max(div(length(samples), 3), 1)
    median = fn list -> list |> Enum.sort() |> Enum.at(div(length(list), 2)) end
    mem = Enum.map(samples, & &1.memory)

    %{
      first: median.(Enum.take(mem, third)),
      last: median.(Enum.take(mem, -third)),
      max: Enum.max(mem),
      raw_first: samples |> List.first() |> Map.fetch!(:raw),
      raw_last: samples |> List.last() |> Map.fetch!(:raw)
    }
  end

  defp maxes(samples),
    do:
      Map.new([:procs, :ports, :ets, :queue], fn k ->
        {k, samples |> Enum.map(& &1[k]) |> Enum.max()}
      end)

  # ---- a worker: one id's clients, and the load on them ----

  defp worker_init(test, seed, slot, port, tab, shared) do
    :rand.seed(:exsss, {seed, slot, 1})

    w = %{
      test: test,
      slot: slot,
      id: "c#{slot}",
      port: port,
      tab: tab,
      shared: shared,
      clients: [],
      ledger: Ledger.new(),
      events: [],
      problems: [],
      marks: %{},
      handed: %{},
      going: false
    }

    w = dial(w)
    Leaks.until(10_000, fn -> Hermetic.Test.Peers.info(hd(w.clients)).status == :up end)
    send(test, {:worker_up, slot})
    worker_wait(w)
  end

  # Before the chaos: answer status, wait for :go.
  defp worker_wait(w) do
    receive do
      {:status, from} ->
        send(from, {:status, self(), Hermetic.Test.Peers.info(hd(w.clients)).status})
        worker_wait(w)

      :go ->
        worker(w)
    end
  end

  defp dial(w) do
    opts =
      [
        transport: :tcp,
        protocol: "whole",
        handler: Client,
        anyone: true,
        host: "127.0.0.1",
        port: w.port,
        hello: %{id: w.id},
        assigns: %{tab: w.tab},
        backoff_ms: {5, 50},
        connect_timeout: 500
      ] ++ @timing

    {:ok, client} = Hermetic.connect(opts)
    Process.unlink(client)
    watching(client)
    :ets.insert(w.shared, {{:client, client}, w.slot})
    %{w | clients: [client | w.clients]}
  end

  defp worker(w) do
    w = collect(w)

    # Killed by the chaos: a new client takes its place.
    w = if Process.alive?(hd(w.clients)), do: w, else: dial(w)

    receive do
      :replace ->
        worker(dial(w))

      {:settle, from} ->
        result = settle(w, System.monotonic_time(:millisecond) + 20_000, [])
        send(from, {:settled, self(), elem(result, 0)})
        worker_idle(elem(result, 1))
    after
      # Load, at a pace: a handful of things a second per worker would
      # leave the chaos nothing to hit; none at all, only the scheduler.
      4 + :rand.uniform(20) ->
        worker(work(w))
    end
  end

  # After settling: no load. Answers trim and finish.
  defp worker_idle(w) do
    receive do
      {:trim, from} ->
        [current | old] = w.clients
        for pid <- old, do: Hermetic.stop(pid)
        send(from, {:trimmed, self()})
        worker_idle(%{w | clients: [current | old]})

      {:status, from} ->
        send(from, {:status, self(), Hermetic.Test.Peers.info(hd(w.clients)).status})
        worker_idle(w)

      {:finish, from} ->
        for pid <- w.clients, do: Hermetic.stop(pid)
        w = collect(w)
        send(from, {:finished, self(), Map.take(w, [:ledger, :events, :problems])})

      :replace ->
        worker_idle(w)
    end
  end

  # What the clients said, in the order they said it, and the marks put
  # among it when a sync said :ok.
  # The ledger counts by peer: what a watch says is filed under the pid
  # it watches, not under the watch's reference.
  defp watching(pid), do: Process.put({:watching, Hermetic.watch(pid)}, pid)

  defp collect(w) do
    receive do
      {:hermetic, ref, {:unacknowledged, list} = what} ->
        pid = Process.get({:watching, ref})
        ns = MapSet.new(list, &elem(&1, 1))
        handed = Map.update(w.handed, pid, ns, &MapSet.union(&1, ns))
        collect(%{w | events: [{:hermetic, pid, what} | w.events], handed: handed})

      {:whole_listener_restarted} = restarted ->
        collect(%{w | events: [restarted | w.events]})

      {:hermetic, ref, what} ->
        collect(%{w | events: [{:hermetic, Process.get({:watching, ref}), what} | w.events]})
    after
      0 -> w
    end
  end

  defp work(w) do
    client = hd(w.clients)

    case :rand.uniform(20) do
      n when n <= 9 -> calls(w, client, :rand.uniform(3), :c2s)
      n when n <= 16 -> cast(w, client, &{:note, &1, cast_ms()}, :c2s)
      n when n <= 18 -> sync(w, client)
      19 -> calls(w, client, 1, :invalid)
      20 -> calls(w, client, 1, :extra)
    end
  end

  defp cast_ms do
    case :rand.uniform(50) do
      1 -> 500
      n when n <= 5 -> 20
      _ -> 0
    end
  end

  defp how do
    case :rand.uniform(10) do
      n when n <= 5 -> {:answer, 0}
      n when n <= 7 -> {:slow, 10 + :rand.uniform(140)}
      8 -> {:raise, 0}
      9 -> {:bad, 0}
      10 -> {:hang, 10_000}
    end
  end

  defp timeout, do: Enum.random([100, 400, 400, 1_500, 1_500, :infinity])

  # Up to three calls at once, from processes of their own; the chaos may
  # kill any of them.
  defp calls(w, peer, k, kind) do
    me = self()

    started =
      for _ <- 1..k do
        n = System.unique_integer([:positive, :monotonic])

        {how, ms} =
          case kind do
            kind when kind in [:c2s, :s2c] -> how()
            # No clause of the server's handler matches it.
            :invalid -> {:not_understood, 0}
            :extra -> {:answer, 0}
          end

        timeout = if kind in [:c2s, :s2c], do: timeout(), else: 400

        message =
          case kind do
            :c2s -> {:ask, n, how, ms}
            :s2c -> {:ask_back, n, how, ms}
            :invalid -> {:ask, n, :nonsense, 0}
            :extra -> {:extra, n}
          end

        {pid, mref} =
          spawn_monitor(fn ->
            t0 = System.monotonic_time(:millisecond)
            result = Hermetic.call(peer, message, timeout)
            send(me, {:soak_result, n, result, System.monotonic_time(:millisecond) - t0})
          end)

        :ets.insert(w.shared, {{:caller, pid}})
        bound = if timeout == :infinity, do: 8_000, else: timeout + 3_000

        {n, pid, mref, System.monotonic_time(:millisecond) + bound,
         %{
           message: message,
           how: how,
           timeout: timeout,
           dir: if(kind == :s2c, do: :s2c, else: :c2s),
           peer: peer,
           killed?: false
         }}
      end

    Enum.reduce(started, w, fn {n, pid, mref, by, info}, w ->
      ledger = Ledger.call(w.ledger, n, info)
      left = max(by - System.monotonic_time(:millisecond), 0)

      ledger =
        receive do
          {:soak_result, ^n, result, elapsed} ->
            Process.demonitor(mref, [:flush])
            Ledger.answered(ledger, n, result, elapsed)

          {:DOWN, ^mref, :process, ^pid, reason} ->
            # Only the chaos kills callers.
            put_in(ledger, [:calls, n, :killed?], reason == :killed)
        after
          left ->
            Process.demonitor(mref, [:flush])
            Process.exit(pid, :kill)
            ledger
        end

      :ets.delete(w.shared, {:caller, pid})
      %{w | ledger: ledger}
    end)
  end

  defp cast(w, peer, shape, dir) do
    n = System.unique_integer([:positive, :monotonic])
    result = Hermetic.cast(peer, shape.(n))
    %{w | ledger: Ledger.cast(w.ledger, n, %{dir: dir, sender: peer, result: result})}
  end

  # A sync that says :ok: every cast sent before it on this connection
  # was handled by now, or handed back already (from an earlier one).
  # Checked here, at once; and marked among the events, so that none of
  # them is handed back later.
  defp sync(w, peer) do
    upto =
      Enum.find_value(w.ledger.casts, 0, fn c ->
        if c.sender == peer and c.result == :ok, do: c.n
      end)

    since = Map.get(w.marks, peer, 0)

    case Hermetic.sync(peer, 300) do
      :ok ->
        w = collect(w)
        back = Map.get(w.handed, peer, MapSet.new())

        missing =
          for c <- Enum.take_while(w.ledger.casts, &(&1.n > since)),
              c.n <= upto,
              c.sender == peer,
              c.result == :ok,
              not MapSet.member?(back, c.n),
              not :ets.member(w.tab, {:handled, c.n}),
              do: c.n

        w = %{w | events: [{:whole_synced, peer, upto, :checked} | w.events]}
        w = %{w | marks: Map.put(w.marks, peer, max(upto, since))}

        if missing == [],
          do: w,
          else: %{
            w
            | problems: [
                "sync/2 on #{inspect(peer)} said :ok, but casts #{inspect(Enum.reverse(missing))} sent before it were neither handled nor handed back"
                | w.problems
              ]
          }

      _ ->
        w
    end
  end

  # One of this id's clients up, any others replaced, and a call on it
  # answered; a call made as a broken link is noticed may be
  # :interrupted, which is checked as any other answer, and then another
  # is asked.
  defp settle(w, deadline, tried) do
    w = collect(w)
    # A client of its id that can still come up: one running and not
    # replaced. The newest can be replaced and the last of the others
    # killed (an older run, down when the newest came in and so never
    # retired, takes the id back, and is then killed): then none can.
    can? = fn c -> Process.alive?(c) and Hermetic.Test.Peers.info(c).status != :replaced end
    w = if Enum.any?(w.clients, can?), do: w, else: dial(w)
    live = Enum.filter(w.clients, &Process.alive?/1)
    statuses = Enum.map(live, &Hermetic.Test.Peers.info(&1).status)
    up = Enum.count(statuses, &(&1 == :up))

    cond do
      System.monotonic_time(:millisecond) > deadline ->
        {{:error,
          "#{w.id} did not settle with one client up and answering: #{inspect(Enum.zip(live, statuses))}, tried #{inspect(Enum.reverse(tried))}"},
         w}

      up == 1 and Enum.all?(statuses, &(&1 in [:up, :replaced])) ->
        client = Enum.at(live, Enum.find_index(statuses, &(&1 == :up)))
        n = System.unique_integer([:positive, :monotonic])
        w = calls_one(w, client, n)

        case w.ledger.calls[n].result do
          {:ok, _} ->
            # The one up is the one the worker keeps; the rest it lets go
            # of when asked to trim.
            {:ok, %{w | clients: [client | List.delete(w.clients, client)]}}

          other ->
            settle(w, deadline, [other | tried])
        end

      true ->
        receive do
        after
          10 -> settle(w, deadline, tried)
        end
    end
  end

  defp calls_one(w, client, n) do
    t0 = System.monotonic_time(:millisecond)
    result = Hermetic.call(client, {:ask, n, :answer, 0}, 2_000)
    elapsed = System.monotonic_time(:millisecond) - t0

    ledger =
      w.ledger
      |> Ledger.call(n, %{
        message: {:ask, n, :answer, 0},
        how: :answer,
        timeout: 2_000,
        dir: :c2s,
        peer: client,
        killed?: false
      })
      |> Ledger.answered(n, result, elapsed)

    %{w | ledger: ledger}
  end

  # ---- the driver: the server's side ----

  defp driver_init(test, seed, listener, tab, shared) do
    :rand.seed(:exsss, {seed, 0, 2})

    d = %{
      test: test,
      listener: listener,
      tab: tab,
      shared: shared,
      watched: MapSet.new(),
      ledger: Ledger.new(),
      events: [],
      problems: [],
      marks: %{},
      handed: %{}
    }

    receive do
      :go -> driver(d)
    end
  end

  defp driver(d) do
    d = collect(d)

    receive do
      {:settle, from} ->
        send(from, {:settled, self(), :ok})
        driver_idle(d)
    after
      :rand.uniform(5) ->
        case d.listener.() && Hermetic.peers(d.listener.()) do
          [_ | _] = peers ->
            {_id, peer} = Enum.random(peers)
            d = watch(d, peer)

            d =
              case :rand.uniform(10) do
                n when n <= 4 -> calls(d, peer, :rand.uniform(2), :s2c)
                n when n <= 8 -> cast(d, peer, &{:tell, &1, cast_ms()}, :s2c)
                _ -> sync(d, peer)
              end

            driver(d)

          _ ->
            driver(d)
        end
    end
  end

  defp driver_idle(d) do
    receive do
      {:finish, from} ->
        d = collect(d)
        send(from, {:finished, self(), Map.take(d, [:ledger, :events, :problems])})
    end
  end

  defp watch(d, peer) do
    if MapSet.member?(d.watched, peer) do
      d
    else
      watching(peer)
      %{d | watched: MapSet.put(d.watched, peer)}
    end
  end

  # ---- chaos ----

  defp chaos_init(test, seed, proxies, sup, listener, workers, shared) do
    :rand.seed(:exsss, {seed, 0, 3})

    receive do
      {:run_for, ms} ->
        c = %{
          test: test,
          proxies: proxies,
          sup: sup,
          listener: listener,
          workers: workers,
          shared: shared,
          until: System.monotonic_time(:millisecond) + ms,
          blackholed: [],
          counts: %{}
        }

        chaos(c)
    end
  end

  defp chaos(c) do
    if System.monotonic_time(:millisecond) > c.until do
      # Faults still set go back to normal before the chaos says it's done.
      for proxy <- c.proxies do
        if proxy in c.blackholed, do: Proxy.cut(proxy)
        Proxy.mode(proxy, :pass)
        Proxy.delay(proxy, 0)
      end

      send(c.test, {:chaos_done, c.counts})
    else
      receive do
        {:release, proxy} ->
          c = unhole(c, proxy)
          Proxy.mode(proxy, :pass)
          chaos(c)

        {:unblackhole, proxy} ->
          c = unhole(c, proxy)
          Proxy.mode(proxy, :pass)
          chaos(c)

        {:undelay, proxy} ->
          Proxy.delay(proxy, 0)
          chaos(c)
      after
        20 + :rand.uniform(180) -> chaos(strike(c))
      end
    end
  end

  defp strike(c) do
    proxy = Enum.random(c.proxies)

    what =
      case :rand.uniform(24) do
        n when n <= 4 ->
          Proxy.cut(proxy)
          :cut

        n when n <= 6 ->
          Proxy.mode(proxy, :stall)
          Process.send_after(self(), {:release, proxy}, 50 + :rand.uniform(600))
          {:stall, proxy}

        n when n <= 7 ->
          Proxy.mode(proxy, :blackhole)
          Process.send_after(self(), {:unblackhole, proxy}, 100 + :rand.uniform(800))
          {:blackhole, proxy}

        n when n <= 9 ->
          Proxy.delay(proxy, Enum.random([5, 20, 60]))
          Process.send_after(self(), {:undelay, proxy}, 200 + :rand.uniform(1_000))
          :delay

        n when n <= 12 ->
          kill_one(c, Enum.flat_map(peers(c), fn {_, pid} -> [pid] end), true) &&
            :kill_server_peer

        n when n <= 14 ->
          clients =
            for {{:client, pid}, _} <- :ets.tab2list(c.shared), Process.alive?(pid), do: pid

          kill_one(c, clients, true) && :kill_client

        n when n <= 18 ->
          callers = for {{:caller, pid}} <- :ets.tab2list(c.shared), do: pid
          kill_one(c, callers, false) && :kill_caller

        19 ->
          restarting(c)
          if pid = c.listener.(), do: Process.exit(pid, :kill)
          :kill_listener

        20 ->
          restarting(c)
          Supervisor.terminate_child(c.sup, :listener)
          Supervisor.restart_child(c.sup, :listener)
          :restart_listener

        _ ->
          send(Enum.random(c.workers), :replace)
          :replace
      end

    {what, c} =
      case what do
        {:blackhole, proxy} -> {:blackhole, %{c | blackholed: [proxy | c.blackholed]}}
        {:stall, proxy} -> {:stall, unhole(c, proxy)}
        what -> {what, c}
      end

    %{c | counts: Map.update(c.counts, what || :missed, 1, &(&1 + 1))}
  end

  # A listener started again forgets the runs it replaced (F6), so a
  # client told :replaced may come back before the newer one says
  # :down: each worker is told first, among what its clients say, as
  # whole_test tells itself.
  defp restarting(c), do: for(w <- c.workers, do: send(w, {:whole_listener_restarted}))

  # A blackhole's connections are broken, as a half-open link's are: once
  # it ends (whatever mode follows) they go, rather than carry frames
  # again with some lost in the middle, which TCP never does.
  defp unhole(c, proxy) do
    if proxy in c.blackholed do
      Proxy.cut(proxy)
      %{c | blackholed: List.delete(c.blackholed, proxy)}
    else
      c
    end
  end

  defp peers(c) do
    case c.listener.() do
      nil -> []
      pid -> Hermetic.peers(pid)
    end
  end

  # A peer killed outright can't hand back its casts (F2): it is noted,
  # and its casts are not counted as lost.
  defp kill_one(_c, [], _peer?), do: false

  defp kill_one(c, pids, peer?) do
    pid = Enum.random(pids)
    if peer?, do: :ets.insert(c.shared, {{:killed, pid}})
    Process.exit(pid, :kill)
    true
  end
end
