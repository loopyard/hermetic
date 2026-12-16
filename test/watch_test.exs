defmodule Hermetic.WatchTest.Echo do
  @moduledoc false
  # The listener's side for tests that call through a reconnect.
  @behaviour Hermetic.Handler

  @impl true
  def handle_call({:echo, n}, _peer) when is_integer(n), do: {:echo, n}
end

defmodule Hermetic.WatchTest do
  @moduledoc """
  Watching a peer with `Hermetic.watch/1`: each watch has its own
  reference and says how the peer is now, then each change, up and down
  in turn; a peer stopped or killed outright is heard as `:down`; a name
  is watched across the processes that take it; `unwatch/1` ends a watch,
  and so does the end of the process that asked. `info/1` and `watch/1`
  answer as they say while the peer is busy or reconnecting.
  """
  use ExUnit.Case, async: true

  import Hermetic.Test.Helpers

  alias Hermetic.Test.{Greeter, Wire}
  alias Hermetic.WatchTest.Echo

  @moduletag :capture_log

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp listen(handler \\ Greeter) do
    {at, _listener} = start_listener(handler)
    at
  end

  # The address and the listener.
  defp start_listener(handler) do
    at = {:watch_test, make_ref()}

    listener =
      start_supervised!(
        {Hermetic.Listener,
         [
           transport: :memory,
           address: at,
           protocol: "greeting",
           handler: handler,
           hello: %{site: "here"},
           authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
         ] ++ @fast_listener},
        id: make_ref()
      )

    {at, listener}
  end

  defp client(at, opts \\ []) do
    [transport: :memory, address: at, protocol: "greeting", hello: %{id: "runner"}] ++
      opts ++ @fast
  end

  # A client started under the test's supervisor, once it is up.
  defp up_client(at, opts \\ []) do
    wait_up(start_supervised!({Hermetic.Client, client(at, opts)}, id: make_ref()))
  end

  # A server by hand that completes the handshake, then never reads
  # again, so the client's writes back up.
  defp deaf_server do
    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(l)

    spawn_link(fn ->
      {:ok, s} = :gen_tcp.accept(l)
      :ok = Wire.welcome(s)
      :ok = Wire.send_term(s, Wire.ready())
      # Holds the socket open, reading nothing, for the rest of the test.
      Process.sleep(:infinity)
    end)

    port
  end

  # Casts big notes until the client turns one away.
  defp flood(peer) do
    big = String.duplicate("x", 60_000)

    spawn_link(fn ->
      Stream.repeatedly(fn -> Hermetic.cast(peer, {:note, big}) end)
      |> Enum.take_while(&(&1 == :ok))
    end)
  end

  test "each watch has its own reference, and says how it is now, then each change" do
    at = listen()
    peer = start_supervised!({Hermetic.Client, client(at)})

    one = Hermetic.watch(peer)
    two = Hermetic.watch(peer)
    assert one != two

    for ref <- [one, two] do
      receive do
        {:hermetic, ^ref, :down} -> assert_receive {:hermetic, ^ref, :up}, 2_000
        {:hermetic, ^ref, :up} -> :ok
      after
        2_000 -> flunk("watch #{inspect(ref)} said nothing")
      end
    end

    refute_receive {:hermetic, _, _}, 200
  end

  test "watch tells how it is now, as a message, then each change" do
    at = listen()
    peer = up_client(at, hello: %{id: "node-1"})
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}
  end

  test "a name no process has is :down, once, and is watched when a process takes it" do
    at = listen()
    name = :"watch_test_#{System.unique_integer([:positive])}"

    ref = Hermetic.watch(name)
    assert_receive {:hermetic, ^ref, :down}

    start_supervised!({Hermetic.Client, client(at, name: name)})
    assert_receive {:hermetic, ^ref, :up}, 2_000
    refute_received {:hermetic, ^ref, :down}
  end

  test "watchers are told :down when the peer stops while up" do
    at = listen()
    client = up_client(at)
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    GenServer.stop(client, :shutdown)
    assert_receive {:hermetic, ^client_ref, :down}, 500
  end

  test "a peer killed outright is heard as :down, and a watch by pid then ends" do
    at = listen()
    {:ok, peer} = Hermetic.connect(client(at))
    Process.unlink(peer)

    ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^ref, :up}, 2_000
    [{watch, _}] = Registry.lookup(Hermetic.Watchers, ref)

    Process.exit(peer, :kill)
    assert_receive {:hermetic, ^ref, :down}, 2_000
    gone(watch, 2_000)
  end

  # A peer that is killed (a supervisor's brutal_kill, Process.exit(pid,
  # :kill), an OOM kill) runs no terminate, so it can't say so itself:
  # the watch monitors it, and says :down for it.
  test "a peer killed outright is heard by its watchers" do
    at = listen()
    peer = up_client(at)
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}

    Process.exit(peer, :kill)

    assert_receive {:hermetic, ^peer_ref, :down}, 1_000
  end

  test "a client its supervisor restarts is watched again, by name" do
    at = listen()
    name = :"watch_test_#{System.unique_integer([:positive])}"
    first = start_supervised!({Hermetic.Client, client(at, name: name)})

    ref = Hermetic.watch(name)

    receive do
      {:hermetic, ^ref, :down} -> assert_receive {:hermetic, ^ref, :up}, 2_000
      {:hermetic, ^ref, :up} -> :ok
    end

    # Killed: the supervisor starts another under the name.
    Process.exit(first, :kill)
    assert_receive {:hermetic, ^ref, :down}, 2_000
    assert_receive {:hermetic, ^ref, :up}, 2_000
    assert GenServer.whereis(name) not in [nil, first]
  end

  test "a watcher sees up and down alternate, starting from the state at monitor time" do
    {at, listener} = start_listener(Echo)
    client = up_client(at, hello: %{id: "c"}, backoff_ms: {10, 50})
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    told = fn ->
      {:messages, messages} = Process.info(self(), :messages)
      for {:hermetic, ^client_ref, s} <- messages, do: s
    end

    for _ <- 1..30 do
      case Hermetic.peers(listener) do
        [{_, server}] ->
          downs = Enum.count(told.(), &(&1 == :down))
          Process.exit(server, :kill)
          # Until the client has noticed, it still says it is up: wait
          # for the :down this kill causes, then for it to come back.
          assert eventually(fn -> Enum.count(told.(), &(&1 == :down)) > downs end)

        [] ->
          # Up, and its server peer not registered yet (it is once it
          # has read the client's :here).
          :ok
      end

      assert eventually(fn -> up?(client) end)
    end

    # The :up that says it came back the last time.
    assert eventually(fn -> List.last(told.()) == :up end)
    statuses = told.()

    assert statuses |> Enum.chunk_every(2) |> Enum.all?(&(&1 == [:down, :up])),
           "statuses not alternating: #{inspect(statuses)}"
  end

  test "info is consistent while calls race a reconnect: version is nil iff not up" do
    {at, listener} = start_listener(Echo)
    client = up_client(at, hello: %{id: "c"}, backoff_ms: {10, 50})
    stop = :atomics.new(1, [])

    checker =
      Task.async(fn ->
        Stream.repeatedly(fn ->
          if :atomics.get(stop, 1) == 1 do
            :halt
          else
            {:ok, info} = Hermetic.info(client)
            info.status == :up == (info.version != nil)
          end
        end)
        |> Enum.take_while(&(&1 != :halt))
        |> Enum.frequencies()
      end)

    callers =
      for _ <- 1..5 do
        Task.async(fn ->
          Stream.repeatedly(fn ->
            if :atomics.get(stop, 1) == 1,
              do: :halt,
              else: Hermetic.call(client, {:echo, 1}, 500)
          end)
          |> Enum.take_while(&(&1 != :halt))
          |> Enum.frequencies()
        end)
      end

    for _ <- 1..20 do
      for {_, s} <- Hermetic.peers(listener), do: Process.exit(s, :kill)
      # Paces the kills, so calls and info race each reconnect.
      Process.sleep(20)
    end

    :atomics.put(stop, 1, 1)
    consistency = Task.await(checker, 5_000)

    results =
      callers
      |> Enum.map(&Task.await(&1, 5_000))
      |> Enum.reduce(&Map.merge(&1, &2, fn _, a, b -> a + b end))

    refute Map.has_key?(consistency, false), "info inconsistent: #{inspect(consistency)}"

    assert results
           |> Map.keys()
           |> Enum.all?(
             &(&1 in [{:ok, {:echo, 1}}, {:error, :disconnected}, {:error, :interrupted}])
           ),
           "unexpected call results: #{inspect(results)}"
  end

  test "info/1 and monitor/1 keep their return types when the peer is slow to answer" do
    port = deaf_server()

    {:ok, client} =
      Hermetic.connect(
        protocol: "review",
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: port,
        hello: %{id: "c"},
        heartbeat_ms: 100,
        dead_after_ms: 60_000,
        backoff_ms: {10, 30}
      )

    on_exit(fn -> Hermetic.stop(client) end)
    wait_up(client)
    flood(client)

    # Its writes back up behind a reader that stopped reading.
    assert eventually(fn -> match?({:ok, %{send_queue: n}} when n > 0, Hermetic.info(client)) end)

    assert {:ok, %{}} = Hermetic.info(client)
    Hermetic.watch(client)
  end

  test "unwatch ends it, and leaves nothing of it in the mailbox" do
    at = listen()
    peer = start_supervised!({Hermetic.Client, client(at)})

    ref = Hermetic.watch(peer)
    [{watch, _}] = Registry.lookup(Hermetic.Watchers, ref)
    assert :ok = Hermetic.unwatch(ref)
    refute Process.alive?(watch)
    refute_received {:hermetic, ^ref, _}

    stop_supervised!(Hermetic.Client)
    refute_receive {:hermetic, ^ref, _}, 200

    # One that has ended already, or never was.
    assert :ok = Hermetic.unwatch(ref)
    assert :ok = Hermetic.unwatch(make_ref())
  end

  test "a watch ends with the process that asked for it" do
    at = listen()
    peer = start_supervised!({Hermetic.Client, client(at)})
    test = self()

    asker =
      spawn(fn ->
        send(test, {:watching, Hermetic.watch(peer)})
        receive(do: (:never -> :ok))
      end)

    assert_receive {:watching, ref}
    [{watch, _}] = Registry.lookup(Hermetic.Watchers, ref)
    Process.exit(asker, :kill)
    gone(watch, 2_000)
  end
end
