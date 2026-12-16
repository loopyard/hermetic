defmodule Hermetic.GapsTest.H do
  @moduledoc false
  # The listener's side of the protocol "gaps".
  @behaviour Hermetic.Handler

  @impl true
  def handle_call(:boom, _peer), do: raise("boom on purpose")
  # Not plain data: its caller is told :bad_reply.
  def handle_call(:lie, _peer), do: {:not_plain, self()}
  def handle_call(:ping, _peer), do: :pong

  @impl true
  def handle_cast(:crash, _peer), do: raise("crash on purpose")

  def handle_cast({:slow, ms}, _peer) when is_integer(ms) and ms in 0..5_000,
    do: Process.sleep(ms)

  def handle_cast({:blob, data}, _peer) when is_binary(data) and byte_size(data) <= 2_000_000,
    do: :ok
end

defmodule Hermetic.GapsTest do
  @moduledoc """
  The gaps three reviews found, each held by a test that failed for the
  reason it names before it was fixed.
  """
  # Reloads Hermetic.Peer and the acceptor (item 7): nothing else may run.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hermetic.GapsTest.H
  alias Hermetic.Test.{Listening, Wire}

  @secret "SUPERSECRET-" <> String.duplicate("x", 30)
  @certs Path.expand("support/tls", __DIR__)

  # Options given as nil are left out.
  defp listen(opts \\ []) do
    {:ok, l} =
      Listening.start(
        [protocol: "gaps", handler: H, transport: :tcp, port: 0, secret: @secret]
        |> Keyword.merge(opts)
        |> Enum.reject(fn {_k, v} -> v == nil end)
      )

    on_exit(fn -> halt(l) end)
    l
  end

  defp connect(l, opts \\ []) do
    {:ok, c} =
      [
        protocol: "gaps",
        transport: :tcp,
        host: "127.0.0.1",
        port: if(l, do: Hermetic.address(l)),
        secret: @secret,
        backoff_ms: {20, 100}
      ]
      |> Keyword.merge(opts)
      |> Enum.reject(fn {_k, v} -> v == nil end)
      |> Hermetic.connect()

    Process.unlink(c)
    on_exit(fn -> halt(c) end)
    c
  end

  defp halt(pid) do
    GenServer.stop(pid, :normal, 10_000)
  catch
    :exit, _ -> :ok
  end

  defp up(c), do: eventually(fn -> Hermetic.Test.Peers.info(c).status == :up end)

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp server_peers(l),
    do: for({_, pid, _, _} <- DynamicSupervisor.which_children(Listening.peer_sup(l)), do: pid)

  # Refused options raise in the caller; a refusal that needs the started
  # process (a secret given as a function) is its start's error.
  defp start_error(fun) do
    Process.flag(:trap_exit, true)

    case (try do
            fun.()
          rescue
            error in ArgumentError -> {:error, {error, __STACKTRACE__}}
          end) do
      {:error, {%ArgumentError{message: message}, _}} -> {:argument, message}
      {:error, {{%ArgumentError{message: message}, _}, _}} -> {:argument, message}
      {:ok, pid} -> {:started, pid}
      other -> other
    end
  end

  # ---- 1. the secret never travels between processes, nor prints ----

  describe "1. the secret in crash reports" do
    test "a peer that crashes as it comes up shows the secret nowhere, either side" do
      test = self()

      l =
        listen(
          authenticate: fn _hello ->
            send(test, {:authenticating, self()})
            receive do: (:go -> {:ok, :one})
          end
        )

      log =
        capture_log(fn ->
          c = connect(l, backoff_ms: {5_000, 5_000})
          assert_receive {:authenticating, callback}, 2_000
          [server] = server_peers(l)
          # Something that makes each side crash handling the message that
          # says it is up: what a bug there would look like.
          :sys.replace_state(server, &put_in(&1.core.watchers, :not_a_map))
          :sys.replace_state(c, &put_in(&1.core.watchers, :not_a_map))
          ref_s = Process.monitor(server)
          ref_c = Process.monitor(c)
          send(callback, :go)
          assert_receive {:DOWN, ^ref_s, :process, _, _}, 2_000
          assert_receive {:DOWN, ^ref_c, :process, _, _}, 2_000
          Process.sleep(100)
        end)

      assert log =~ "terminating"
      assert log =~ "Last message"
      refute log =~ "SUPERSECRET"
    end

    test "format_status scrubs the secret from the message and the reason as well" do
      state = %{secret: 0, opts: [secret: [@secret, "OTHER" <> @secret], identity: %{key: "K"}]}

      status =
        Hermetic.Peer.format_status(%{
          state: state,
          message: {:connected, self(), %{secret: @secret, nested: [{:a, [@secret]}]}},
          reason: {:function_clause, [opts: [secret: "OTHER" <> @secret]]},
          log: [{:x, @secret}]
        })

      refute inspect(status, limit: :infinity) =~ "SUPERSECRET"
      refute inspect(status, limit: :infinity) =~ ~s("K")
    end
  end

  # ---- 2. TLS that authenticates nobody is refused ----

  describe "2. TLS start check" do
    test "a listener with only a certificate of its own, no secret, is refused" do
      assert {:argument, message} =
               start_error(fn ->
                 Hermetic.listen(
                   protocol: "gaps",
                   handler: H,
                   port: 0,
                   socket: [certfile: "#{@certs}/cert.pem", keyfile: "#{@certs}/key.pem"]
                 )
               end)

      assert message =~ "anyone: true"
    end

    test "a client that checks nothing (verify_none, or its own verify_fun) is refused" do
      assert {:argument, _} =
               start_error(fn ->
                 Hermetic.connect(
                   protocol: "gaps",
                   host: "127.0.0.1",
                   port: 1,
                   socket: [verify: :verify_none]
                 )
               end)

      assert {:argument, _} =
               start_error(fn ->
                 Hermetic.connect(
                   protocol: "gaps",
                   host: "127.0.0.1",
                   port: 1,
                   socket: [
                     cacertfile: "#{@certs}/ca.pem",
                     verify_fun: {fn _, _, s -> {:valid, s} end, nil}
                   ]
                 )
               end)
    end

    test "what does authenticate starts: client certificates asked for, a CA to check, anyone: true" do
      assert {:started, l} =
               start_error(fn ->
                 Hermetic.listen(
                   protocol: "gaps",
                   handler: H,
                   port: 0,
                   ip: "127.0.0.1",
                   socket: [
                     certfile: "#{@certs}/cert.pem",
                     keyfile: "#{@certs}/key.pem",
                     cacertfile: "#{@certs}/ca.pem",
                     verify: :verify_peer,
                     fail_if_no_peer_cert: true
                   ]
                 )
               end)

      Hermetic.stop(l)

      assert {:started, l} =
               start_error(fn ->
                 Hermetic.listen(
                   protocol: "gaps",
                   handler: H,
                   port: 0,
                   ip: "127.0.0.1",
                   anyone: true,
                   socket: [certfile: "#{@certs}/cert.pem", keyfile: "#{@certs}/key.pem"]
                 )
               end)

      Hermetic.stop(l)

      assert {:started, c} =
               start_error(fn ->
                 Hermetic.connect(
                   protocol: "gaps",
                   host: "localhost",
                   port: 1,
                   socket: [cacertfile: "#{@certs}/ca.pem"]
                 )
               end)

      Hermetic.stop(c)

      assert {:started, c} =
               start_error(fn ->
                 Hermetic.connect(
                   protocol: "gaps",
                   host: "127.0.0.1",
                   port: 1,
                   anyone: true,
                   socket: [verify: :verify_none]
                 )
               end)

      Hermetic.stop(c)
    end
  end

  # ---- 3. a :local client checks the folder too ----

  describe "3. :local client" do
    test "never dials a socket in a folder others can write to" do
      dir = Path.join(System.tmp_dir!(), "hermetic-gaps-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o777)
      on_exit(fn -> File.rm_rf!(dir) end)
      path = Path.join(dir, "app.sock")

      # Someone else's listener, where the client was told to dial.
      {:ok, ls} =
        :gen_tcp.listen(0, [:binary, packet: 4, active: false, ifaddr: {:local, path}])

      c = connect(nil, transport: :local, path: path, port: nil, host: nil, secret: nil)
      assert {:error, :timeout} = :gen_tcp.accept(ls, 1_000)
      assert Hermetic.Test.Peers.info(c).status == :down
      :gen_tcp.close(ls)
    end
  end

  # ---- 4. plain TCP needs a secret ----

  describe "4. plain TCP with no secret" do
    test "is refused at start, either side, unless anyone: true" do
      assert {:argument, message} =
               start_error(fn ->
                 Hermetic.listen(protocol: "gaps", handler: H, port: 0, transport: :tcp)
               end)

      assert message =~ "secret:" and message =~ "anyone: true"

      assert {:argument, _} =
               start_error(fn ->
                 Hermetic.connect(protocol: "gaps", host: "127.0.0.1", port: 1, transport: :tcp)
               end)

      l = listen(secret: nil, anyone: true)
      c = connect(l, secret: nil, anyone: true)
      assert up(c)
      assert {:ok, :pong} = Hermetic.call(c, :ping)
    end
  end

  # ---- 5. options are checked ----

  describe "5. options" do
    test "a limit that is not a positive integer is refused, not taken as none" do
      for {key, bad} <- [
            max_calls: "100",
            max_calls: nil,
            max_casts: 0,
            max_casts: -1,
            max_frame_bytes: :lots,
            heartbeat_ms: 1.5,
            send_timeout: "1s",
            max_waiting: 0,
            backoff_ms: {0, 10},
            hibernate_after: -1
          ] do
        assert {:argument, message} =
                 start_error(fn -> Hermetic.listen(listen_opts([{key, bad}])) end),
               "listen #{key}: #{inspect(bad)}"

        assert message =~ to_string(key)

        assert {:argument, _} =
                 start_error(fn -> Hermetic.connect(connect_opts([{key, bad}])) end),
               "connect #{key}: #{inspect(bad)}"
      end
    end

    test "a misspelled option is named, with what was meant" do
      assert {:argument, message} =
               start_error(fn -> Hermetic.listen(listen_opts(secert: @secret)) end)

      assert message =~ "secert" and message =~ "secret"

      assert {:argument, message} =
               start_error(fn -> Hermetic.connect(connect_opts(max_call: 5)) end)

      assert message =~ "max_call" and message =~ "max_calls"
      refute message =~ "SUPERSECRET"
    end

    test "max_calls: 2 holds calls to two" do
      l = listen(max_calls: 2)
      c = connect(l)
      assert up(c)
      assert {:ok, :pong} = Hermetic.call(c, :ping)
    end
  end

  defp listen_opts(extra),
    do: [protocol: "gaps", handler: H, transport: :tcp, port: 0, secret: @secret] ++ extra

  defp connect_opts(extra),
    do: [protocol: "gaps", transport: :tcp, host: "127.0.0.1", port: 1, secret: @secret] ++ extra

  # ---- 6. the old handshake forms are gone ----

  describe "6. legacy handshake forms" do
    test "a proof carrying revision 4's {hello, shape, instance, window}, or less, is refused" do
      l = listen(secret: nil, anyone: true)
      port = Hermetic.address(l)

      for said <- [{%{}, nil}, {%{}, "run"}, {%{}, nil, "run", Wire.window()}] do
        s = Wire.open(port)
        :ok = Wire.send_term(s, Wire.hello("gaps"))

        assert {:ok, {:welcome, 5, <<5::32>>, 1, _, <<1_048_576::32>>, _, _, _}} =
                 Wire.recv_term(s)

        :ok = Wire.send_term(s, {:proof, nil, :erlang.term_to_binary(said)})
        assert {:ok, {:refused, :bad_hello}} = Wire.recv_term(s), inspect(said)
        :gen_tcp.close(s)
      end
    end

    test "revision 4's hello, a contract's name and fingerprint, is refused :handshake" do
      l = listen(secret: nil, anyone: true)
      s = Wire.open(Hermetic.address(l))
      first = {:hello, 4, "gaps", :crypto.strong_rand_bytes(16), :crypto.strong_rand_bytes(32)}
      :ok = Wire.send_term(s, first)
      assert {:ok, {:refused, :handshake}} = Wire.recv_term(s)
      :gen_tcp.close(s)
    end

    test "a :ready that says no window is not taken" do
      {:ok, ls} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(ls)

      c =
        connect(nil,
          host: "127.0.0.1",
          port: port,
          secret: nil,
          anyone: true,
          backoff_ms: {5_000, 5_000}
        )

      {:ok, s} = :gen_tcp.accept(ls, 2_000)
      :ok = Wire.welcome(s)
      :ok = Wire.send_term(s, {:ready, :erlang.term_to_binary(nil), nil})
      Process.sleep(300)
      assert Hermetic.Test.Peers.info(c).status == :down
    end
  end

  # ---- 7. reloading code ----

  describe "7. code reloads" do
    test "a connection, its supervisor, inbox and writer, and an accepting listener survive two loads" do
      l = listen()
      c = connect(l)
      assert up(c)
      [server] = server_peers(l)
      %{inbox: inbox, writer: writer, supervisor: supervisor} = :sys.get_state(server)
      client_supervisor = :sys.get_state(c).supervisor
      c_ref = Hermetic.watch(c)
      assert_receive {:hermetic, ^c_ref, :up}

      for module <- [
            Hermetic.Peer,
            Hermetic.Peer.Inbox,
            Hermetic.Peer.Writer,
            Hermetic.Peer.Supervisor,
            Hermetic.Listener.Acceptor
          ] do
        {^module, bin, file} = :code.get_object_code(module)

        for _ <- 1..2 do
          :code.purge(module)
          {:module, ^module} = :code.load_binary(module, file, bin)
        end
      end

      Process.sleep(100)
      assert Process.alive?(inbox)
      assert Process.alive?(writer)
      assert Process.alive?(supervisor)
      assert Process.alive?(client_supervisor)
      assert Process.alive?(server)
      assert Process.alive?(l)
      refute_received {:hermetic, ^c_ref, :down}
      assert {:ok, :pong} = Hermetic.call(c, :ping)
      assert :ok = Hermetic.cast(c, {:slow, 0})
      assert :ok = Hermetic.sync(c)

      # And the listener still accepts.
      c2 = connect(l)
      assert up(c2)
    end

    test "a peer whose supervisor dies stops" do
      l = listen()
      c = connect(l)
      assert up(c)
      ref = Process.monitor(c)
      Process.exit(:sys.get_state(c).supervisor, :kill)
      assert_receive {:DOWN, ^ref, :process, ^c, _}, 1_000
    end
  end

  # ---- 8. timed-out syncs are forgotten ----

  describe "8. sync" do
    test "callers who stopped waiting are not kept" do
      l = listen()
      c = connect(l)
      assert up(c)
      # A cast the other side takes a while over, so a sync has to wait.
      :ok = Hermetic.cast(c, {:slow, 1_000})

      for _ <- 1..2_000, do: {:error, :timeout} = Hermetic.sync(c, 0)

      tasks = for _ <- 1..50, do: Task.async(fn -> Hermetic.sync(c, 50) end)
      assert Enum.all?(Task.await_many(tasks), &(&1 == {:error, :timeout}))

      assert Enum.count(:sys.get_state(c).core.syncs) == 0
      assert :ok = Hermetic.sync(c, 5_000)
    end
  end

  # ---- 9. backoff ----

  describe "9. backoff" do
    test "the attempt count resets only after a whole heartbeat up" do
      l = listen()
      c = connect(l, heartbeat_ms: 10_000, dead_after_ms: 30_000)
      assert up(c)
      :sys.replace_state(c, &put_in(&1.core.attempt, 7))
      send(c, :heartbeat)
      assert :sys.get_state(c).core.attempt == 7

      :sys.replace_state(c, &put_in(&1.core.up_at, &1.core.up_at - 10_000))
      send(c, :heartbeat)
      assert :sys.get_state(c).core.attempt == 0
    end

    test "wait: full jitter between the floor and the cap" do
      assert Hermetic.Backoff.wait(0, 100, 30_000, 0.0) == 100
      assert Hermetic.Backoff.wait(0, 100, 30_000, 1.0) == 100
      assert Hermetic.Backoff.wait(3, 100, 30_000, 0.0) == 100
      assert Hermetic.Backoff.wait(3, 100, 30_000, 1.0) == 800
      assert Hermetic.Backoff.wait(50, 100, 30_000, 1.0) == 30_000
      assert Hermetic.Backoff.wait(50, 100, 30_000, 0.5) == 15_050
    end

    test "reset?: up for a whole heartbeat" do
      refute Hermetic.Backoff.reset?(nil, 100, 10)
      refute Hermetic.Backoff.reset?(95, 100, 10)
      assert Hermetic.Backoff.reset?(90, 100, 10)
      assert Hermetic.Backoff.reset?(0, 100, 10)
    end

    use ExUnitProperties

    property "a wait is never under the floor nor over the cap" do
      check all(
              attempt <- StreamData.integer(0..100),
              min <- StreamData.integer(1..10_000),
              extra <- StreamData.integer(0..100_000),
              rand <- StreamData.float(min: 0.0, max: 1.0)
            ) do
        max = min + extra
        wait = Hermetic.Backoff.wait(attempt, min, max, rand)
        cap = min(max, min * Integer.pow(2, min(attempt, 20)))
        assert is_integer(wait)
        assert wait >= min and wait <= cap
      end
    end
  end

  # ---- 10. idle peers let big frames go ----

  describe "10. memory" do
    test "idle peers do not hold the big frames they handled" do
      l = listen(max_frame_bytes: 2_100_000)
      clients = for _ <- 1..4, do: connect(l, max_frame_bytes: 2_100_000, hibernate_after: 200)
      assert Enum.all?(clients, &up/1)

      for c <- clients, do: :ok = Hermetic.cast(c, {:blob, :crypto.strong_rand_bytes(1_500_000)})
      for c <- clients, do: :ok = Hermetic.sync(c)
      Process.sleep(800)

      servers = server_peers(l)
      inboxes = for s <- servers, do: :sys.get_state(s).inbox
      held = Enum.sum(for p <- servers ++ clients ++ inboxes, do: binaries(p))
      assert held < 1_500_000, "#{held} bytes of binaries still referenced"
    end
  end

  defp binaries(pid) do
    case Process.info(pid, :binary) do
      {:binary, bins} -> bins |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      nil -> 0
    end
  end

  # ---- 11. handler failures are logged once a connection ----

  describe "11. logging a peer can drive" do
    test "50 raising calls, bad replies or raising casts: one line each connection" do
      for {what, line} <- [
            boom: "raised",
            lie: "reply that is not plain data",
            crash: "raised"
          ] do
        l = listen()
        c = connect(l)
        assert up(c)

        log =
          capture_log(fn ->
            for _ <- 1..50 do
              case what do
                :crash -> :ok = Hermetic.cast(c, :crash)
                call -> {:error, _} = Hermetic.call(c, call)
              end
            end

            :ok = Hermetic.sync(c)
            Process.sleep(100)
          end)

        lines = log |> String.split("\n") |> Enum.count(&(&1 =~ line and &1 =~ "[error]"))
        assert lines == 1, "#{what}: #{lines} lines\n#{log}"
      end
    end
  end

  # ---- 12. the listener API never exits ----

  describe "12. a listener that is gone" do
    test "peers, whereis, port and broadcast answer, and stop/1 stops either" do
      l = listen()
      c = connect(l)
      assert up(c)
      assert :ok = Hermetic.stop(c)
      refute Process.alive?(c)
      assert :ok = Hermetic.stop(c)

      assert :ok = Hermetic.stop(l)
      refute Process.alive?(l)

      assert Hermetic.peers(l) == []
      assert Hermetic.whereis(l, :anyone) == nil
      assert Hermetic.address(l) == nil
      assert Hermetic.broadcast(l, :ping) == {:error, :disconnected}
      assert :ok = Hermetic.stop(l)
    end
  end

  # An option taken and ignored looks like a setting that is in force.
  test "an option only the other side reads is refused at start" do
    Process.flag(:trap_exit, true)
    secret = String.duplicate("s", 32)

    assert %ArgumentError{message: "max_peers: is not an option of a client"} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect(
                 protocol: "greeting",
                 host: "127.0.0.1",
                 port: 1,
                 hello: %{id: "runner"},
                 secret: secret,
                 max_peers: 10
               )
             end)

    assert %ArgumentError{message: "backoff_ms: is not an option of a listener"} =
             assert_raise(ArgumentError, fn ->
               Hermetic.listen(
                 protocol: "greeting",
                 handler: Hermetic.Test.Greeter,
                 port: 0,
                 hello: %{site: "here"},
                 secret: secret,
                 backoff_ms: {1, 2}
               )
             end)
  end
end
