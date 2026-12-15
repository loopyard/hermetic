defmodule Hermetic.Lifecycle.Contract do
  use Hermetic.Contract, name: :review

  hello([id: {:string, max: 16}], from: :client)

  call(:ask, [n: :integer, ms: {:integer, min: 0, max: 10_000}],
    from: :server,
    reply: [echo: [n: :integer]]
  )

  call(:linked_crash, [], from: :client, reply: [done: []])
  call(:grant, [host: {:string, max: 64}], from: :client, reply: [granted: [n: :integer]])
  cast(:die, [], from: :client)
  cast(:note, [text: :string], from: :client)
end

defmodule Hermetic.Lifecycle.Handlers do
  @moduledoc false
  def ask(n, ms, peer) do
    if pid = peer.assigns[:test], do: send(pid, {:asked, n})
    Process.sleep(ms)
    {:echo, n}
  end

  # A handler that uses a linked helper which crashes (Task.async, a
  # linked GenServer, ...). The exit signal kills the handler process.
  def linked_crash do
    spawn_link(fn -> exit(:helper_crashed) end)
    Process.sleep(:infinity)
  end

  def grant(host), do: {:granted, byte_size(host)}

  # A cast handler that ends its own process in a way try/catch cannot see.
  def die, do: Process.exit(self(), :kill)

  def note(text, peer), do: if(pid = peer.assigns[:test], do: send(pid, {:noted, text}))
end

defmodule Hermetic.Lifecycle.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Lifecycle.Contract, role: :server
  call(:linked_crash, Hermetic.Lifecycle.Handlers, :linked_crash)
  call(:grant, Hermetic.Lifecycle.Handlers, :grant)
  cast(:die, Hermetic.Lifecycle.Handlers, :die)
  cast(:note, Hermetic.Lifecycle.Handlers, :note, peer: true)
end

defmodule Hermetic.Lifecycle.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Lifecycle.Contract, role: :client
  call(:ask, Hermetic.Lifecycle.Handlers, :ask, peer: true)
end

defmodule Hermetic.LifecycleTest do
  @moduledoc """
  A peer's life across reconnects, stops and crashes: every answer
  reaches the call it answers and no other, every caller is answered,
  every watcher hears every end, and nothing is left running. Each test
  here was a bug, found by reviewing the peer for races, and fails
  without its fix.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Lifecycle.{Contract, ServerRouter, ClientRouter}
  alias Hermetic.Test.{V1, Proxy}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {10, 30}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp listen(opts \\ []) do
    test = self()

    opts =
      Keyword.merge(
        [
          contract: Contract,
          router: ServerRouter,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn h -> {:ok, h[:id] || make_ref(), %{test: test}} end
        ] ++ @fast_listener,
        opts
      )

    listener = start_supervised!({Hermetic.Listener, opts}, id: make_ref())
    {listener, Hermetic.address(listener)}
  end

  defp connect(port, opts \\ []) do
    opts =
      Keyword.merge(
        [
          contract: Contract,
          router: ClientRouter,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          hello: %{id: "c"},
          assigns: %{test: self()}
        ] ++ @fast,
        opts
      )

    peer = start_supervised!({Hermetic.Peer, opts}, id: make_ref())
    assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
    peer
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  # ---------------------------------------------------------------------

  test "an answer from a handler started on the old connection is not sent on the new one" do
    {listener, port} = listen()
    proxy = start_supervised!({Proxy, to: port})
    _client = connect(Proxy.port(proxy))

    old = Hermetic.Test.Listening.whereis(listener, "c")
    first = Task.async(fn -> Hermetic.call(old, {:ask, 1, 600}, 3_000) end)
    assert_receive {:asked, 1}, 1_000

    # The connection drops while the client's handler for ref 0 is still running.
    Proxy.cut(proxy)
    assert {:error, :interrupted} = Task.await(first)

    assert eventually(fn ->
             new = Hermetic.whereis(listener, "c")
             is_pid(new) and new != old
           end)

    new = Hermetic.Test.Listening.whereis(listener, "c")
    # The new server peer numbers its calls from 0 again.
    assert {:ok, {:echo, 2}} = Hermetic.call(new, {:ask, 2, 1_500}, 3_000)
  end

  test "a call whose handler is killed by a linked exit is answered at once, not left to time out" do
    {_listener, port} = listen()
    client = connect(port)

    {micros, result} =
      :timer.tc(fn -> Hermetic.call(client, :linked_crash, 2_000) end)

    assert result == {:error, :raised}
    assert micros < 1_000_000
  end

  test "a cast handler that kills the inbox does not leave the peer with a dead inbox" do
    {listener, port} = listen()
    client = connect(port)
    server = Hermetic.Test.Listening.whereis(listener, "c")
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    ref = Process.monitor(server)
    :ok = Hermetic.cast(client, :die)

    # Without its inbox the connection can't go on: the server peer ends
    # it cleanly (not with a crash), and the client comes back by itself.
    assert_receive {:DOWN, ^ref, :process, ^server, reason}, 1_000
    assert reason in [:normal, :shutdown]
    assert_receive {:hermetic, ^client_ref, :down}, 1_000
    assert_receive {:hermetic, ^client_ref, :up}, 2_000

    :ok = Hermetic.cast(client, {:note, "after"})
    assert_receive {:noted, "after"}, 500
  end

  test "call with timeout :infinity answers rather than raising" do
    {_listener, port} = listen()
    client = connect(port)
    assert {:ok, {:granted, 1}} = Hermetic.call(client, {:grant, "a"}, :infinity)
  end

  test "a bad timeout raises in the caller, and never reaches the peer" do
    {_listener, port} = listen()
    client = connect(port)
    ref = Process.monitor(client)

    for bad <- [-1, 1.5, :forever] do
      assert_raise ArgumentError, ~r/timeout must be/, fn -> Hermetic.call(client, :x, bad) end
      assert_raise ArgumentError, ~r/timeout must be/, fn -> Hermetic.cast(client, :x, bad) end
      assert_raise ArgumentError, ~r/timeout must be/, fn -> Hermetic.sync(client, bad) end
    end

    refute_receive {:DOWN, ^ref, _, _, _}, 300
  end

  # A server that completes the handshake then never reads again, so the
  # client's kernel send buffer fills.
  defp deaf_server do
    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(l)

    spawn_link(fn ->
      {:ok, s} = :gen_tcp.accept(l)
      :ok = Hermetic.Test.Wire.welcome(s)
      :ok = Hermetic.Test.Wire.send_term(s, Hermetic.Test.Wire.ready())
      Process.sleep(:infinity)
    end)

    port
  end

  defp flood(peer) do
    big = String.duplicate("x", 60_000)

    spawn_link(fn ->
      Stream.repeatedly(fn -> Hermetic.cast(peer, {:note, big}) end)
      |> Enum.take_while(&(&1 == :ok))
    end)
  end

  test "a peer whose writes block on a reader that stopped reading is still declared dead after dead_after" do
    port = deaf_server()
    client = connect(port, dead_after_ms: 400, heartbeat_ms: 100)
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    flood(client)
    # Silence alone should bring it down by ~500 ms. The peer is stuck in
    # gen_tcp.send (no send_timeout), so the heartbeat never runs.
    assert_receive {:hermetic, ^client_ref, :down}, 3_000
  end

  test "info/1 and monitor/1 keep their return types when the peer is slow to answer" do
    port = deaf_server()
    client = connect(port, dead_after_ms: 60_000)
    flood(client)
    Process.sleep(500)

    assert {:ok, %{}} = Hermetic.info(client)
    Hermetic.watch(client)
  end

  test "watchers are told :down when the peer stops while up" do
    {_listener, port} = listen()
    client = connect(port)
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    GenServer.stop(client, :shutdown)
    assert_receive {:hermetic, ^client_ref, :down}, 500
  end

  test "stopping a peer normally does not leak its inbox process" do
    {_listener, port} = listen()
    client = connect(port)
    inbox = :sys.get_state(client).inbox
    assert Process.alive?(inbox)

    GenServer.stop(client, :normal)
    Process.sleep(100)
    refute Process.alive?(inbox)
  end

  # ---- TLS ----

  defp tls_config do
    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: {:rsa, 2048, 17}],
          intermediates: [],
          peer: [key: {:rsa, 2048, 17}]
        },
        client_chain: %{
          root: [key: {:rsa, 2048, 17}],
          intermediates: [],
          peer: [key: {:rsa, 2048, 17}]
        }
      })

    {server, Keyword.merge(client, verify: :verify_none)}
  end

  test "one idle TCP connection to a TLS listener does not stop it accepting others" do
    {server_tls, client_tls} = tls_config()

    {_listener, port} =
      listen(
        contract: V1,
        router: Hermetic.Test.ServerRouter,
        transport: :tls,
        socket: server_tls
      )

    # Opens TCP and never starts the TLS handshake.
    {:ok, _idle} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    Process.sleep(50)

    opts = [
      contract: V1,
      router: Hermetic.Test.ClientRouter,
      host: "127.0.0.1",
      port: port,
      transport: :tls,
      # It checks no certificate (verify_none): what this is about is the
      # idle connection, not who answers.
      anyone: true,
      socket: client_tls,
      assigns: %{test: self()}
    ]

    peer = start_supervised!({Hermetic.Peer, opts ++ @fast}, id: make_ref())
    assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end, 100)
  end
end
