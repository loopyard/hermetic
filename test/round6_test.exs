defmodule Hermetic.Round6.Contract do
  use Hermetic.Contract, name: :round6

  hello([id: {:string, max: 32}], from: :client)

  call(:quick, [], from: :client, reply: [done: []])
  cast(:blob, [data: {:string, max: 600_000}], from: :server)
end

defmodule Hermetic.Round6.Handlers do
  @moduledoc false
  def quick, do: :done
  def blob(_data), do: :ok
end

defmodule Hermetic.Round6.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Round6.Contract, role: :server
  call(:quick, Hermetic.Round6.Handlers, :quick)
end

defmodule Hermetic.Round6.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Round6.Contract, role: :client
  cast(:blob, Hermetic.Round6.Handlers, :blob)
end

defmodule Hermetic.Round6Test do
  @moduledoc """
  Round six: the round-five changes (ae77341) attacked. `Hermetic.Sealed`
  encrypted under a per-BEAM key, the listener's `retired` map (not
  retiring a run's own stale connection, forgotten with the id's
  connection), and a client refused `:replaced` while redialing telling
  its watchers. Plus one more look at the handshake's refusals.

  Four of these failed at ae77341; each says the scenario, the impact,
  a severity and the fix, and now holds it. The rest are attacks that failed, kept so
  they stay failed.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Round6.{Contract, ClientRouter}

  @secret "round6-secret-0123456789-abcdefghijklmnop"
  @fast [heartbeat: 100, dead_after: 1_500, backoff: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff)

  defp address, do: {:round6, make_ref()}

  defp server(extra) do
    extra ++
      [
        contract: Contract,
        router: Hermetic.Round6.ServerRouter,
        secret: @secret,
        authenticate: fn hello -> {:ok, hello.id, %{}} end
      ] ++ @fast_listener
  end

  defp client(extra),
    do:
      extra ++
        [contract: Contract, router: ClientRouter, hello: %{id: "x"}, secret: @secret] ++ @fast

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.info(peer).status == :up

  # A's server peer stuck in a send (as round 4): A stops reading and the
  # server casts more than its end holds, so the :replaced frame never
  # reaches A. A is "frozen": a GC pause, a suspended VM, a laptop lid.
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
  # The handshake: a refusal from a server that has proven nothing
  # =====================================================================

  describe "refused :replaced" do
    # Scenario: the client's first read is `welcomed/2`, which takes
    # either a welcome or `{:refused, reason}` from the server before the
    # server has proven anything. Round 4 made `{:refused, :replaced}`
    # terminal: the client goes to status :replaced and never dials
    # again. So anyone who can answer the client's dial (the first
    # adversary in docs/security.md: "pretend to be a server a client
    # might dial", e.g. a process that grabs the port on loopback while
    # the real server restarts, a spoofed name on the private network,
    # an address taken over) sends one unauthenticated 20-byte frame and
    # the client stops for good, needing no secret. A legitimate server
    # only ever refuses :replaced after the client's proof, from
    # register/4, never in place of its welcome.
    # Impact: permanent, silent-to-the-network denial of service of any
    # client, by a stranger, with one frame, over every transport
    # (over TLS, by whoever holds a certificate the client accepts).
    # Contradicts security.md ("Hermetic is built to make them useless").
    # Severity: high.
    # Fix: in `welcomed/2`, treat a pre-welcome refusal as an ordinary
    # failure to connect (retry), never `{:refused, :replaced}`; honour
    # :replaced only after the server's proof, and better, MAC it like
    # :ready (`{:refused, :replaced, mac(secret, :refused, transcript,
    # "replaced")}`) so it can't be injected on plain TCP either.
    test "a stranger answering the dial with {:refused, :replaced} doesn't stop the client for good" do
      {:ok, fake} =
        :gen_tcp.listen(0, [
          :binary,
          packet: 4,
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        ])

      {:ok, port} = :inet.port(fake)
      test = self()

      stranger =
        spawn(fn ->
          {:ok, s} = :gen_tcp.accept(fake)
          {:ok, _hello} = :gen_tcp.recv(s, 0, 2_000)
          :ok = :gen_tcp.send(s, :erlang.term_to_binary({:refused, :replaced}))
          send(test, :refused_it)
          :gen_tcp.close(s)
        end)

      {:ok, c} =
        Hermetic.Peer.start_link(
          client(transport: :tcp, anyone: true, host: "127.0.0.1", port: port)
        )

      assert_receive :refused_it, 2_000
      Process.sleep(100)
      Process.exit(stranger, :kill)
      :gen_tcp.close(fake)

      # The real server comes (back) on its port.
      {:ok, _listener} =
        Hermetic.Listener.start_link(server(transport: :tcp, anyone: true, port: port))

      assert eventually(fn -> up?(c) end),
             "one unauthenticated frame stopped the client for good: status " <>
               inspect(Hermetic.info(c).status)
    end
  end

  # =====================================================================
  # The listener's `retired` map
  # =====================================================================

  describe "retired" do
    # Scenario: A (frozen, missed the :replaced frame) is replaced by B;
    # retired["x"] = A. Round 5 then forgets retired["x"] whenever the
    # id's current connection goes. B has one ordinary blip (its server
    # peer drops: a crash, an idle timeout, a network change) and
    # reconnects at once: retired["x"] is gone. A thaws, sees its socket
    # closed, redials, isn't retired any more, and replaces B; B is told
    # :replaced and stops for good. Exactly round 4's "a frozen client
    # comes back and evicts its replacement", reopened by one blip of the
    # replacement.
    # Impact: the healthy, newest run is shut out until its application
    # restarts it, and the stale run holds the id. Needs only a frozen
    # client plus one reconnect of its replacement during the freeze.
    # Severity: medium.
    # Fix: don't forget retired[id] the moment the id's connection goes.
    # Keep it until the id has had no connection for a grace period
    # (e.g. dead_after + heartbeat, by a timer that checks the id is
    # still unconnected), or keep it with the id's newest instance: a
    # newcomer that is neither the current nor a newer instance is
    # refused. Memory stays bounded by ids connected or recently so.
    test "a frozen client doesn't evict its replacement after the replacement reconnects once" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, a} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(a) end)
      [{"x", server_a}] = Hermetic.Test.Listening.peers(listener)
      stall(a, server_a)

      {:ok, b} = Hermetic.Peer.start_link(client(transport: :memory, address: at))

      assert eventually(fn ->
               up?(b) and Hermetic.whereis(listener, "x") not in [nil, server_a]
             end)

      server_b = Hermetic.Test.Listening.whereis(listener, "x")

      # B's blip: its server peer goes, and B is back at once.
      Process.exit(server_b, :kill)

      assert eventually(fn ->
               up?(b) and Hermetic.whereis(listener, "x") not in [nil, server_a, server_b]
             end)

      server_b2 = Hermetic.Test.Listening.whereis(listener, "x")

      # A thaws after its server peer's send has timed out.
      Process.sleep(2_000)
      :erlang.resume_process(a)
      Process.sleep(1_500)

      assert up?(b) and Hermetic.whereis(listener, "x") == server_b2,
             "the replacement is #{inspect(Hermetic.info(b).status)}; " <>
               "the frozen client is #{inspect(Hermetic.info(a).status)}"
    end

    # Scenario: `retired` holds one instance per id, the last one
    # replaced. A (frozen) is replaced by B (retired = A); C, a newer run
    # with the same id, replaces B (retired = B). A thaws, redials, isn't
    # the retired instance, and replaces C, which stops for good.
    # Impact: as above: the newest run is shut out, the stalest holds the
    # id. Needs two replacements during one freeze.
    # Severity: low.
    # Fix: retired[id] as every instance replaced while the id stays
    # connected (a set, cleared as above), not only the last.
    test "a frozen client doesn't come back after two replacements" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, a} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(a) end)
      [{"x", server_a}] = Hermetic.Test.Listening.peers(listener)
      stall(a, server_a)

      {:ok, b} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(b) end)
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) and Hermetic.info(b).status == :replaced end)
      server_c = Hermetic.Test.Listening.whereis(listener, "x")

      Process.sleep(2_000)
      :erlang.resume_process(a)
      Process.sleep(1_500)

      assert up?(c) and Hermetic.whereis(listener, "x") == server_c,
             "the newest run is #{inspect(Hermetic.info(c).status)}; " <>
               "the frozen client is #{inspect(Hermetic.info(a).status)}"
    end

    test "retired holds nothing once a replaced id's connections are all gone" do
      at = address()
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, a} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(a) end)
      {:ok, b} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(b) and Hermetic.info(a).status == :replaced end)
      GenServer.stop(b)
      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      assert eventually(fn -> map_size(Hermetic.Test.Listening.state(listener).retired) == 0 end)
    end
  end

  # =====================================================================
  # Refused :replaced on a redial: told once
  # =====================================================================

  describe "refused :replaced while redialing" do
    test "watchers hear :replaced once, telemetry fires once, info says :replaced" do
      at = address()
      test = self()
      handler = {:round6, make_ref()}

      :telemetry.attach(
        handler,
        [:hermetic, :connection, :replaced],
        fn _, _, meta, _ -> if meta.role == :client, do: send(test, {:replaced_event, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      {:ok, listener} = Hermetic.Listener.start_link(server(transport: :memory, address: at))

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, backoff: {300, 300}))

      assert eventually(fn -> up?(c) end)
      :ok = Hermetic.monitor(c)
      assert_receive {:hermetic, ^c, :up}
      [{"x", s}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(s, :kill)
      assert_receive {:hermetic, ^c, :down}, 2_000

      instance = :sys.get_state(c).instance

      Hermetic.Test.Listening.replace_state(
        listener,
        &%{&1 | retired: Map.put(&1.retired, "x", [instance])}
      )

      assert_receive {:hermetic, ^c, :replaced}, 2_000
      assert_receive {:replaced_event, %{reason: :replaced}}, 500
      refute_receive {:hermetic, ^c, _}, 800
      refute_receive {:replaced_event, _}, 10
      assert Hermetic.info(c).status == :replaced
      # A watcher arriving later is told how it is now.
      spawn_watcher =
        Task.async(fn ->
          :ok = Hermetic.monitor(c)
          receive(do: (m -> m))
        end)

      assert {:hermetic, ^c, :replaced} = Task.await(spawn_watcher)
      assert {:error, :disconnected} = Hermetic.call(c, :quick)
    end
  end

  # =====================================================================
  # Hermetic.Sealed under a per-BEAM key
  # =====================================================================

  describe "sealed options" do
    # Scenario: Hermetic.Application.start/2 calls Sealed.start/0, which
    # puts a fresh random key in :persistent_term every time. A child
    # spec sealed before a restart of :hermetic (an operator's
    # Application.stop/start, a release's restart_type :transient or
    # :temporary app restarted, a test helper) sits in the user's
    # supervisor; the next time that child dies, the supervisor calls
    # start_link(%Sealed{}) and open/1 decrypts under the new key:
    # garbage, binary_to_term raises ArgumentError, the start fails every
    # time, the supervisor exceeds its intensity and goes down. The same
    # failure for a spec sealed on one node and started on another (a
    # distributed supervisor such as Horde hands child specs between
    # nodes), and :persistent_term.get/1 raises for anything sealed before
    # :hermetic has started (no key yet).
    # Impact: a listener or client that can't be restarted, taking its
    # supervision tree down with it, long after the restart that caused it.
    # Severity: low (needs a restart of :hermetic, or specs moved between
    # nodes).
    # Fix: make the key once per BEAM, not per start: in start/0 (and
    # lazily in key/0) put it only if absent (`:persistent_term.get(@key,
    # nil) || put`). Specs crossing nodes can't be helped by any key
    # local to a BEAM; say so in the docs, or fail with a clear error
    # ("sealed in another BEAM") instead of ArgumentError.
    test "a listener sealed before :hermetic restarts can still be restarted by its supervisor" do
      Process.flag(:trap_exit, true)

      {:ok, sup} =
        Supervisor.start_link(
          [{Hermetic.Listener, server(transport: :tcp, anyone: true, port: 0)}],
          strategy: :one_for_one,
          max_restarts: 3
        )

      [{_, l, _, _}] = Supervisor.which_children(sup)

      :ok = Application.stop(:hermetic)
      {:ok, _} = Application.ensure_all_started(:hermetic)

      Process.exit(l, :kill)

      restarted =
        eventually(fn ->
          Process.alive?(sup) and
            match?([{_, p, _, _}] when is_pid(p) and p != l, Supervisor.which_children(sup))
        end)

      if Process.alive?(sup), do: Supervisor.stop(sup)

      assert restarted,
             "after :hermetic restarted, the supervisor couldn't start the listener again " <>
               "(supervisor alive: #{Process.alive?(sup)})"
    end

    test "each seal of the same options differs, and opens to them" do
      opts = [secret: @secret, port: 1]
      a = Hermetic.Sealed.seal(opts)
      b = Hermetic.Sealed.seal(opts)
      assert a != b
      assert Hermetic.Sealed.open(a) == opts
      refute :erlang.term_to_binary(a) =~ @secret
      refute IO.chardata_to_string(:io_lib.format(~c"~p", [a])) =~ @secret
    end
  end
end
