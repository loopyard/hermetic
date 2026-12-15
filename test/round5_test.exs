defmodule Hermetic.Round5.Contract do
  use Hermetic.Contract, name: :round5

  hello([id: {:string, max: 32}], from: :client)

  call(:quick, [], from: :client, reply: [done: []])
  cast(:note, [], from: :server)
end

defmodule Hermetic.Round5.Handlers do
  @moduledoc false
  def quick, do: :done
  def note, do: :ok
end

defmodule Hermetic.Round5.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Round5.Contract, role: :server
  call(:quick, Hermetic.Round5.Handlers, :quick)
end

defmodule Hermetic.Round5.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Round5.Contract, role: :client
  cast(:note, Hermetic.Round5.Handlers, :note)
end

defmodule Hermetic.Round5Test do
  @moduledoc """
  Round five: the round-four changes (3b95736) attacked. The client
  instance token and the listener's `retired` map, the cast inbox reaped
  with the handlers, backoff reset on a heartbeat, the encrypted child
  specs of round four (removed since: a secret is now given as a
  function), :local held by the socket file's own identity, and the
  memory Listen registry holding its owner.

  Four of these failed at 3b95736; each says the scenario, the impact,
  a severity and the fix, and now holds it. The rest are attacks that failed, kept so
  they stay failed.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Transport
  alias Hermetic.Round5.{Contract, ClientRouter}

  @secret "round5-secret-0123456789-abcdefghijklmnop"
  @fast [heartbeat_ms: 100, dead_after_ms: 1_000, backoff_ms: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp address, do: {:round5, make_ref()}

  defp server(extra) do
    extra ++
      [
        contract: Contract,
        router: Hermetic.Round5.ServerRouter,
        secret: @secret,
        authenticate: fn hello -> {:ok, hello.id, %{}} end
      ] ++ @fast_listener
  end

  defp client(extra),
    do:
      extra ++
        [contract: Contract, router: ClientRouter, hello: %{id: "c"}, secret: @secret] ++ @fast

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-r5-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # =====================================================================
  # The client instance token
  # =====================================================================

  describe "instance token" do
    # Scenario: a client's network changes under it (a phone moving from
    # Wi-Fi to cellular, a NAT timing out, a laptop waking): the client
    # hears nothing for dead_after and dials again, while its server peer,
    # on a half-open socket, hasn't noticed yet. The new connection is
    # from the same run, with the same instance, and replaces the stale
    # one; the listener puts that instance in `retired` for the id, the
    # very instance now connected. The next time this connection drops,
    # for any reason (a server peer that crashes, a second blip, an idle
    # timeout), the client dials again and is refused :replaced, and
    # stops for good, with nothing else holding its id.
    # Impact: a legitimate client is shut out after its second ordinary
    # network change, until the application restarts it. For clients
    # that roam (the case the half-open path exists for), this is the
    # common path, not an edge. "A server is its key, not its address"
    # clients go dark silently: status :replaced, no reconnects.
    # Severity: high.
    # Fix: in register, don't retire an old connection whose instance is
    # the newcomer's own (a run replacing its stale self is a reconnect,
    # not a replacement); and refuse only if the instance is retired *and*
    # isn't the one now registered under the id.
    test "a client that reconnected over its own stale connection still reconnects next time" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)
      [{"c", stale}] = Hermetic.Test.Listening.peers(listener)

      # First blip: the server end goes quiet (half-open); the client hears
      # nothing for dead_after and dials again, over its stale connection.
      :erlang.suspend_process(stale)

      assert eventually(fn ->
               match?([{"c", p}] when p != stale, Hermetic.peers(listener)) and up?(c)
             end)

      [{"c", second}] = Hermetic.Test.Listening.peers(listener)
      :erlang.resume_process(stale)
      assert eventually(fn -> not Process.alive?(stale) end)

      # Second drop: the server peer goes (crash, restart, idle timeout).
      Process.exit(second, :kill)

      back =
        eventually(fn ->
          match?([{"c", p}] when p not in [stale, second], Hermetic.peers(listener)) and up?(c)
        end)

      assert back,
             "after its second drop the client is #{inspect(Hermetic.Test.Peers.info(c).status)}, " <>
               "the listener holds #{inspect(Hermetic.peers(listener))}"
    end

    # Scenario: every replacement puts the old instance in `retired` under
    # its id, and nothing ever takes it out: not when the id's connection
    # goes, not after any time. Ids are whatever `authenticate:` makes
    # them: a device id, a session, a user. Each id that was ever replaced
    # once (two connections at a time, a reconnect over a stale
    # connection as above) holds an entry for the listener's life.
    # Impact: the listener's state grows with every id ever seen twice,
    # without bound, over a long-lived server with churning clients; one
    # client holding the secret can grow it at will, 2 connections per
    # new id it makes up (where authenticate takes ids from the hello).
    # It is copied on every handle_call, so :sys.get_state, crash
    # reports and GC get slower with it.
    # Severity: low.
    # Fix: drop `retired[id]` when the id's last connection goes (in the
    # :DOWN handler, when ids[id] is removed): with nobody under the id,
    # there's no one for a returning stale run to evict; or keep it for a
    # bounded time (dead_after plus send_timeout) and expire it.
    test "retired doesn't keep an entry for ids nobody is connected under" do
      # Since round 6 an id's replaced runs are kept for a grace period
      # (dead_after + heartbeat) after it goes, then forgotten.
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          server(transport: :memory, address: at, dead_after_ms: 300, heartbeat_ms: 100)
        )

      for i <- 1..50 do
        hello = %{id: "id#{i}"}
        {:ok, a} = Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: hello))
        assert eventually(fn -> up?(a) end)
        {:ok, b} = Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: hello))
        assert eventually(fn -> up?(b) end)
        GenServer.stop(a)
        GenServer.stop(b)
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      assert eventually(fn -> Hermetic.Test.Listening.state(listener).retired == %{} end)
      retired = Hermetic.Test.Listening.state(listener).retired

      assert map_size(retired) == 0,
             "with nobody connected the listener still holds #{map_size(retired)} retired ids"
    end

    test "a client restarted by its supervisor (a new run) reconnects and wins its id back" do
      Process.flag(:trap_exit, true)
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))

      {:ok, sup} =
        Supervisor.start_link(
          [Hermetic.Peer.child_spec(client(transport: :memory, address: at, id: :a))],
          strategy: :one_for_one
        )

      [{:a, a, _, _}] = Supervisor.which_children(sup)
      assert eventually(fn -> up?(a) end)

      {:ok, b} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(b) end)
      assert eventually(fn -> Hermetic.Test.Peers.info(a).status == :replaced end)

      # A crashes and is restarted: a new run, a new instance.
      Process.exit(a, :kill)

      assert eventually(fn ->
               match?([{:a, p, _, _}] when is_pid(p) and p != a, Supervisor.which_children(sup))
             end)

      [{:a, a2, _, _}] = Supervisor.which_children(sup)
      assert eventually(fn -> up?(a2) end)
      assert eventually(fn -> Hermetic.Test.Peers.info(b).status == :replaced end)
      assert eventually(fn -> [{"c", _}] = Hermetic.peers(listener) end)
      Supervisor.stop(sup)
    end

    test "a client that dropped cleanly (no stale connection) reconnects again and again" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)

      for _ <- 1..5 do
        [{"c", s}] = Hermetic.Test.Listening.peers(listener)
        Process.exit(s, :kill)

        assert eventually(fn ->
                 match?([{"c", p}] when p != s, Hermetic.peers(listener)) and up?(c)
               end)
      end

      assert {:ok, :done} = Hermetic.call(c, :quick)
    end

    # Scenario: a client that missed being told it was replaced dials
    # again and is refused :replaced (round 4). It handles that in
    # handle_info({:not_connected, _, {:refused, :replaced}}) with
    # down(state, :replaced); but down/2 tells watchers and emits
    # telemetry only `if state.status == :up`, and a client dialing is
    # :down. So its status turns to :replaced (for good: it never dials
    # again) and nobody hears: a watcher last heard :down, and waits for
    # an :up that never comes; [:hermetic, :connection] has no :replaced
    # event.
    # Impact: the application can't tell a client that has stopped for
    # good from one still reconnecting; nothing restarts it or reports
    # it. Silent permanent loss of a connection.
    # Severity: medium.
    # Fix: in that clause, tell watchers :replaced and emit the
    # connection event (reason :replaced) even though the connection was
    # down: a change of status is what watchers hear, not only up -> x.
    test "a client refused :replaced on a redial tells its watchers so" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, backoff_ms: {300, 300}))

      assert eventually(fn -> up?(c) end)
      c_ref = Hermetic.watch(c)
      assert_receive {:hermetic, ^c_ref, :up}

      [{"c", s}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(s, :kill)
      assert_receive {:hermetic, ^c_ref, :down}, 2_000

      # As if this run had been replaced and missed the frame (a stuck
      # send, a lost frame): its instance is retired for its id, which a
      # newer connection holds. Planted after the kill, since an id's
      # connection going clears what was retired for it.
      instance = :sys.get_state(c).instance

      Hermetic.Test.Listening.replace_state(
        listener,
        &%{&1 | retired: Map.put(&1.retired, "c", [instance])}
      )

      assert eventually(fn -> Hermetic.Test.Peers.info(c).status == :replaced end)

      assert_receive {:hermetic, ^c_ref, :replaced},
                     500,
                     "the client stopped for good (status :replaced) and its watcher heard nothing"
    end

    test "a replaced server peer goes down as :replaced, never as its reaped inbox" do
      at = address()
      test = self()
      handler = {:round5, make_ref()}

      :telemetry.attach(
        handler,
        [:hermetic, :connection, :down],
        # Only this contract's: a peer another test left behind can still
        # be going down while this one runs.
        fn
          _, _, %{name: name} = meta, _ when name in [:round5, "round5"] ->
            send(test, {:down, meta.reason})

          _, _, _, _ ->
            :ok
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))

      peers =
        for _ <- 1..40 do
          {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
          assert eventually(fn -> up?(c) end)
          c
        end

      Process.sleep(200)

      reasons =
        for _ <- 1..39 do
          assert_receive {:down, reason}, 1_000
          reason
        end

      refute_receive {:down, _}, 100

      assert Enum.all?(reasons, &(&1 == :replaced)),
             "down reasons: #{inspect(Enum.uniq(reasons))}"

      assert [{"c", _}] = Hermetic.Test.Listening.peers(listener)
      assert up?(List.last(peers))
    end
  end

  # =====================================================================
  # Backoff
  # =====================================================================

  describe "backoff" do
    test "a long-lived client that drops once is back within the shortest wait or so" do
      at = address()

      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))

      # A long outage first, so attempt climbs; then a long healthy stretch.
      {:ok, c} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: {:round5, :nowhere}, backoff_ms: {10, 200})
        )

      Process.sleep(600)
      assert :sys.get_state(c).core.attempt > 3
      GenServer.stop(c)

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, backoff_ms: {50, 5_000}))

      assert eventually(fn -> up?(c) end)
      Process.sleep(500)
      assert :sys.get_state(c).core.attempt == 0

      [{"c", s}] = Hermetic.Test.Listening.peers(listener)
      started = System.monotonic_time(:millisecond)
      Process.exit(s, :kill)
      assert eventually(fn -> match?([{"c", p}] when p != s, Hermetic.peers(listener)) end)
      took = System.monotonic_time(:millisecond) - started
      assert took < 400, "back after #{took} ms with backoff {50, 5_000}"
    end
  end

  # =====================================================================
  # A secret given as a function, printed by Erlang
  # =====================================================================

  describe "a secret given as a function" do
    test "Elixir's inspect, child specs and which_children show no secret" do
      at = address()

      {:ok, sup} =
        Supervisor.start_link(
          [
            {Hermetic.Listener,
             server(transport: :memory, address: at, secret: fn -> @secret end)}
          ],
          strategy: :one_for_one
        )

      [{_, l, _, _}] = Supervisor.which_children(sup)
      {:ok, spec} = :supervisor.get_childspec(sup, Hermetic.Listener)
      refute inspect(spec, limit: :infinity, printable_limit: :infinity) =~ @secret
      refute inspect(Supervisor.which_children(sup)) =~ @secret
      refute inspect(:sys.get_status(l), limit: :infinity, printable_limit: :infinity) =~ @secret
      Supervisor.stop(sup)
    end

    # Scenario: Elixir's Logger translates every OTP report before any
    # handler sees it, but anything that prints with Erlang's ~p (an
    # Erlang shell, a remote console with `:io.format/2`, observer's
    # state tab, recon, an Erlang application's own logger formatter)
    # prints a term as it is. The supervisor above a listener or a client
    # holds its options in its child spec, so `sys:get_status/1` of that
    # supervisor, printed so, shows whatever the options hold.
    # Impact: the shared secret in operator tooling output and in any
    # non-Elixir formatted report or dump of the supervisor's state. Not
    # the logs of a plain Elixir app (its translator runs first).
    # (erl_crash.dump holds every process's heap and can't be helped.)
    # Severity: low.
    # Then: round four encrypted the options under a key the BEAM kept
    # (`Hermetic.Sealed`), and ~p printed the ciphertext's struct.
    # Now (#34): nothing is encrypted. A `secret:` given as a function or
    # `{m, f, a}` is what the child spec holds, ~p prints that, and the
    # process that needs the secret calls it in its init/1.
    test "an Erlang-printed sys:get_status of the supervisor shows no secret" do
      at = address()

      {:ok, sup} =
        Supervisor.start_link(
          [
            {Hermetic.Listener,
             server(transport: :memory, address: at, secret: fn -> @secret end)},
            Hermetic.Peer.child_spec(
              client(transport: :memory, address: at, id: :client, secret: fn -> @secret end)
            )
          ],
          strategy: :one_for_one
        )

      printed = IO.chardata_to_string(:io_lib.format(~c"~p", [:sys.get_status(sup)]))
      Supervisor.stop(sup)

      refute printed =~ @secret,
             "printed with ~p, the supervisor's status holds the secret:\n" <>
               String.slice(printed, 0, 600)
    end
  end

  # =====================================================================
  # :local
  # =====================================================================

  describe "local" do
    test "a listener killed outright is restarted by its supervisor at the same path" do
      Process.flag(:trap_exit, true)
      path = Path.join(private_dir(), "s.sock")

      {:ok, sup} =
        Supervisor.start_link([{Hermetic.Listener, server(transport: :local, path: path)}],
          strategy: :one_for_one,
          max_restarts: 3,
          max_seconds: 5
        )

      capture_log(fn ->
        for _ <- 1..3 do
          [{_, l, _, _}] = Supervisor.which_children(sup)
          Process.exit(l, :kill)

          assert eventually(fn ->
                   Process.alive?(sup) and
                     match?(
                       [{_, p, _, _}] when is_pid(p) and p != l,
                       Supervisor.which_children(sup)
                     )
                 end)
        end
      end)

      {:ok, c} = Hermetic.Peer.start_link(client(transport: :local, path: path))
      assert eventually(fn -> up?(c) end)
      Supervisor.stop(sup)
    end

    test "a socket file swapped for a regular file: the next listener refuses it, never removes it" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")
      {:ok, l} = Transport.listen(:local, 0, path: path)
      File.rm!(path)
      File.write!(path, "precious")

      assert {:error, {:not_a_socket, _}} = Transport.listen(:local, 0, path: path)
      Transport.unlisten(l)
      assert File.read!(path) == "precious"
    end

    test "unlisten racing a new claim of the same path: the newcomer's socket survives" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")

      for _ <- 1..30 do
        {:ok, a} = Transport.listen(:local, 0, path: path)
        test = self()

        claimer =
          spawn(fn ->
            result = retry_listen(path, 50)
            send(test, {:claimed, result})
            receive do: (:stop -> :ok)
          end)

        Transport.unlisten(a)
        assert_receive {:claimed, {:ok, _b}}, 2_000
        assert File.exists?(path), "the newcomer's socket file was removed"
        send(claimer, :stop)
        assert eventually(fn -> not Process.alive?(claimer) end)
        File.rm(path)
      end
    end
  end

  defp retry_listen(path, 0), do: Transport.listen(:local, 0, path: path)

  defp retry_listen(path, n) do
    case Transport.listen(:local, 0, path: path) do
      {:ok, _} = ok ->
        ok

      _ ->
        Process.sleep(1)
        retry_listen(path, n - 1)
    end
  end

  # =====================================================================
  # Memory addresses
  # =====================================================================

  describe "memory" do
    test "a live listener's address: refused at once, and never taken" do
      at = address()
      {:ok, l} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      Process.flag(:trap_exit, true)

      {took, result} =
        :timer.tc(fn -> Hermetic.Listener.start_link(server(transport: :memory, address: at)) end)

      assert {:error, _} = result
      assert took < 100_000, "an honest :eaddrinuse took #{div(took, 1000)} ms"
      assert Process.alive?(l)
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end)
    end
  end
end
