defmodule Hermetic.Tight.Contract do
  use Hermetic.Contract, name: :tight

  hello([id: {:string, max: 16}], from: :client)

  call(:hang, [ms: {:integer, min: 0, max: 600_000}], from: :client, reply: [done: []])
  call(:quick, [], from: :client, reply: [done: []])
  cast(:blob, [data: {:binary, max: 1_000_000}], from: :client)
  call(:ask, [ms: {:integer, min: 0, max: 600_000}], from: :server, reply: [done: []])
  cast(:poke, [], from: :server)
end

defmodule Hermetic.Tight.Handlers do
  @moduledoc false

  # Tells the test where it runs, then takes `ms`. With `trap: true` in the
  # assigns it traps exits, so only a :kill stops it.
  def hang(ms, peer) do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    if pid = peer.assigns[:test], do: send(pid, {:hanging, self()})
    Process.sleep(ms)
    :done
  end

  def ask(ms, peer), do: hang(ms, peer)

  def quick, do: :done

  def poke(peer), do: if(pid = peer.assigns[:test], do: send(pid, :poked))

  def blob(_data, peer) do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    if pid = peer.assigns[:test], do: send(pid, {:blob, self()})
    Process.sleep(peer.assigns[:cast_ms] || 0)
  end
end

defmodule Hermetic.Tight.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Tight.Contract, role: :server
  call(:hang, Hermetic.Tight.Handlers, :hang, peer: true)
  call(:quick, Hermetic.Tight.Handlers, :quick)
  cast(:blob, Hermetic.Tight.Handlers, :blob, peer: true)
end

defmodule Hermetic.Tight.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Tight.Contract, role: :client
  call(:ask, Hermetic.Tight.Handlers, :ask, peer: true)
  cast(:poke, Hermetic.Tight.Handlers, :poke, peer: true)
end

defmodule Hermetic.TightTest do
  @moduledoc """
  The seams a review found between a connection and the processes that
  serve it: what is left running after a stop, how a listener shuts
  down, what an authenticated peer can make the other side hold, how
  many unproven connections a listener keeps, and the order a replaced
  connection is told in. Each test failed before its fix, for the reason
  its name gives.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Tight.{Contract, ServerRouter, ClientRouter}
  alias Hermetic.Test.Wire

  @moduletag :capture_log

  @fast [heartbeat_ms: 200, dead_after_ms: 5_000, backoff_ms: {10, 30}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp server(opts) do
    test = self()

    [
      contract: Contract,
      router: ServerRouter,
      transport: :tcp,
      anyone: true,
      port: 0,
      authenticate: fn h -> {:ok, h.id, %{test: test}} end
    ]
    |> Keyword.merge(@fast_listener)
    |> Keyword.merge(opts)
  end

  defp client(port, opts) do
    [
      contract: Contract,
      router: ClientRouter,
      transport: :tcp,
      anyone: true,
      host: "127.0.0.1",
      port: port,
      hello: %{id: "c"},
      assigns: %{test: self()}
    ]
    |> Keyword.merge(@fast)
    |> Keyword.merge(opts)
  end

  defp listen(opts \\ []) do
    {:ok, l} = Hermetic.listen(server(opts))
    {l, Hermetic.address(l)}
  end

  defp connect(port, opts \\ []) do
    {:ok, c} = Hermetic.connect(client(port, opts))
    assert eventually(fn -> up?(c) end), "never came up"
    c
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp hanging do
    receive do
      {:hanging, pid} -> pid
    after
      2_000 -> flunk("a handler didn't start")
    end
  end

  defp stop(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  # =====================================================================
  # 1. Nothing Hermetic started is left running
  # =====================================================================

  describe "zombies" do
    # Every process the scenario starts, directly or not, inherits this
    # test's group leader; one made just for it tells them from anything
    # else running in the BEAM.
    defp ours(gl, before) do
      for pid <- Process.list(),
          pid != self() and pid != gl and not MapSet.member?(before, pid),
          Process.info(pid, :group_leader) == {:group_leader, gl},
          do: pid
    end

    defp our_ports(gl, before) do
      for port <- Port.list(),
          not MapSet.member?(before, port),
          {:connected, owner} <- [Port.info(port, :connected)],
          owner == self() or Process.info(owner, :group_leader) == {:group_leader, gl},
          do: {port, Port.info(port, :name)}
    end

    defp our_sockets(before),
      do: for(s <- :socket.which_sockets(), not MapSet.member?(before, s), do: s)

    defp describe_procs(pids) do
      for pid <- pids do
        {pid, Process.info(pid, [:initial_call, :current_stacktrace, :dictionary])}
      end
    end

    defp scenario(:tcp, test) do
      {l, port} =
        listen(
          authenticate: fn
            %{id: "hang"} -> Process.sleep(:infinity)
            h -> {:ok, h.id, %{test: test, cast_ms: 5_000}}
          end,
          authenticate_timeout: :timer.hours(1),
          shutdown_grace_ms: 300
        )

      # Calls in flight, one of them waiting forever, on slow handlers.
      a = connect(port, hello: %{id: "a"})

      calls =
        for t <- [:infinity, 30_000],
            do: Task.async(fn -> Hermetic.call(a, {:hang, 60_000}, t) end)

      for _ <- calls, do: hanging()

      # Casts queued behind a slow one.
      for _ <- 1..5, do: :ok = Hermetic.cast(a, {:blob, :binary.copy("x", 10_000)})
      assert_receive {:blob, _inbox}, 2_000

      # A connection replaced by a newer one under the same id.
      r1 = connect(port, hello: %{id: "r"})
      r1_ref = Hermetic.watch(r1)
      assert_receive {:hermetic, ^r1_ref, :up}
      r2 = connect(port, hello: %{id: "r"})
      assert_receive {:hermetic, ^r1_ref, :replaced}, 2_000

      # A client mid-reconnect: what it dialed took the connection and
      # says nothing, so its handshake waits.
      {:ok, fake} =
        :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])

      {:ok, fake_port} = :inet.port(fake)

      {:ok, dialing} =
        Hermetic.connect(client(fake_port, hello: %{id: "m"}, connect_timeout: 60_000))

      {:ok, taken} = :gen_tcp.accept(fake, 2_000)

      # A client whose own authenticate never returns.
      {:ok, doubting} =
        Hermetic.connect(
          client(port,
            hello: %{id: "d"},
            authenticate: fn _ -> Process.sleep(:infinity) end,
            authenticate_timeout: :timer.hours(1)
          )
        )

      # Handshakes in progress: one that has said nothing, one whose
      # server-side authenticate never returns.
      raw = Wire.open(port)
      {:ok, stuck} = Hermetic.connect(client(port, hello: %{id: "hang"}, connect_timeout: 60_000))

      # A connection whose writer waits in a write: the other end shook
      # hands and never reads again.
      {:ok, deaf} =
        :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}, recbuf: 8_192])

      {:ok, deaf_port} = :inet.port(deaf)

      me = self()

      shaking =
        Task.async(fn ->
          {:ok, s} = :gen_tcp.accept(deaf)
          :ok = Wire.welcome(s)
          :ok = Wire.send_term(s, Wire.ready())
          # Held open by the test, after this task is gone.
          :ok = :gen_tcp.controlling_process(s, me)
          s
        end)

      writing = connect(deaf_port, hello: %{id: "w"}, socket: [sndbuf: 8_192])
      deaf_socket = Task.await(shaking)
      for _ <- 1..4, do: Hermetic.cast(writing, {:blob, :binary.copy("x", 900_000)})
      assert Hermetic.Test.Peers.info(writing).send_queue > 0

      Process.sleep(300)

      fn ->
        GenServer.stop(l)
        for c <- [a, r1, r2, dialing, doubting, stuck, writing], do: stop(c)
        for t <- calls, do: Task.await(t, 2_000)
        for s <- [raw, taken, fake, deaf_socket, deaf], do: :gen_tcp.close(s)
      end
    end

    defp scenario(:memory, test) do
      at = {:tight, make_ref()}
      opts = [transport: :memory, address: at]

      {:ok, l} =
        Hermetic.listen(
          server(
            opts ++
              [
                authenticate: fn
                  %{id: "hang"} -> Process.sleep(:infinity)
                  h -> {:ok, h.id, %{test: test, cast_ms: 5_000}}
                end,
                authenticate_timeout: :timer.hours(1),
                shutdown_grace_ms: 300
              ]
          )
        )

      mem = fn extra -> client(nil, opts ++ extra) |> Keyword.drop([:host, :port]) end

      {:ok, a} = Hermetic.connect(mem.(hello: %{id: "a"}))
      assert eventually(fn -> up?(a) end)

      calls =
        for t <- [:infinity, 30_000],
            do: Task.async(fn -> Hermetic.call(a, {:hang, 60_000}, t) end)

      for _ <- calls, do: hanging()
      for _ <- 1..5, do: :ok = Hermetic.cast(a, {:blob, "x"})
      assert_receive {:blob, _inbox}, 2_000

      {:ok, r1} = Hermetic.connect(mem.(hello: %{id: "r"}))
      assert eventually(fn -> up?(r1) end)
      r1_ref = Hermetic.watch(r1)
      assert_receive {:hermetic, ^r1_ref, :up}
      {:ok, r2} = Hermetic.connect(mem.(hello: %{id: "r"}))
      assert_receive {:hermetic, ^r1_ref, :replaced}, 2_000

      {:ok, stuck} = Hermetic.connect(mem.(hello: %{id: "hang"}, connect_timeout: 60_000))

      Process.sleep(300)

      fn ->
        GenServer.stop(l)
        for c <- [a, r1, r2, stuck], do: stop(c)
        for t <- calls, do: Task.await(t, 2_000)
      end
    end

    for kind <- [:tcp, :memory] do
      test "#{kind}: after the listener and its clients stop, nothing they started is left" do
        test = self()
        {:ok, gl} = StringIO.open("")
        old = Process.group_leader()
        before = MapSet.new(Process.list())
        ports = MapSet.new(Port.list())
        sockets = MapSet.new(:socket.which_sockets())
        Process.group_leader(self(), gl)

        stop_all =
          try do
            scenario(unquote(kind), test)
          after
            Process.group_leader(self(), old)
          end

        stop_all.()

        left = fn -> ours(gl, before) end
        settled = eventually(fn -> left.() == [] end, 100)
        StringIO.close(gl)

        assert settled,
               "left running: " <>
                 inspect(describe_procs(left.()), pretty: true, limit: :infinity)

        assert our_ports(gl, ports) == []
        assert our_sockets(sockets) == []
      end
    end
  end

  # =====================================================================
  # 2. The listener is a supervisor, and its shutdown waits
  # =====================================================================

  describe "listener shutdown" do
    test "a listener is a Supervisor of its registry, its peers and its acceptor, in that order" do
      {l, _port} = listen()

      assert [
               {_, registrar, :worker, _},
               {_, peers, :supervisor, _},
               {_, acceptor, :worker, _}
             ] = Enum.reverse(Supervisor.which_children(l))

      assert Enum.all?([registrar, peers, acceptor], &is_pid/1)
      GenServer.stop(l)
    end

    test "stopping it returns only once its peers and their handlers are gone" do
      {l, port} = listen(shutdown_grace_ms: 300)
      c = connect(port)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 60_000}, :infinity) end)
      handler = hanging()
      [{_, s}] = Hermetic.Test.Listening.peers(l)

      :ok = Supervisor.stop(l)

      refute Process.alive?(s), "the server peer outlived its listener's stop"
      refute Process.alive?(handler), "a handler outlived its listener's stop"
      assert {:error, :interrupted} = Task.await(caller)
      GenServer.stop(c)
    end

    test "the pid and the name callers hold keep working for port, peers, whereis and broadcast" do
      name = :"tight_#{System.unique_integer([:positive])}"
      {:ok, l} = Hermetic.listen(server(name: name))
      port = Hermetic.address(name)
      assert port == Hermetic.address(l)
      c = connect(port)

      assert [{"c", s}] = Hermetic.Test.Listening.peers(name)
      assert Hermetic.peers(l) == [{"c", s}]
      assert Hermetic.whereis(name, "c") == s
      assert Hermetic.whereis(l, "nobody") == nil
      assert {:ok, 1} = Hermetic.broadcast(name, :poke)
      assert_receive :poked, 1_000
      GenServer.stop(c)
      GenServer.stop(name)
      refute Process.alive?(l)
    end

    test "its child spec still holds no secret, and it starts under a supervisor" do
      secret = :crypto.strong_rand_bytes(32)
      opts = server(secret: secret)

      {:ok, sup} = Supervisor.start_link([{Hermetic.Listener, opts}], strategy: :one_for_one)
      [{_, l, :supervisor, _}] = Supervisor.which_children(sup)

      printed =
        inspect([:sys.get_status(sup), :sys.get_status(l), Supervisor.which_children(l)],
          limit: :infinity,
          printable_limit: :infinity
        )

      refute printed =~ secret
      refute IO.chardata_to_string(:io_lib.format(~c"~p", [:sys.get_status(l)])) =~ secret

      # The acceptor is a plain process, as ranch's are: it answers no :sys.
      for {id, child, _, _} <- Supervisor.which_children(l),
          id != Hermetic.Listener.Acceptor do
        refute inspect(:sys.get_status(child), limit: :infinity, printable_limit: :infinity) =~
                 secret
      end

      Supervisor.stop(sup)
    end
  end

  # =====================================================================
  # 3. Handlers, the inbox and the connector go with their peer
  # =====================================================================

  describe "a peer's own processes" do
    test "a peer killed outright mid-call takes its handlers and its inbox, even ones that trap exits" do
      test = self()

      {l, port} =
        listen(authenticate: fn h -> {:ok, h.id, %{test: test, trap: true, cast_ms: 60_000}} end)

      c = connect(port)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 60_000}, :infinity) end)
      handler = hanging()
      :ok = Hermetic.cast(c, {:blob, "x"})
      assert_receive {:blob, inbox}, 2_000
      [{_, s}] = Hermetic.Test.Listening.peers(l)

      Process.exit(s, :kill)

      assert eventually(fn -> not Process.alive?(handler) end), "a handler outlived its peer"
      assert eventually(fn -> not Process.alive?(inbox) end), "the inbox outlived its peer"
      assert {:error, :interrupted} = Task.await(caller)
      GenServer.stop(c)
      GenServer.stop(l)
    end

    test "a client killed outright mid-dial takes its connector" do
      {:ok, fake} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(fake)
      {:ok, c} = Hermetic.connect(client(port, connect_timeout: 60_000))
      Process.unlink(c)
      {:ok, s} = :gen_tcp.accept(fake, 2_000)
      connector = :sys.get_state(c).connector
      assert is_pid(connector)

      Process.exit(c, :kill)

      assert eventually(fn -> not Process.alive?(connector) end),
             "the connector outlived its peer"

      :gen_tcp.close(s)
      :gen_tcp.close(fake)
    end

    test "an orderly stop lets a call in flight finish and be answered, within shutdown_grace" do
      {l, port} = listen()
      c = connect(port)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 300}, 5_000) end)
      handler = hanging()
      [{_, s}] = Hermetic.Test.Listening.peers(l)

      :ok = GenServer.stop(s)

      refute Process.alive?(handler)
      assert {:ok, :done} = Task.await(caller)
      GenServer.stop(c)
      GenServer.stop(l)
    end

    test "past shutdown_grace a handler is killed, and the stop doesn't wait longer" do
      {l, port} = listen(shutdown_grace_ms: 100)
      c = connect(port)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 60_000}, 5_000) end)
      handler = hanging()
      [{_, s}] = Hermetic.Test.Listening.peers(l)

      {us, :ok} = :timer.tc(fn -> GenServer.stop(s) end)

      assert us < 1_000_000, "the stop took #{div(us, 1000)} ms"
      refute Process.alive?(handler)
      assert {:error, :interrupted} = Task.await(caller)
      GenServer.stop(c)
      GenServer.stop(l)
    end
  end

  # =====================================================================
  # 4. Casts are bounded in bytes too
  # =====================================================================

  describe "max_cast_bytes" do
    defp read_until_closed(s) do
      case Wire.recv_term(s, 2_000) do
        {:ok, term} ->
          if Wire.unasked?(term), do: read_until_closed(s), else: {:said, term}

        other ->
          other
      end
    end

    test "unhandled casts past max_cast_bytes close the connection as :overloaded" do
      test = self()

      {l, port} =
        listen(
          max_cast_bytes: 100_000,
          authenticate: fn h -> {:ok, h.id, %{test: test, cast_ms: 60_000}} end
        )

      ref = make_ref()

      :telemetry.attach(
        ref,
        [:hermetic, :connection, :down],
        fn _, _, meta, pid -> send(pid, {:down, meta.reason}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach(ref) end)

      {s, {:ready, nil}} = Wire.handshake(port, contract: Contract, hello: %{id: "w"})
      :ok = :inet.setopts(s, active: false)
      blob = :binary.copy("x", 40_000)

      for seq <- 1..3, do: :ok = Wire.send_term(s, {:cast, seq, {:blob, blob}})

      assert {:error, :closed} = read_until_closed(s)
      assert_receive {:down, :overloaded}, 1_000
      GenServer.stop(l)
    end

    test "under max_cast_bytes the same casts are taken" do
      test = self()

      {l, port} =
        listen(
          max_cast_bytes: 200_000,
          authenticate: fn h -> {:ok, h.id, %{test: test, cast_ms: 0}} end
        )

      {s, {:ready, nil}} = Wire.handshake(port, contract: Contract, hello: %{id: "w"})
      blob = :binary.copy("x", 40_000)

      for round <- 0..3 do
        for seq <- (round * 3 + 1)..(round * 3 + 3),
            do: :ok = Wire.send_term(s, {:cast, seq, {:blob, blob}})

        for _ <- 1..3, do: assert_receive({:blob, _}, 1_000)
      end

      assert {:ok, [{"w", _}]} = {:ok, Hermetic.peers(l)}
      :gen_tcp.close(s)
      GenServer.stop(l)
    end
  end

  # =====================================================================
  # 5. Handshakes have slots of their own, and a deadline
  # =====================================================================

  describe "handshakes" do
    test "idle sockets past max_handshakes are turned away, and don't keep a real client out" do
      {l, port} = listen(max_handshakes: 2, handshake_timeout: 1_000)
      a = connect(port, hello: %{id: "a"})

      idle = for _ <- 1..4, do: Wire.open(port)
      Process.sleep(300)

      closed =
        for s <- idle,
            :gen_tcp.recv(s, 0, 100) == {:error, :closed},
            do: s

      assert length(closed) == 2,
             "#{length(closed)} of 4 idle sockets were turned away, with 2 handshake slots"

      started = System.monotonic_time(:millisecond)
      {:ok, b} = Hermetic.connect(client(port, hello: %{id: "b"}))
      assert {:ok, :done} = Hermetic.call(a, :quick)

      assert eventually(fn -> up?(b) end, 150), "a real client was kept out"
      waited = System.monotonic_time(:millisecond) - started
      assert waited < 2_500, "a real client waited #{waited} ms"

      # The two that held slots were closed at the deadline.
      for s <- idle -- closed, do: assert({:error, :closed} = :gen_tcp.recv(s, 0, 1_000))

      assert {:ok, :done} = Hermetic.call(a, :quick)
      assert {:ok, :done} = Hermetic.call(b, :quick)
      for s <- idle, do: :gen_tcp.close(s)
      GenServer.stop(a)
      GenServer.stop(b)
      GenServer.stop(l)
    end

    test "a handshake that takes longer than handshake_timeout is closed, authenticate and all" do
      test = self()

      {l, port} =
        listen(
          handshake_timeout: 300,
          authenticate_timeout: :timer.hours(1),
          authenticate: fn h ->
            send(test, {:authenticating, self()})
            Process.sleep(:infinity)
            {:ok, h.id}
          end
        )

      {:ok, c} =
        Hermetic.connect(client(port, connect_timeout: 60_000, backoff_ms: {5_000, 5_000}))

      assert_receive {:authenticating, fun}, 2_000

      assert eventually(fn -> not Process.alive?(fun) end), "authenticate outlived the deadline"
      assert eventually(fn -> Hermetic.peers(l) == [] and not up?(c) end)
      GenServer.stop(c)
      GenServer.stop(l)
    end
  end

  # =====================================================================
  # 6. A caller that goes leaves no pending call behind
  # =====================================================================

  describe "pending calls" do
    test "a caller that dies while waiting forever is forgotten" do
      {l, port} = listen(shutdown_grace_ms: 0)
      c = connect(port)
      caller = spawn(fn -> Hermetic.call(c, {:hang, 60_000}, :infinity) end)
      _handler = hanging()
      assert Hermetic.Test.Peers.info(c).pending == 1

      Process.exit(caller, :kill)

      assert eventually(fn -> Hermetic.Test.Peers.info(c).pending == 0 end),
             "still pending: #{inspect(Hermetic.Test.Peers.info(c).pending)}"

      # The connection carries on.
      assert {:ok, :done} = Hermetic.call(c, :quick)
      GenServer.stop(c)
      GenServer.stop(l)
    end
  end

  # =====================================================================
  # 7. A replaced connection is told so before anything else ends it
  # =====================================================================

  describe "replaced" do
    # The listener tells the old peer `:replaced` and its reaper `:reap`.
    # Here the reaper's work reaches the old peer first, as it can when
    # the two messages race.
    test "the old peer sends the proven :replaced even when its reaper got there first" do
      secret = :crypto.strong_rand_bytes(32)
      {l, port} = listen(secret: secret)
      c = connect(port, secret: secret, hello: %{id: "x"})
      c_ref = Hermetic.watch(c)
      assert_receive {:hermetic, ^c_ref, :up}
      s = Hermetic.Test.Listening.whereis(l, "x")
      %{reaper: reaper, inbox: inbox} = :sys.get_state(s)

      :erlang.suspend_process(s)
      send(reaper, :reap)
      assert eventually(fn -> not Process.alive?(inbox) end)
      send(s, :replaced)
      :erlang.resume_process(s)

      assert_receive {:hermetic, ^c_ref, status}, 2_000
      assert status == :replaced, "the client heard #{inspect(status)}, not :replaced"
      GenServer.stop(c)
      GenServer.stop(l)
    end

    test "over and over, a client replaced under its id is told so, never just dropped" do
      {l, port} = listen()

      for i <- 1..30 do
        id = "x#{i}"
        old = connect(port, hello: %{id: id})
        old_ref = Hermetic.watch(old)
        assert_receive {:hermetic, ^old_ref, :up}
        new = connect(port, hello: %{id: id})
        assert_receive {:hermetic, ^old_ref, status}, 2_000
        assert status == :replaced, "round #{i}: the old client heard #{inspect(status)}"
        GenServer.stop(old)
        GenServer.stop(new)
      end

      GenServer.stop(l)
    end
  end

  test "no more than max_waiting calls wait at once: the next is told :busy, and nothing is sent" do
    {:ok, listener} =
      Hermetic.listen(
        contract: Hermetic.Test.Greeting,
        router: Hermetic.Test.GreetingRouter,
        transport: :tcp,
        anyone: true,
        port: 0,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      )

    {:ok, peer} =
      Hermetic.connect(
        contract: Hermetic.Test.Greeting,
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: Hermetic.address(listener),
        hello: %{id: "runner"},
        max_waiting: 2
      )

    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}, 2_000

    # Hold the peer still so three calls are in its mailbox together.
    :sys.suspend(peer)
    tasks = for _ <- 1..3, do: Task.async(fn -> Hermetic.call(peer, :me) end)
    Process.sleep(100)
    :sys.resume(peer)

    answers = Task.await_many(tasks)
    assert Enum.count(answers, &match?({:ok, _}, &1)) == 2
    assert Enum.count(answers, &(&1 == {:error, :busy})) == 1
    assert Hermetic.Test.Peers.info(peer).pending == 0
  end
end
