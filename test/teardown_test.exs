defmodule Hermetic.TeardownTest.ServerHandler do
  @moduledoc false
  # The listener's side of the protocol "teardown".
  @behaviour Hermetic.Handler

  # Tells the test where it runs, then takes `ms`.
  @impl true
  def handle_call({:hang, ms}, peer) when is_integer(ms) and ms in 0..600_000 do
    if pid = peer.assigns[:test], do: send(pid, {:hanging, self()})
    # A handler still at work when everything around it stops.
    Process.sleep(ms)
    :done
  end

  def handle_call(:quick, _peer), do: :done

  @impl true
  def handle_cast({:blob, data}, peer) when is_binary(data) and byte_size(data) <= 1_000_000 do
    if pid = peer.assigns[:test], do: send(pid, {:blob, self()})
    # A slow cast, so the ones after it wait in the inbox.
    Process.sleep(peer.assigns[:cast_ms] || 0)
  end
end

defmodule Hermetic.TeardownTest.ClientHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.TeardownTest do
  @moduledoc """
  Nothing outlives its owner. A peer's supervisor, inbox, connector and
  handlers go with the peer, however it ends; a listener and its clients
  stopped leave no process, port or socket; and a thousand connections
  made and ended, cleanly or killed, mid-handshake or up, leave no
  process, registration or atom behind.
  """
  # Counts every process, port and atom in the BEAM: nothing else may run.
  use ExUnit.Case, async: false

  import Hermetic.Test.Helpers

  alias Hermetic.TeardownTest.{ServerHandler, ClientHandler}
  alias Hermetic.Test.{Listening, Wire}

  @moduletag :capture_log

  @fast [heartbeat_ms: 200, dead_after_ms: 5_000, backoff_ms: {10, 30}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp server(opts) do
    test = self()

    [
      protocol: "teardown",
      handler: ServerHandler,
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
      protocol: "teardown",
      handler: ClientHandler,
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

  # A client of the in-BEAM listener at `at`.
  defp memory_client(at, opts),
    do: client(nil, [transport: :memory, address: at] ++ opts) |> Keyword.drop([:host, :port])

  defp listen(opts \\ []) do
    {:ok, l} = Hermetic.listen(server(opts))
    {l, Hermetic.address(l)}
  end

  defp connect(port, opts \\ []) do
    {:ok, c} = Hermetic.connect(client(port, opts))
    assert eventually(fn -> up?(c) end, 2_000), "never came up"
    c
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

  describe "a peer's own processes" do
    test "a peer whose supervisor dies stops" do
      {_l, port} = listen()
      c = connect(port)
      Process.unlink(c)
      ref = Process.monitor(c)
      # A peer's supervisor is its own process, which no public function
      # names: read from its state.
      Process.exit(:sys.get_state(c).supervisor, :kill)
      assert_receive {:DOWN, ^ref, :process, ^c, _}, 1_000
    end

    test "stopping a peer normally does not leak its inbox process" do
      {_l, port} = listen()
      client = connect(port)
      # A peer's inbox is its own process, which no public function names:
      # read from its state.
      inbox = :sys.get_state(client).inbox
      assert Process.alive?(inbox)

      GenServer.stop(client, :normal)
      assert eventually(fn -> not Process.alive?(inbox) end, 100)
    end

    test "a client killed outright mid-dial takes its connector" do
      {:ok, fake} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(fake)
      {:ok, c} = Hermetic.connect(client(port, connect_timeout: 60_000))
      Process.unlink(c)
      {:ok, s} = :gen_tcp.accept(fake, 2_000)
      # The process that dials for a client is its own, which no public
      # function names: read from its state.
      connector = :sys.get_state(c).connector
      assert is_pid(connector)

      Process.exit(c, :kill)

      assert eventually(fn -> not Process.alive?(connector) end, 2_000),
             "the connector outlived its peer"

      :gen_tcp.close(s)
      :gen_tcp.close(fake)
    end

    test "goes with its peer, however the peer ends: none left behind" do
      at = {:teardown, make_ref()}
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      before = length(Process.list())

      for i <- 1..60 do
        {:ok, c} = Hermetic.Peer.start_link(memory_client(at, hello: %{id: "r#{i}"}))

        assert eventually(fn -> up?(c) end, 2_000)
        # Its server peer is the listener's once it has read the client's :here.
        s = Listening.whereis(listener, "r#{i}")
        # A peer's supervisor is its own process, which no public function
        # names: read from its state.
        reaper = :sys.get_state(s).supervisor
        client_reaper = :sys.get_state(c).supervisor

        Process.unlink(c)

        case rem(i, 3) do
          0 -> Process.exit(s, :kill)
          1 -> GenServer.stop(c)
          2 -> Process.exit(c, :kill)
        end

        assert eventually(fn -> not Process.alive?(reaper) end, 2_000),
               "a server peer's supervisor outlived its peer"

        if Process.alive?(c), do: GenServer.stop(c)

        assert eventually(fn -> not Process.alive?(client_reaper) end, 2_000),
               "a client's supervisor lived on"
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end, 2_000)
      assert eventually(fn -> length(Process.list()) <= before + 2 end, 2_000)
    end
  end

  describe "a listener and its clients stopped" do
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

    defp handshakes(l, n),
      do: eventually(fn -> match?({:ok, %{handshakes: ^n}}, Hermetic.listener_info(l)) end)

    defp scenario(:tcp, test) do
      {l, port} =
        listen(
          authenticate: fn
            # An authenticate that never returns.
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

      # The three handshakes in progress: raw, doubting's and stuck's.
      assert handshakes(l, 3)

      fn ->
        GenServer.stop(l)
        for c <- [a, r1, r2, dialing, doubting, stuck, writing], do: stop(c)
        for t <- calls, do: Task.await(t, 2_000)
        for s <- [raw, taken, fake, deaf_socket, deaf], do: :gen_tcp.close(s)
      end
    end

    defp scenario(:memory, test) do
      at = {:teardown, make_ref()}
      opts = [transport: :memory, address: at]

      {:ok, l} =
        Hermetic.listen(
          server(
            opts ++
              [
                authenticate: fn
                  # An authenticate that never returns.
                  %{id: "hang"} -> Process.sleep(:infinity)
                  h -> {:ok, h.id, %{test: test, cast_ms: 5_000}}
                end,
                authenticate_timeout: :timer.hours(1),
                shutdown_grace_ms: 300
              ]
          )
        )

      {:ok, a} = Hermetic.connect(memory_client(at, hello: %{id: "a"}))
      assert eventually(fn -> up?(a) end, 2_000)

      calls =
        for t <- [:infinity, 30_000],
            do: Task.async(fn -> Hermetic.call(a, {:hang, 60_000}, t) end)

      for _ <- calls, do: hanging()
      for _ <- 1..5, do: :ok = Hermetic.cast(a, {:blob, "x"})
      assert_receive {:blob, _inbox}, 2_000

      {:ok, r1} = Hermetic.connect(memory_client(at, hello: %{id: "r"}))
      assert eventually(fn -> up?(r1) end, 2_000)
      r1_ref = Hermetic.watch(r1)
      assert_receive {:hermetic, ^r1_ref, :up}
      {:ok, r2} = Hermetic.connect(memory_client(at, hello: %{id: "r"}))
      assert_receive {:hermetic, ^r1_ref, :replaced}, 2_000

      {:ok, stuck} =
        Hermetic.connect(memory_client(at, hello: %{id: "hang"}, connect_timeout: 60_000))

      # stuck's handshake in progress.
      assert handshakes(l, 1)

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
        settled = eventually(fn -> left.() == [] end, 2_000)
        StringIO.close(gl)

        assert settled,
               "left running: " <>
                 inspect(describe_procs(left.()), pretty: true, limit: :infinity)

        assert our_ports(gl, ports) == []
        assert our_sockets(sockets) == []
      end
    end
  end

  describe "churn" do
    test "a thousand connect/disconnect cycles leave no process, registration or atom" do
      at = {:teardown, make_ref()}
      listener = start_supervised!({Hermetic.Listener, server(transport: :memory, address: at)})
      # Warm up: first connection loads code, starts what's lazy.
      start_supervised!({Hermetic.Peer, memory_client(at, hello: %{id: "warm"})}, id: :warm)
      |> wait_up(2_000)

      stop_supervised!(:warm)

      # And one killed, as half of those below are: the report of its crash
      # loads the code that logs one.
      {:ok, killed} = Hermetic.Peer.start_link(memory_client(at, hello: %{id: "warm"}))
      wait_up(killed, 2_000)
      # A peer's supervisor is its own process, which no public function
      # names: read from its state, to wait for all it holds to go.
      tree = :sys.get_state(killed).supervisor
      Process.unlink(killed)
      Process.exit(killed, :kill)
      gone(tree)

      # And what this test asks last: a module loaded after the count
      # below would add its own atoms to it.
      _ = Listening.rules(listener)
      assert eventually(fn -> Hermetic.peers(listener) == [] end, 2_000)

      procs = length(Process.list())
      atoms = :erlang.system_info(:atom_count)
      ports = length(Port.list())
      registry = Registry.count(Hermetic.Memory)

      for i <- 1..1_000 do
        {:ok, peer} =
          Hermetic.Peer.start_link(
            memory_client(at, hello: %{id: "churn#{rem(i, 7)}"})
            |> Keyword.delete(:assigns)
          )

        peer_ref = Hermetic.watch(peer)

        receive do
          {:hermetic, ^peer_ref, :down} -> assert_receive {:hermetic, ^peer_ref, :up}, 1_000
          {:hermetic, ^peer_ref, :up} -> :ok
        after
          1_000 -> flunk("no status")
        end

        # Half stop cleanly, half are killed mid-life.
        if rem(i, 2) == 0 do
          GenServer.stop(peer)
        else
          Process.unlink(peer)
          Process.exit(peer, :kill)
        end
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end, 2_000)

      assert eventually(fn -> length(Process.list()) - procs <= 5 end, 2_000),
             "#{length(Process.list()) - procs} processes left"

      # The registry's own tables of who is connected: Hermetic.peers/1
      # says only the ids, not the pids it still keeps.
      state = Listening.rules(listener).registry
      assert state.ids == %{}
      assert state.pids == %{}

      assert :erlang.system_info(:atom_count) == atoms
      assert length(Port.list()) == ports
      # No more than before: one going as the count was taken is not a leak.
      assert Registry.count(Hermetic.Memory) <= registry
    end

    test "clients killed during their handshake leave nothing behind" do
      at = {:teardown, make_ref()}
      listener = start_supervised!({Hermetic.Listener, server(transport: :memory, address: at)})
      procs = length(Process.list())

      for _ <- 1..500 do
        {:ok, peer} =
          GenServer.start(
            Hermetic.Peer,
            [transport: :memory, address: at, protocol: "teardown", hello: %{id: "k"}] ++ @fast
          )

        # 0 or 1 ms: killed at a different point of its handshake each time.
        Process.sleep(:rand.uniform(2) - 1)
        Process.exit(peer, :kill)
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end, 2_000)

      assert eventually(fn -> length(Process.list()) - procs <= 5 end, 2_000),
             "#{length(Process.list()) - procs} processes left"

      # And it still serves.
      client = start_supervised!({Hermetic.Peer, memory_client(at, [])})
      assert eventually(fn -> up?(client) end, 2_000)
    end
  end
end
