defmodule Hermetic.WholeTest do
  @moduledoc """
  The whole library at random: a real listener and client (and the
  clients that replace it), driven by a random sequence of commands from
  both ends, while the link is cut, stalled, blackholed and delayed, and
  peers, callers and the listener are killed, and the listener is slow to
  authenticate. After each command a small
  model is checked; at the end, every guarantee in docs/spec.md that can
  be seen from outside (Hermetic.Test.Whole.Ledger), and that nothing is
  left behind (L4).

  `WHOLE_RUNS=n` runs n sequences of each kind (default: a few seconds'
  worth). A failing sequence shrinks, and is printed as the commands it
  ran.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  # A long run (WHOLE_RUNS) takes as long as it takes.
  @moduletag timeout: :infinity

  import ExUnit.CaptureLog

  alias Hermetic.Test.Listening
  alias Hermetic.Test.Whole.{Client, Server}
  alias Hermetic.Test.Whole.{Ledger, Leaks, Proxy}

  @runs String.to_integer(System.get_env("WHOLE_RUNS", "25"))
  @length String.to_integer(System.get_env("WHOLE_LENGTH", "25"))

  @timing [
    heartbeat_ms: 50,
    dead_after_ms: 300,
    call_handler_timeout: 250,
    cast_handler_timeout: 300,
    shutdown_grace_ms: 200,
    max_calls: 4,
    max_casts: 3
  ]

  @id "c"

  # The BEAM's resolver starts the first time a host is looked up, and
  # stays: started here, it is not taken for something a sequence left.
  setup_all do
    :inet.gethostbyname(~c"127.0.0.1")
    :ok
  end

  # ---- the commands ----

  defp how do
    one_of([
      constant({:answer, 0}),
      tuple({constant(:slow), integer(10..150)}),
      constant({:raise, 0}),
      constant({:bad, 0}),
      constant({:hang, 10_000})
    ])
  end

  defp command(variant) do
    both = [
      {8,
       tuple(
         {constant(:call), member_of([:c2s, :s2c]), how(),
          member_of([100, 400, 1_500, :infinity])}
       )},
      {2, constant(:extra)},
      {1, constant(:invalid)},
      {6, tuple({constant(:cast), member_of([:c2s, :s2c]), member_of([0, 0, 0, 20, 500])})},
      {1, constant(:extra_cast)},
      {3, tuple({constant(:sync), member_of([:c2s, :s2c])})},
      {7, constant(:wait_up)},
      {2, constant(:await)},
      {1, constant(:kill_server_peer)},
      {1, constant(:kill_client)},
      {1, constant(:stop_client)},
      {2, constant(:kill_caller)},
      {1, constant(:restart_listener)},
      {1, constant(:kill_listener)},
      {1, constant(:replace)},
      {2, tuple({constant(:slow_authenticate), member_of([100, 600, 900, 1_200])})}
    ]

    proxy = [
      {2, constant(:cut)},
      {1, constant(:stall)},
      {1, constant(:blackhole)},
      {1, tuple({constant(:delay), member_of([5, 40])})},
      {3, constant(:release)}
    ]

    frequency(if variant == :tcp, do: both ++ proxy, else: both)
  end

  property "a connection in one BEAM (:memory) keeps every promise, whatever is done to it" do
    check all(
            cmds <- list_of(command(:memory), max_length: @length),
            partly_shared <- boolean(),
            max_runs: @runs
          ) do
      verify(:memory, cmds, partly_shared)
    end
  end

  property "a connection through a faulty TCP link keeps every promise, whatever is done to it" do
    check all(
            cmds <- list_of(command(:tcp), max_length: @length),
            partly_shared <- boolean(),
            max_runs: @runs
          ) do
      verify(:tcp, cmds, partly_shared)
    end
  end

  # A sequence a failure printed, run again as it is, WHOLE_RUNS times:
  #   WHOLE_REPLAY='[:kill_listener]' WHOLE_VARIANT=tcp mix test test/whole_test.exs
  if replay = System.get_env("WHOLE_REPLAY") do
    @replay replay
    test "replaying a sequence" do
      {cmds, _} = Code.eval_string(@replay)
      variant = String.to_existing_atom(System.get_env("WHOLE_VARIANT", "memory"))
      shared? = System.get_env("WHOLE_PARTLY_SHARED", "false") == "true"
      for _ <- 1..@runs, do: verify(variant, cmds, shared?)
    end
  end

  # One sequence: run it, then check everything. What a failure says is
  # the list of what went wrong, with the sequence that did it.
  defp verify(variant, cmds, partly_shared) do
    {{problems, leaks}, log} =
      with_log([level: :warning], fn -> run(variant, cmds, partly_shared) end)

    crashes = crashes(log)

    assert problems == [] and leaks == %{} and crashes == [],
           """
           #{variant}, partly shared: #{partly_shared}
           commands: #{inspect(cmds, limit: :infinity, printable_limit: :infinity)}

           broken guarantees:
           #{Enum.map_join(problems, "\n", &("  - " <> &1))}

           left behind: #{inspect(leaks, pretty: true, limit: :infinity)}

           crashes logged:
           #{Enum.join(crashes, "\n")}
           """
  end

  # A process that crashed for any reason but one this test caused (a
  # listener killed outright takes its children with it, :killed).
  defp crashes(log) do
    log
    |> String.split(~r/\n(?=\d\d:\d\d:\d\d\.\d+ \[)/)
    |> Enum.filter(&(&1 =~ ~r/terminating|crash/i))
    |> Enum.reject(&(&1 =~ ~r/\*\* \(stop\) killed|Reason: :killed|reason: :killed/))
  end

  # ---- running a sequence ----

  defp run(variant, cmds, partly_shared) do
    tab = :ets.new(:whole, [:duplicate_bag, :public])
    before = Leaks.snapshot()

    state = %{
      variant: variant,
      tab: tab,
      shared: not partly_shared,
      ledger: Ledger.new(),
      n: 0,
      listener: nil,
      where: nil,
      proxy: nil,
      mode: :pass,
      clients: [],
      gone: [],
      inflight: %{},
      watched: MapSet.new(),
      problems: []
    }

    try do
      state = start(state)
      state = Enum.reduce(cmds, state, &step/2)
      state = finish(state)
      leaks = Leaks.settle(before, 3_000)
      events = drain([])
      rows = :ets.tab2list(tab)

      stray =
        for {:whole_result, n, result, _} <- events,
            do: "call #{n} returned again: #{inspect(result)}"

      if System.get_env("WHOLE_STATS"), do: stats(state.ledger, events, rows)

      {Enum.reverse(state.problems) ++ stray ++ Ledger.violations(state.ledger, events, rows),
       leaks}
    after
      # Whatever a failure left running goes now, so the next sequence
      # (or a shrink) starts clean.
      for pid <- Process.delete(:whole_owned) || [], do: Process.exit(pid, :kill)
      :ets.delete(tab)
    end
  end

  defp own(pid), do: Process.put(:whole_owned, [pid | Process.get(:whole_owned, [])])

  # How a sequence went, in counts: to see that the commands reach the
  # handlers, and which outcomes a run actually explores.
  defp stats(ledger, events, rows) do
    calls =
      ledger.calls
      |> Map.values()
      |> Enum.frequencies_by(fn c ->
        case c.result do
          {:ok, _} -> :ok
          {:error, {:invalid, _}} -> :invalid
          {:error, r} -> r
          other -> other
        end
      end)

    casts = Enum.frequencies_by(ledger.casts, &inspect(&1.result))

    events =
      Enum.frequencies_by(events, fn
        {:hermetic, _, {:unacknowledged, _}} -> :unacknowledged
        {:hermetic, _, e} -> e
        {tag, _, _, _} -> tag
        other -> elem(other, 0)
      end)

    ran = Enum.count(rows, &match?({{:ran, _}, _}, &1))
    handled = Enum.count(rows, &match?({{:handled, _}, _, _}, &1))

    IO.puts(
      "calls #{inspect(calls)} casts #{inspect(casts)} events #{inspect(events)} ran #{ran} handled #{handled}"
    )
  end

  # The ledger counts by peer: what a watch says is filed under the pid
  # it watches, not under the watch's reference.
  defp watching(pid), do: Process.put({:watching, Hermetic.watch(pid)}, pid)

  defp drain(acc) do
    receive do
      {:hermetic, ref, event} -> drain([{:hermetic, Process.get({:watching, ref}), event} | acc])
      message -> drain([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp start(state) do
    state = listen(state)

    state =
      if state.variant == :tcp do
        {:ok, proxy} = Proxy.start_link(to: state.where)
        Process.unlink(proxy)
        own(proxy)
        %{state | proxy: proxy}
      else
        state
      end

    state = dial(state)
    Leaks.until(2_000, fn -> Hermetic.Test.Peers.info(client(state)).status == :up end)
    state
  end

  defp listen(state) do
    tab = state.tab

    where =
      case {state.variant, state.where} do
        {:memory, nil} -> [address: {:whole, make_ref()}]
        {:memory, at} -> [address: at]
        # A port of its own, the same for every listener this sequence
        # starts, as a deployment names its port: a listener started again
        # after one was killed asks for what its predecessor asked for.
        {:tcp, nil} -> [port: free_port()]
        {:tcp, port} -> [port: port]
      end

    opts =
      [
        transport: state.variant,
        protocol: "whole",
        handler: Server,
        anyone: true,
        handshake_timeout: 1_000,
        authenticate: fn hello ->
          slow_authenticate(tab)
          {:ok, hello.id, %{tab: tab}}
        end
      ] ++ where ++ @timing

    case Listening.start(opts) do
      {:ok, listener} ->
        own(listener)
        %{state | listener: listener, where: Hermetic.address(listener)}

      {:error, reason} ->
        problem(
          state,
          "the listener could not start again at #{inspect(state.where)}: #{inspect(reason)}; " <>
            "sockets in this BEAM on that port: #{inspect(holders(state.where))}"
        )
    end
  end

  # Sleeps as long as a {:slow_authenticate, ms} command said, once: an
  # authenticate that is slow, not a wait.
  defp slow_authenticate(tab) do
    case :ets.take(tab, :slow_authenticate) do
      [{:slow_authenticate, ms} | _] -> Process.sleep(ms)
      [] -> :ok
    end
  rescue
    # The sequence is over and its table gone.
    ArgumentError -> :ok
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp holders(port) when is_integer(port) do
    for p <- Port.list(),
        Port.info(p, :name) == {:name, ~c"tcp_inet"},
        {:ok, {_, ^port}} <- [:inet.sockname(p)],
        do: {p, :inet.peername(p), Port.info(p, :connected)}
  end

  defp holders(address) do
    for {pid, owner} <- Registry.lookup(Hermetic.Memory, address) do
      describe = fn p ->
        p && {p, Process.info(p, [:current_stacktrace, :message_queue_len, :status])}
      end

      listening =
        for {key, registrar, sup} <- Leaks.entries(Hermetic.Listening),
            match?({:memory, _, [address: ^address]}, key),
            do: {registrar, describe.(registrar), sup, Process.alive?(sup)}

      %{listen: describe.(pid), owner: describe.(owner), listening: listening}
    end
  end

  defp dial(state) do
    link =
      case state.variant do
        :memory -> [address: state.where]
        :tcp -> [host: "127.0.0.1", port: Proxy.port(state.proxy)]
      end

    opts =
      [
        transport: state.variant,
        protocol: "whole",
        handler: Client,
        anyone: true,
        hello: %{id: @id},
        assigns: %{tab: state.tab},
        backoff_ms: {5, 30},
        connect_timeout: 500
      ] ++ link ++ @timing

    {:ok, client} = Hermetic.connect(opts)
    Process.unlink(client)
    own(client)
    watching(client)
    %{state | clients: [client | state.clients], watched: MapSet.put(state.watched, client)}
  end

  defp client(state), do: hd(state.clients)
  defp server(state), do: Hermetic.whereis(state.listener, @id)

  defp problem(state, text), do: %{state | problems: [text | state.problems]}

  defp next(state), do: {state.n + 1, %{state | n: state.n + 1}}

  # ---- each command, then the model ----

  defp step(cmd, state) do
    state = command(cmd, state)
    model(state, cmd)
  end

  # Checked after each command: the listener holds at most one peer for
  # the id, and the newest client answers info/1 with a status it may
  # have.
  defp model(state, cmd) do
    peers = Hermetic.peers(state.listener)
    status = Hermetic.Test.Peers.info(client(state)).status

    state =
      if length(peers) > 1,
        do:
          problem(
            state,
            "after #{inspect(cmd)} the listener holds #{length(peers)} peers for one id"
          ),
        else: state

    if status in [:up, :down, :replaced, :unresponsive],
      do: state,
      else: problem(state, "after #{inspect(cmd)} the client's status is #{inspect(status)}")
  end

  defp command({:call, :c2s, {how, ms}, timeout}, state) do
    {n, state} = next(state)
    ask(state, client(state), n, {:ask, n, how, ms}, how, timeout, :c2s)
  end

  defp command({:call, :s2c, {how, ms}, timeout}, state) do
    case server(state) do
      nil ->
        state

      server ->
        {n, state} = next(state)
        ask(state, server, n, {:ask_back, n, how, ms}, how, timeout, :s2c)
    end
  end

  defp command(:extra, state) do
    {n, state} = next(state)

    # Said with a tag as well, no clause of the server's handler matches
    # it: sent, and answered :not_understood.
    if state.shared,
      do: ask(state, client(state), n, {:extra, n}, :answer, 400, :c2s),
      else: ask(state, client(state), n, {:extra, n, "t"}, :not_understood, 400, :c2s)
  end

  defp command(:invalid, state) do
    {n, state} = next(state)
    ask(state, client(state), n, {:ask, n, :nonsense, 0}, :not_understood, 400, :c2s)
  end

  defp command({:cast, :c2s, ms}, state), do: tell(state, client(state), :c2s, &{:note, &1, ms})

  defp command({:cast, :s2c, ms}, state) do
    case server(state) do
      nil -> state
      server -> tell(watch(state, server), server, :s2c, &{:tell, &1, ms})
    end
  end

  defp command(:extra_cast, state) do
    if state.shared,
      do: tell(state, client(state), :c2s, &{:extra_note, &1}),
      else: tell(state, client(state), :c2s, &{:extra_note, &1, "t"}, false)
  end

  defp command({:sync, dir}, state) do
    target = if dir == :c2s, do: client(state), else: server(state)

    if target do
      upto =
        Enum.find_value(state.ledger.casts, 0, fn c ->
          if c.sender == target and c.result == :ok, do: c.n
        end)

      if Hermetic.sync(target, 300) == :ok do
        handled =
          for [n] <- :ets.match(state.tab, {{:handled, :"$1"}, :_, :_}), into: MapSet.new(), do: n

        send(self(), {:whole_synced, target, upto, handled})
      end
    end

    state
  end

  defp command(:wait_up, state) do
    if state.mode == :pass,
      do: Leaks.until(1_000, fn -> Hermetic.Test.Peers.info(client(state)).status == :up end)

    state
  end

  defp command(:await, state), do: await(state)

  defp command(:kill_server_peer, state) do
    case server(state) do
      nil ->
        state

      pid ->
        Process.exit(pid, :kill)
        %{state | ledger: Ledger.killed(state.ledger, pid)}
    end
  end

  defp command(:kill_client, state) do
    [old | rest] = state.clients
    Process.exit(old, :kill)

    state = %{
      state
      | clients: rest,
        gone: [old | state.gone],
        ledger: Ledger.killed(state.ledger, old)
    }

    dial(state)
  end

  defp command(:stop_client, state) do
    [old | rest] = state.clients
    :ok = Hermetic.stop(old)
    dial(%{state | clients: rest, gone: [old | state.gone]})
  end

  defp command(:kill_caller, state) do
    case Enum.max_by(state.inflight, fn {n, _} -> n end, fn -> nil end) do
      nil ->
        state

      {n, %{pid: pid}} ->
        Process.exit(pid, :kill)
        put_in(state, [:ledger, :calls, n, :killed?], true)
    end
  end

  defp command(:restart_listener, state) do
    send(self(), {:whole_listener_restarted})
    :ok = Hermetic.stop(state.listener)
    listen(state)
  end

  defp command(:kill_listener, state) do
    send(self(), {:whole_listener_restarted})
    ref = Process.monitor(state.listener)
    Process.exit(state.listener, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end

    listen(state)
  end

  defp command(:replace, state), do: dial(state)

  # The next handshake's authenticate: takes `ms`, and the connection is
  # dropped so that there is a next one. Past the client's
  # connect_timeout (500) the client gives up on that dial and dials
  # again, while the first handshake goes on without it and ends later;
  # past the listener's handshake_timeout (1,000) the listener gives up
  # too. Neither may cost the client its place.
  defp command({:slow_authenticate, ms}, state) do
    :ets.insert(state.tab, {:slow_authenticate, ms})
    command(:kill_server_peer, state)
  end

  defp command(:cut, state) do
    Proxy.cut(state.proxy)
    state
  end

  defp command(mode, state) when mode in [:stall, :blackhole] do
    if state.mode == :blackhole and mode != :blackhole, do: Proxy.cut(state.proxy)
    Proxy.mode(state.proxy, mode)
    %{state | mode: mode}
  end

  defp command({:delay, ms}, state) do
    Proxy.delay(state.proxy, ms)
    state
  end

  # A blackhole swallowed frames: the connections it held are broken, as
  # a half-open link is, and go. Passing frames again on them would be a
  # connection that lost frames in the middle and went on, which TCP never
  # is (an :infinity call whose request was swallowed would wait forever).
  defp command(:release, state) do
    if state.mode == :blackhole, do: Proxy.cut(state.proxy)
    Proxy.mode(state.proxy, :pass)
    Proxy.delay(state.proxy, 0)
    %{state | mode: :pass}
  end

  defp watch(state, pid) do
    if MapSet.member?(state.watched, pid) do
      state
    else
      watching(pid)
      %{state | watched: MapSet.put(state.watched, pid)}
    end
  end

  # A call, from a process of its own, so others go on meanwhile.
  defp ask(state, peer, n, message, how, timeout, dir) do
    me = self()

    {pid, mref} =
      spawn_monitor(fn ->
        t0 = System.monotonic_time(:millisecond)
        result = Hermetic.call(peer, message, timeout)
        send(me, {:whole_result, n, result, System.monotonic_time(:millisecond) - t0})
      end)

    bound = if timeout == :infinity, do: 6_000, else: timeout + 2_500

    ledger =
      Ledger.call(state.ledger, n, %{
        message: message,
        how: how,
        timeout: timeout,
        dir: dir,
        peer: peer,
        killed?: false
      })

    inflight =
      Map.put(state.inflight, n, %{
        pid: pid,
        mref: mref,
        by: System.monotonic_time(:millisecond) + bound
      })

    %{state | ledger: ledger, inflight: inflight}
  end

  # `understood?` false: no clause of the other side's handler matches
  # it, so it is taken, dropped there and acknowledged.
  defp tell(state, peer, dir, shape, understood? \\ true) do
    {n, state} = next(state)
    result = Hermetic.cast(peer, shape.(n))
    info = %{dir: dir, sender: peer, result: result, understood?: understood?}
    %{state | ledger: Ledger.cast(state.ledger, n, info)}
  end

  # Every call made so far returns, or its caller was killed; one that
  # doesn't by its bound is left pending, and is a broken promise (C1).
  defp await(state) do
    Enum.reduce(Enum.sort(state.inflight), state, fn {n, %{pid: pid, mref: mref, by: by}},
                                                     state ->
      left = max(by - System.monotonic_time(:millisecond), 0)

      receive do
        {:whole_result, ^n, result, elapsed} ->
          Process.demonitor(mref, [:flush])
          %{state | ledger: Ledger.answered(state.ledger, n, result, elapsed)}

        {:DOWN, ^mref, :process, ^pid, _reason} ->
          state
      after
        left ->
          # What the caller waits on, for the failure to say.
          peer = state.ledger.calls[n].peer
          stack = Process.info(pid, :current_stacktrace)
          Process.demonitor(mref, [:flush])
          Process.exit(pid, :kill)

          problem(
            state,
            "call #{n} still waiting at its bound; its caller: #{inspect(stack)}; " <>
              "its peer: #{inspect(peer_insides(peer), limit: 60)}"
          )
      end
    end)
    |> Map.put(:inflight, %{})
  end

  # Faults off, calls returned; then the clients settle (one up, any
  # others replaced) and the one up answers; then everything stops.
  # Eventually one client is up, any others replaced, and a call on the
  # one up is answered. A call made as a link that already broke is being
  # noticed may be :interrupted (it may have run): that is a right answer,
  # checked as any other, and the next is asked.
  defp settle(state, live, deadline, tried) do
    statuses = Enum.map(live, &Hermetic.Test.Peers.info(&1).status)

    settled? =
      Enum.count(statuses, &(&1 == :up)) == 1 and Enum.all?(statuses, &(&1 in [:up, :replaced]))

    cond do
      System.monotonic_time(:millisecond) > deadline ->
        problem(
          state,
          "after the faults stopped, no client settled up and answering: " <>
            "#{inspect(Enum.zip(live, statuses))}, calls tried: #{inspect(Enum.reverse(tried))}" <>
            "\n    #{inspect(Enum.map(live, &insides/1), limit: :infinity)}" <>
            "\n    listener at #{inspect(Hermetic.address(state.listener))}: #{inspect(Hermetic.peers(state.listener))}"
        )

      settled? ->
        up = Enum.at(live, Enum.find_index(statuses, &(&1 == :up)))
        {n, state} = next(state)
        state = state |> ask(up, n, {:ask, n, :answer, 0}, :answer, 2_000, :c2s) |> await()

        case state.ledger.calls[n].result do
          {:ok, {:echo, ^n}} -> state
          other -> settle(state, live, deadline, [other | tried])
        end

      true ->
        # Polling until a client is up again, or the deadline.
        Process.sleep(5)
        settle(state, live, deadline, tried)
    end
  end

  defp peer_insides(pid) do
    st = :sys.get_state(pid, 1_000)
    Map.take(st, [:status, :role, :calls, :running, :lingering, :writer, :outbox])
  catch
    :exit, reason -> {:no_state, reason}
  end

  # What a client that won't settle is doing, for the failure to say.
  defp insides(pid) do
    st = :sys.get_state(pid, 1_000)
    helper = st.connector && Process.info(st.connector, [:current_stacktrace, :message_queue_len])

    %{
      status: st.status,
      attempt: st.attempt,
      connector: st.connector,
      connector_is: helper,
      transport: st.transport != nil,
      quiet_ms: System.monotonic_time(:millisecond) - st.last_heard,
      mailbox: Process.info(pid, :message_queue_len)
    }
  catch
    :exit, reason -> {:no_state, reason}
  end

  defp finish(state) do
    state = if state.proxy, do: command(:release, state), else: state
    state = await(state)

    live = state.clients
    state = settle(state, live, System.monotonic_time(:millisecond) + 3_000, [])

    for pid <- live, do: :ok = Hermetic.stop(pid)
    :ok = Hermetic.stop(state.listener)
    if state.proxy, do: GenServer.stop(state.proxy)
    state
  end
end
