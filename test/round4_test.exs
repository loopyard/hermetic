defmodule Hermetic.Round4.ServerHandler do
  @moduledoc false
  # The listener's side of the protocol "round4".
  @behaviour Hermetic.Handler

  # Never answers; tells the test where it runs.
  @impl true
  def handle_call(:hang, peer) do
    send(peer.assigns.test, {:hanging, self()})
    Process.sleep(:infinity)
  end

  def handle_call(:quick, _peer), do: :done

  # A cast that takes a while: tells the test which process handled it.
  @impl true
  def handle_cast({:tick, n}, peer) when is_integer(n) do
    send(peer.assigns.test, {:tick, n, self()})
    Process.sleep(100)
  end
end

defmodule Hermetic.Round4.ClientHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.Round4Test do
  @moduledoc """
  Round four: the round-three changes (3d4c3fc) attacked. The per-peer
  reaper, the listener's register with a reaper, options and the secret
  kept out of what is printed, child specs (of data, not code), the memory listener's
  link to its owner, :local paths keyed by folder inode, and `up/1` going
  down instead of crashing.

  Eight of these failed at 3d4c3fc; each says the scenario, the impact,
  a severity and the fix, and now holds it. The rest are attacks that
  failed, kept so they stay failed.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Transport
  alias Hermetic.Test.Wire
  alias Hermetic.Round4.{ServerHandler, ClientHandler}

  @secret "round4-secret-0123456789-abcdefghijklmnop"
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp address, do: {:round4, make_ref()}

  defp server(extra) do
    test = self()

    extra ++
      [
        protocol: "round4",
        handler: ServerHandler,
        authenticate: fn hello -> {:ok, hello.id, %{test: test}} end
      ] ++ @fast_listener
  end

  defp client(extra),
    do: extra ++ [protocol: "round4", handler: ClientHandler, hello: %{id: "c"}] ++ @fast

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-r4-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp hanging(n) do
    for _ <- 1..n do
      receive do
        {:hanging, pid} -> pid
      after
        1_000 -> flunk("a handler didn't start")
      end
    end
  end

  defp reachable?(path) do
    case :gen_tcp.connect({:local, path}, 0, [], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)
        true

      _ ->
        false
    end
  end

  # A's server peer stuck in a send: A stops reading (suspended) and the
  # server casts more than its end will hold.
  defp stall(client, server_peer) do
    :erlang.suspend_process(client)
    big = :binary.copy("x", 500_000)

    spawn(fn ->
      for _ <- 1..6 do
        try do
          Hermetic.cast(server_peer, {:blob, big})
        catch
          _, _ -> :ok
        end
      end
    end)

    Process.sleep(200)
  end

  # =====================================================================
  # A peer's supervisor (the reaper, until Hermetic.Peer.Supervisor)
  # =====================================================================

  describe "a peer's supervisor" do
    test "goes with its peer, however the peer ends: none left behind" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      before = length(Process.list())

      for i <- 1..60 do
        {:ok, c} =
          Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "r#{i}"}))

        assert eventually(fn -> up?(c) end)
        # Its server peer is the listener's once it has read the client's :here.
        s = Hermetic.Test.Listening.whereis(listener, "r#{i}")
        reaper = :sys.get_state(s).supervisor
        client_reaper = :sys.get_state(c).supervisor

        Process.unlink(c)

        case rem(i, 3) do
          0 -> Process.exit(s, :kill)
          1 -> GenServer.stop(c)
          2 -> Process.exit(c, :kill)
        end

        assert eventually(fn -> not Process.alive?(reaper) end),
               "a server peer's supervisor outlived its peer"

        if Process.alive?(c), do: GenServer.stop(c)

        assert eventually(fn -> not Process.alive?(client_reaper) end),
               "a client's supervisor lived on"
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      assert eventually(fn -> length(Process.list()) <= before + 2 end)
    end

    test "a long-lived connection's handler set doesn't grow: thousands of calls, none kept" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)
      [{_, s}] = Hermetic.Test.Listening.peers(listener)
      %{supervisor: supervisor, tasks: tasks} = :sys.get_state(s)

      for _ <- 1..3_000, do: {:ok, :done} = Hermetic.call(c, :quick)

      assert eventually(fn -> Task.Supervisor.children(tasks) == [] end)

      assert eventually(fn ->
               state = :sys.get_state(s)
               {:monitors, monitors} = Process.info(s, :monitors)
               # Its inbox and its writer, and the listener.
               state.handlers == %{} and state.pids == %{} and length(monitors) <= 3
             end)

      # Its inbox, its writer and its handlers' supervisor; and what each
      # holds, not what it hasn't collected yet.
      assert length(Supervisor.which_children(supervisor)) == 3

      for pid <- [supervisor, tasks] do
        :erlang.garbage_collect(pid)
        {:memory, bytes} = Process.info(pid, :memory)
        assert bytes < 50_000, "a supervisor holds #{bytes} bytes after 3,000 calls"
      end
    end

    test ":replaced takes the replaced connection's handlers, never its replacement's" do
      test = self()
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          [authenticate: fn h -> {:ok, h.id, %{test: test}} end] ++
            server(transport: :memory, address: at, max_calls: 5)
        )

      {:ok, a} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "x"}))

      assert eventually(fn -> up?(a) end)
      for _ <- 1..5, do: spawn(fn -> Hermetic.call(a, :hang, 30_000) end)
      first = hanging(5)

      {:ok, b} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "x"}))

      assert eventually(fn -> up?(b) end)
      assert eventually(fn -> Enum.all?(first, &(not Process.alive?(&1))) end)

      for _ <- 1..5, do: spawn(fn -> Hermetic.call(b, :hang, 30_000) end)
      second = hanging(5)

      # A third connection under another id, and A's late DOWNs: nothing
      # touches B's handlers.
      {:ok, other} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "y"}))

      assert eventually(fn -> up?(other) end)
      Process.sleep(200)
      assert Enum.all?(second, &Process.alive?/1)
      assert up?(b)
      assert [_, _] = Hermetic.Test.Listening.peers(listener, 2)
    end
  end

  # =====================================================================
  # A replaced connection stuck in a send
  # =====================================================================

  describe "replaced while stuck in a send" do
    # Scenario: client "x" (connection A) has casts queued in its server
    # peer's inbox (the inbox runs one at a time; up to max_casts wait).
    # A stops reading and the server casts to it, so A's server peer is
    # stuck in a send for up to send_timeout (dead_after, 45 s). A new
    # connection B claims "x". The listener sends :replaced to A's peer
    # and :reap to its reaper, but the reaper knows only call handlers:
    # A's inbox, linked to a peer that can't handle anything, goes on
    # handling A's queued casts beside B's for up to send_timeout.
    # Impact: "newest wins, so a hung old connection can never speak
    # alongside its replacement" (Listener moduledoc) and L4 fail for
    # casts: the old connection's casts are acted on after, and
    # interleaved with, the new one's. A client that stops reading and
    # reconnects can keep max_casts (1,000) frames of up to max_frame
    # queued per stuck connection, and one cast handler running per stuck
    # connection, the cast-side twin of round 3's max_calls finding.
    # Severity: medium.
    # Fix: register the inbox with the reaper too ({:inbox, pid}), and
    # have :reap kill it along with the handlers.
    test "its queued casts stop being handled once it's replaced" do
      test = self()
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          [authenticate: fn h -> {:ok, h.id, %{test: test}} end] ++
            server(transport: :memory, address: at, dead_after_ms: 10_000)
        )

      {:ok, a} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: at, hello: %{id: "x"}, dead_after_ms: 10_000)
        )

      assert eventually(fn -> up?(a) end)
      [{_, server_a}] = Hermetic.Test.Listening.peers(listener)
      old_inbox = :sys.get_state(server_a).inbox

      # Six seconds of casts queued on A's connection.
      for n <- 1..60, do: :ok = Hermetic.cast(a, {:tick, n})
      assert_receive {:tick, 1, ^old_inbox}, 1_000

      stall(a, server_a)

      {:ok, b} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: at, hello: %{id: "x"}, dead_after_ms: 10_000)
        )

      assert eventually(fn -> up?(b) end)
      Process.sleep(300)

      flush = fn flush, n ->
        receive(do: ({:tick, _, ^old_inbox} -> flush.(flush, n + 1)), after: (0 -> n))
      end

      flush.(flush, 0)

      # B is up, A replaced: nothing more of A's should run.
      Process.sleep(1_000)
      late = flush.(flush, 0)
      inbox_alive = Process.alive?(old_inbox)
      :erlang.resume_process(a)

      assert late == 0,
             "#{late} of the replaced connection's casts were handled in the second after " <>
               "its replacement came up (its inbox alive: #{inbox_alive})"
    end

    # Scenario: as above, A is replaced by B while A's server peer is stuck
    # in a send to A. A's server peer handles :replaced only after its send
    # times out and closes the socket, so its :replaced frame is never
    # delivered: A sees its connection close, not that it was replaced.
    # A, still running (it was frozen: a GC pause, a suspended VM, a
    # laptop lid, a partition), reconnects as "x" and replaces B. B is
    # told :replaced and, as designed, never reconnects.
    # Impact: "the newest wins" and "the client replaced stops" invert:
    # the stale instance evicts the healthy one, which stays down until
    # the application restarts it. Over TCP the same happens whenever the
    # :replaced frame is lost (a partition, a stuck send).
    # Severity: medium.
    # Fix: make replacement survive a lost frame. Have each client peer
    # send a random incarnation token in its proof; the listener keeps,
    # per id, which token replaced which, and refuses a hello from a
    # replaced incarnation with {:refused, :replaced}, which the client
    # treats as :replaced.
    test "a frozen client, once replaced, doesn't come back and evict its replacement" do
      test = self()
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          [authenticate: fn h -> {:ok, h.id, %{test: test}} end] ++
            server(transport: :memory, address: at, dead_after_ms: 1_500)
        )

      {:ok, a} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: at, hello: %{id: "x"}, dead_after_ms: 1_500)
        )

      assert eventually(fn -> up?(a) end)
      [{_, server_a}] = Hermetic.Test.Listening.peers(listener)
      stall(a, server_a)

      {:ok, b} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "x"}))

      assert eventually(fn -> up?(b) end)
      [{_, server_b}] = Hermetic.Test.Listening.peers(listener)
      b_ref = Hermetic.watch(b)
      assert_receive {:hermetic, ^b_ref, :up}

      # A wakes after its server peer's send has timed out.
      Process.sleep(2_000)
      :erlang.resume_process(a)
      Process.sleep(1_500)

      b_status = Hermetic.Test.Peers.info(b).status
      a_status = Hermetic.Test.Peers.info(a).status

      assert b_status == :up and Hermetic.whereis(listener, "x") == server_b,
             "the replacement is #{inspect(b_status)}; the replaced client is #{inspect(a_status)}"
    end
  end

  # =====================================================================
  # Backoff, when the connection comes up and goes at once
  # =====================================================================

  describe "backoff" do
    # Scenario: a server completes the handshake and the connection then
    # ends at once: its peer crashes right after :ready, up/1 on either
    # side fails handshaken/next (now a down, not a crash), a proxy or
    # load balancer drops it. handle_info({:connected, ...}) resets
    # `attempt` to 0 before up/1, so every reconnect waits the minimum
    # backoff, forever.
    # Impact: F3 ("waiting longer each time") fails exactly when it
    # matters: every client hammers a broken server at the minimum
    # backoff (100 ms by default), each attempt a full handshake with two
    # HMACs, and with TLS a TLS handshake: a reconnect storm.
    # Severity: low.
    # Fix: reset `attempt` only once a connection has stayed up for a
    # while (a heartbeat, say), not when its handshake ends.
    test "a server that drops each connection after its handshake is dialed less and less often" do
      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(l)
      test = self()

      server =
        spawn_link(fn ->
          loop = fn loop ->
            case :gen_tcp.accept(l) do
              {:ok, s} ->
                send(test, :accepted)

                try do
                  :ok = Wire.welcome(s)
                  Wire.send_term(s, Wire.ready())
                catch
                  _, _ -> :ok
                end

                :gen_tcp.close(s)
                loop.(loop)

              _ ->
                :ok
            end
          end

          loop.(loop)
        end)

      {:ok, c} =
        Hermetic.Peer.start_link(
          protocol: "demo",
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          heartbeat_ms: 100,
          dead_after_ms: 2_000,
          backoff_ms: {50, 5_000}
        )

      Process.sleep(2_500)
      GenServer.stop(c)
      Process.unlink(server)
      :gen_tcp.close(l)

      count = fn count, n -> receive(do: (:accepted -> count.(count, n + 1)), after: (0 -> n)) end
      dials = count.(count, 0)

      # Doubling from 50 ms (each wait between half and all of it): about
      # 7 dials in 2.5 s. At the minimum each time: about 60 here.
      assert dials <= 12, "#{dials} dials in 2.5 s with backoff {50, 5_000}"
    end
  end

  # =====================================================================
  # The secret, kept out of what's printed
  # =====================================================================

  describe "the secret" do
    # Scenario: listener options that aren't all atom-keyed pairs, e.g.
    # one merged in from config or the environment with a string key
    # ([{"region", "sjc"}, contract: ..., secret: s]). Everything the
    # listener does at start reads opts with Keyword.get, which doesn't
    # mind, so it starts. The first connection makes the acceptor call
    # Keyword.merge(opts, listener: ..., role: :server), which raises
    # ArgumentError "expected a keyword list as the first argument, got:
    # [... secret: ...]". The acceptor's crash is logged, and the
    # listener stops with that exception in its reason.
    # Impact: the secret in the logs and in the listener's exit reason
    # (the class of leak round 3 closed for missing options) from one
    # stray entry in configuration; and the listener dies on its first
    # client.
    # Severity: low.
    # Fix: build the peers' options without Keyword.merge
    # ([listener: listener, role: :server] ++ opts: Keyword.get takes the
    # first), or refuse opts that aren't a keyword list in init, with a
    # message that names no values.
    test "isn't printed when the options hold a key that isn't an atom" do
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          # Options are checked at start now: this one is refused there
          # (Hermetic.Options), which is the fix suggested above. Either
          # way, the secret must be nowhere.
          started =
            try do
              Hermetic.listen([
                {"region", "sjc"},
                protocol: "demo",
                transport: :tcp,
                anyone: true,
                handler: ServerHandler,
                port: 0,
                secret: @secret
              ])
            rescue
              error in ArgumentError -> {:error, error}
            end

          reason =
            case started do
              {:ok, l} ->
                port = Hermetic.address(l)

                {:ok, s} =
                  :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])

                Process.sleep(200)
                :gen_tcp.close(s)

                receive do
                  {:EXIT, ^l, reason} -> reason
                after
                  200 -> :running
                end

              {:error, reason} ->
                reason
            end

          send(self(), {:reason, reason})
          Process.sleep(50)
        end)

      assert_received {:reason, reason}
      refute log =~ @secret, "logged:\n#{log}"
      refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ @secret
    end

    test "isn't in the error a listener or client returns for bad values" do
      Process.flag(:trap_exit, true)

      bad = [
        [protocol: "demo", handler: ServerHandler, port: 0, heartbeat_ms: :often],
        [protocol: "demo", handler: ServerHandler, port: 0, ip: 12],
        [protocol: "demo", handler: ServerHandler, port: -1],
        [protocol: "demo", handler: ServerHandler, port: 0, max_peers: -5],
        [protocol: "demo", handler: ServerHandler, transport: :local, path: "/nonexistent/r4/s"],
        [protocol: "demo", handler: ServerHandler, port: 0, transport: :bogus],
        [protocol: "demo", handler: NoSuchHandlerModule, port: 0],
        [protocol: "demo", handler: ServerHandler, port: 0, versions: []],
        [protocol: "demo", handler: ServerHandler, port: 0, hello: %{pid: self()}]
      ]

      for opts <- bad do
        log =
          capture_log(fn ->
            result =
              try do
                Hermetic.listen(opts ++ [transport: :tcp, secret: @secret])
              catch
                kind, reason -> {kind, reason}
              end

            send(self(), {:result, result})
            Process.sleep(30)
          end)

        assert_received {:result, result}
        refute match?({:ok, _}, result), "started with #{inspect(Keyword.delete(opts, :secret))}"
        refute log =~ @secret, "logged for #{inspect(opts)}:\n#{log}"
        refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @secret
      end

      for opts <- [
            [host: 12, port: 1],
            [host: "127.0.0.1", port: "4000"],
            [host: "10.0.0.1", port: 1],
            [transport: :memory],
            [host: "127.0.0.1", port: 1, backoff_ms: :never]
          ] do
        log =
          capture_log(fn ->
            result =
              try do
                Hermetic.connect([protocol: "demo", secret: @secret] ++ opts ++ [transport: :tcp])
              catch
                kind, reason -> {kind, reason}
              end

            with {:ok, pid} <- result do
              Process.sleep(150)
              Process.exit(pid, :kill)
            end

            send(self(), {:result, result})
            Process.sleep(30)
          end)

        assert_received {:result, result}
        refute log =~ @secret, "logged for #{inspect(opts)}:\n#{log}"
        refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @secret
      end
    end
  end

  # =====================================================================
  # Child specs
  # =====================================================================

  describe "child specs" do
    test "keep :id, :name, overrides and restart semantics" do
      Process.flag(:trap_exit, true)
      at = address()
      name = :"round4_listener_#{System.unique_integer([:positive])}"

      spec =
        Supervisor.child_spec(
          {Hermetic.Listener, server(transport: :memory, address: at, name: name)},
          id: :mine
        )

      assert spec.id == :mine
      {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
      first = Process.whereis(name)
      assert is_pid(first)

      # Permanent: killed, it's started again, under its name, at its address.
      Process.exit(first, :kill)

      assert eventually(fn ->
               is_pid(Process.whereis(name)) and Process.whereis(name) != first
             end)

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, name: :round4_client))

      assert Process.whereis(:round4_client) == c
      assert eventually(fn -> up?(c) end)
      GenServer.stop(c)

      # A peer's spec: transient, and an :id given in opts is its id.
      peer_spec = Hermetic.Peer.child_spec(client(transport: :memory, address: at, id: :p))
      assert peer_spec.id == :p and peer_spec.restart == :transient
      assert {:ok, _} = Supervisor.start_child(sup, peer_spec)
      Supervisor.stop(sup)
    end

    # Scenario: a hot code upgrade (a release upgrade, or recompiling
    # Hermetic in a running node) changes Hermetic.Listener and purges the
    # old version. The application's supervisor holds, in the listener's
    # child spec, `fn -> opts end`: a fun of the old Hermetic.Listener.
    # The purge kills the acceptor (a local loop in the old code), so the
    # listener stops and the supervisor restarts it with that fun, which
    # now raises BadFunctionError; it retries until its restart intensity
    # runs out, and gives up. A child spec of data ({Listener, :start_link,
    # [opts]}, as before round 3) restarts on the new code.
    # Impact: an upgrade of Hermetic.Listener takes down the listener for
    # good, and the supervisor above it, and so the part of the
    # application that serves. The same holds for {Hermetic.Peer, opts}.
    # Severity: low (hot upgrades are rare; the secret it hides matters).
    # Fix: seal with data, not code: a struct (%Hermetic.Sealed{opts: _})
    # whose Inspect implementation prints nothing, or keep opts in
    # :persistent_term under a ref and put the ref in the spec. Calling
    # `__MODULE__.accept(...)` in the acceptor loop also keeps a purge
    # from killing it.
    # Now (#34): the child spec is the options as given, plain data (a
    # secret in it given as a function or `{m, f, a}` is the user's own
    # code, not Hermetic's), and nothing Hermetic keeps is a fun.
    test "survive a hot upgrade of Hermetic.Listener" do
      Process.flag(:trap_exit, true)

      {:ok, sup} =
        Supervisor.start_link(
          [{Hermetic.Listener, server(transport: :memory, address: address())}],
          strategy: :one_for_one
        )

      {:ok, plain} =
        Supervisor.start_link(
          [
            %{
              id: :plain,
              start:
                {Hermetic.Listener, :start_link, [server(transport: :memory, address: address())]},
              type: :supervisor
            }
          ],
          strategy: :one_for_one
        )

      source = File.read!(Path.expand("../lib/hermetic/listener.ex", __DIR__))

      upgraded =
        String.replace_suffix(
          String.trim_trailing(source),
          "end",
          "  def __round4__, do: 2\nend\n"
        )

      conflicts = Code.get_compiler_option(:ignore_module_conflict)

      try do
        Code.put_compiler_option(:ignore_module_conflict, true)
        Code.compile_string(upgraded, "listener_upgraded.ex")
        :code.purge(Hermetic.Listener)
        Process.sleep(300)

        plain_ok =
          Process.alive?(plain) and
            match?([{:plain, p, _, _}] when is_pid(p), Supervisor.which_children(plain))

        listener_ok =
          Process.alive?(sup) and
            match?([{_, p, _, _}] when is_pid(p), Supervisor.which_children(sup))

        assert plain_ok, "even a child spec of data didn't survive; the test is wrong"
        assert listener_ok, "the supervisor holding the listener's child spec gave up"
      after
        Code.compile_string(source, Path.expand("../lib/hermetic/listener.ex", __DIR__))
        Code.put_compiler_option(:ignore_module_conflict, conflicts)
        if Process.alive?(sup), do: Supervisor.stop(sup)
        if Process.alive?(plain), do: Supervisor.stop(plain)
      end
    end
  end

  # =====================================================================
  # :local paths
  # =====================================================================

  describe "local paths" do
    test "a folder that doesn't exist yet: refused, nothing held; once made, the path is free" do
      dir =
        Path.join(System.tmp_dir!(), "hermetic-r4-later-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "s.sock")

      assert {:error, {:enoent, _}} = Transport.listen(:local, 0, path: path)
      assert Registry.keys(Hermetic.Local, self()) == []

      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      assert {:ok, t} = Transport.listen(:local, 0, path: path)
      assert reachable?(path)
      Transport.unlisten(t)
      refute File.exists?(path)
    end

    test "a folder renamed while listening: the path under its new name is still held" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")
      {:ok, first} = Hermetic.Test.Listening.start(server(transport: :local, path: path))
      moved = dir <> "-moved"
      File.rename!(dir, moved)
      on_exit(fn -> File.rm_rf(moved) end)

      assert {:error, {:in_use, _}} =
               Hermetic.Test.Listening.start(
                 server(transport: :local, path: Path.join(moved, "s.sock"))
               )

      assert reachable?(Path.join(moved, "s.sock"))
      GenServer.stop(first)
    end

    # Scenario: one process holds two :local listening sockets (two
    # Transport.listen calls; Transport is documented public API).
    # unlisten/1 doesn't know which Registry entry is its own: it walks
    # every key this process registered and removes each one's socket
    # file and registration.
    # Impact: stopping one listener deletes the other's socket file and
    # forgets its claim. The other still listens but nothing can reach
    # it, and its path is free for anyone else to take. Its own
    # unlisten later leaves nothing to clean, so it can't tell.
    # Severity: low (Hermetic.Listener holds one socket per process).
    # Fix: keep the key and inode in the %Transport{} listen struct (or
    # look the entry up by the socket) and remove only that entry, with
    # Registry.unregister_match(Hermetic.Local, key, {inode, path}).
    test "two listeners in one process: stopping one leaves the other's socket" do
      dir = private_dir()
      a = Path.join(dir, "a.sock")
      b = Path.join(dir, "b.sock")
      {:ok, ta} = Transport.listen(:local, 0, path: a)
      {:ok, tb} = Transport.listen(:local, 0, path: b)

      :ok = Transport.unlisten(ta)
      kept = File.exists?(b) and reachable?(b)
      held = Registry.keys(Hermetic.Local, self()) != []
      Transport.unlisten(tb)

      assert kept and held,
             "b's socket file kept: #{kept}; b still registered as held: #{held}"
    end

    # Scenario: the same process listens at a path, unlistens, listens
    # there again, and unlistens the first socket a second time (a
    # retried cleanup, a terminate after a manual stop). Same cause as
    # above: unlisten/1 removes whatever this process holds.
    # Impact: the live socket file of the second listen is deleted; it
    # can't be reached, and another listener may take its path.
    # Severity: low.
    # Fix: as above.
    test "unlisten twice: the second leaves a newer socket at the same path alone" do
      path = Path.join(private_dir(), "s.sock")
      {:ok, t1} = Transport.listen(:local, 0, path: path)
      :ok = Transport.unlisten(t1)
      {:ok, t2} = Transport.listen(:local, 0, path: path)

      :ok = Transport.unlisten(t1)
      kept = reachable?(path)
      Transport.unlisten(t2)

      assert kept, "a second unlisten of a stopped listener removed its successor's socket"
    end

    # Scenario: macOS volumes (APFS, HFS+) are case-insensitive by
    # default. A listener holds dir/app.sock; another starts at
    # dir/APP.SOCK, the same file. where/1 keys by the folder's inode
    # and the name as spelled, so the keys differ: the :global lock and
    # held_here/2 don't see the first listener, and clear/1's connect
    # probe can't tell a busy listener (its queue full) from a stale file,
    # so it removes the live socket. Round 3 fixed this for a symlinked
    # folder; its scenario named case too.
    # Impact: the first listener is silently cut off; clients reach the
    # second. The round-2 "a busy listener's socket isn't taken" holds
    # only for one spelling of the name.
    # Severity: low (both must be this user's, in its private folder).
    # Fix: key by the socket file's own {device, inode} once it exists
    # (lstat the path: the same file however it's spelled), falling back
    # to the folder key only when there is no file; or compare against
    # every entry's inode under the folder's {device, inode}.
    test "a busy listener's socket is not taken through another case of its name" do
      dir = private_dir()
      path = Path.join(dir, "busy.sock")
      File.write!(Path.join(dir, "probe"), "")
      insensitive = File.exists?(Path.join(dir, "PROBE"))
      File.rm!(Path.join(dir, "probe"))

      if insensitive do
        {:ok, first} =
          Hermetic.Test.Listening.start(server(transport: :local, path: path, backlog: 1))

        acceptor = Hermetic.Test.Listening.acceptor(first)
        :erlang.suspend_process(acceptor)

        held =
          for _ <- 1..8 do
            case :gen_tcp.connect({:local, path}, 0, [], 200) do
              {:ok, s} -> s
              _ -> nil
            end
          end

        second =
          Hermetic.Test.Listening.start(
            server(transport: :local, path: Path.join(dir, "BUSY.SOCK"))
          )

        :erlang.resume_process(acceptor)
        for s <- held, s, do: :gen_tcp.close(s)
        GenServer.stop(first)
        with {:ok, pid} <- second, do: GenServer.stop(pid)

        assert match?({:error, {:in_use, _}}, second),
               "the live listener's socket was taken: #{inspect(second)}"
      end
    end
  end

  # =====================================================================
  # The memory listener and the listener stopping
  # =====================================================================

  describe "memory listener" do
    test "a listener stopped normally frees its address at once, every time" do
      at = address()

      for _ <- 1..200 do
        {:ok, l} = Hermetic.Test.Listening.start(server(transport: :memory, address: at))
        GenServer.stop(l)
      end

      {:ok, l} = Hermetic.Test.Listening.start(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)
      GenServer.stop(c)
      GenServer.stop(l)
    end

    test "its Listen process killed: the listener stops as :shutdown, and its peers go" do
      Process.flag(:trap_exit, true)
      at = address()
      {:ok, l} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)
      [{_, s}] = Hermetic.Test.Listening.peers(l)
      %Transport{socket: {listen, _}} = Hermetic.Test.Listening.socket(l)

      log =
        capture_log(fn ->
          Process.exit(listen, :kill)
          assert_receive {:EXIT, ^l, :shutdown}, 1_000
        end)

      assert log =~ "listening socket closed"
      assert eventually(fn -> not Process.alive?(s) end)
      assert eventually(fn -> Hermetic.Test.Peers.info(c).status == :down end)
    end
  end
end
