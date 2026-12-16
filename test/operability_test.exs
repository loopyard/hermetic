defmodule Hermetic.OperabilityTest do
  @moduledoc """
  What someone on call can see and do (issue #49): every connection a
  listener has and what each holds, the listener itself, a kick, and the
  events that say how a connection is doing.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeter, Peers}

  @fast [heartbeat_ms: 50, dead_after_ms: 2_000]

  defp listen(opts \\ [], assigns \\ %{}) do
    test = self()
    assigns = Map.merge(%{tier: :paid, test: test}, assigns)

    defaults = [
      protocol: "greeting",
      handler: Greeter,
      transport: :tcp,
      anyone: true,
      port: 0,
      authenticate: fn hello -> {:ok, hello.id, assigns} end
    ]

    listener =
      start_supervised!({Hermetic.Listener, opts ++ defaults ++ @fast}, id: make_ref())

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, id, opts \\ []) do
    defaults = [
      protocol: "greeting",
      transport: :tcp,
      anyone: true,
      host: "127.0.0.1",
      port: port,
      hello: %{id: id},
      backoff_ms: {10, 50}
    ]

    start_supervised!({Hermetic.Peer, opts ++ defaults ++ @fast}, id: make_ref())
  end

  defp until(fun, tries \\ 500) do
    case fun.() do
      v when v not in [nil, false] ->
        v

      _ when tries == 0 ->
        flunk("not within 5 seconds")

      _ ->
        Process.sleep(10)
        until(fun, tries - 1)
    end
  end

  defp up?(peer), do: Peers.info(peer).status == :up

  defp attach(events) do
    test = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, meta, _ -> send(test, {:event, event, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "a listener says what it is, and every connection it has what it holds" do
    {listener, port} = listen()
    a = dial(port, "a")
    b = dial(port, "b")
    until(fn -> length(Hermetic.peers(listener)) == 2 end)

    assert {:ok,
            %{
              address: ^port,
              link: :tcp,
              protocol: "greeting",
              peers: 2,
              handshakes: 0,
              max_peers: 1_000,
              max_peers_per_address: 1_000,
              accepted: 2,
              turned_away: 0
            }} = Hermetic.listener_info(listener)

    assert {:ok, {:you, "a", :paid}} = Hermetic.call(a, :me)
    assert :ok = Hermetic.cast(b, {:shout, "hi"})
    assert :ok = Hermetic.sync(b)

    connections = Hermetic.connections(listener)
    assert length(connections) == 2

    by_id = Map.new(connections, fn {pid, {:ok, info}} -> {info.id, Map.put(info, :pid, pid)} end)
    assert Map.keys(by_id) == ["a", "b"]

    for {_id, info} <- by_id do
      assert %{status: :up, phase: :up, role: :server, link: :tcp, connections: 1} = info
      assert info.bytes_in > 0 and info.bytes_out > 0
      assert %{casts: 1_000, bytes: _} = info.cast_window
      assert is_integer(info.up_ms)
    end

    assert Hermetic.whereis(listener, "a") == by_id["a"].pid

    # A heartbeat on, the client has a round trip.
    rtt = until(fn -> Peers.info(a).rtt_ms end)
    assert is_integer(rtt) and rtt >= 0

    # A peer too busy to answer is there, and says so; the others are not
    # held up by it.
    stuck = by_id["a"].pid
    :sys.suspend(stuck)

    try do
      {micros, connections} = :timer.tc(fn -> Hermetic.connections(listener, 200) end)
      assert {stuck, {:error, :timeout}} in connections
      assert [{_, {:ok, %{id: "b"}}}] = Enum.reject(connections, &(elem(&1, 0) == stuck))
      assert micros < 2_000_000
    after
      :sys.resume(stuck)
    end
  end

  test "nothing to say of a listener that is not running" do
    assert Hermetic.connections(:no_listener) == []
    assert Hermetic.listener_info(:no_listener) == {:error, :disconnected}
  end

  test "a kick closes one connection, and its client comes back" do
    attach([[:hermetic, :connection, :down]])
    {listener, port} = listen()
    client = dial(port, "a")
    until(fn -> Hermetic.whereis(listener, "a") end)
    ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^ref, :up}
    server = Hermetic.whereis(listener, "a")

    assert :ok = Hermetic.kick({:via, Hermetic.Listener, {listener, "a"}})

    assert_receive {:event, [:hermetic, :connection, :down], %{duration: d},
                    %{role: :server, reason: :kicked}}

    assert d > 0
    assert_receive {:hermetic, ^ref, :down}
    assert_receive {:hermetic, ^ref, :up}, 5_000
    assert %{connections: 2, last_down: :closed} = Peers.info(client)
    until(fn -> Hermetic.whereis(listener, "a") not in [nil, server] end)

    # A client kicked dials again by itself.
    assert :ok = Hermetic.kick(client)
    assert_receive {:hermetic, ^ref, :down}
    assert_receive {:hermetic, ^ref, :up}, 5_000
    assert %{connections: 3, last_down: :kicked} = Peers.info(client)

    assert Hermetic.kick(:nobody) == {:error, :disconnected}
  end

  test "an address holds no more than max_peers_per_address of the listener's peers" do
    {listener, port} = listen(max_peers_per_address: 1)
    a = dial(port, "a")
    until(fn -> up?(a) end)
    b = dial(port, "b")

    until(fn ->
      match?({:ok, %{turned_away: n}} when n >= 2, Hermetic.listener_info(listener))
    end)

    refute up?(b)
    assert {:ok, %{peers: 1, accepted: 1}} = Hermetic.listener_info(listener)

    # One gone, the other comes in.
    :ok = Hermetic.stop(a)
    until(fn -> up?(b) end)
  end

  test "each connection says how it is at every heartbeat, and :telemetry hears a :busy" do
    attach([[:hermetic, :connection, :stats], [:hermetic, :busy]])
    # A protocol of this test's own: :telemetry hears every connection
    # in the suite, and the name it gives is the protocol's.
    mine = "greeting-stats"
    {_listener, port} = listen([protocol: mine, max_casts: 1], %{shout_ms: 500})
    client = dial(port, "a", protocol: mine)
    until(fn -> up?(client) end)

    assert_receive {:event, [:hermetic, :connection, :stats], stats,
                    %{role: :client, name: ^mine}}

    assert %{pending: 0, send_queue: _, quiet_ms: _, bytes_in: _} = stats
    refute Map.has_key?(stats, :status)

    # The server holds one cast at a time and the first is slow: the
    # second is turned away here, and said so.
    assert :ok = Hermetic.cast(client, {:shout, "slow"})
    assert {:error, :busy} = Hermetic.cast(client, {:shout, "again"})

    assert_receive {:event, [:hermetic, :busy], %{count: 1},
                    %{what: :cast, limit: :cast_window, role: :client, name: ^mine}}
  end

  test "frames go as they are written: TCP_NODELAY on both ends" do
    {listener, port} = listen()
    client = dial(port, "a")
    until(fn -> Hermetic.whereis(listener, "a") end)

    for peer <- [client, Hermetic.whereis(listener, "a")] do
      %{transport: %{socket: socket}} = :sys.get_state(peer)
      assert {:ok, [nodelay: true]} = :inet.getopts(socket, [:nodelay])
    end
  end
end
