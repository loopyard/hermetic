defmodule Hermetic.WatchTest do
  @moduledoc """
  `Hermetic.watch/1`: one reference per watch, a status only when it
  changes, a peer killed outright heard, a client restarted by its
  supervisor watched again by name, and `unwatch/1`.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeting, GreetingRouter}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp listen do
    at = {:watch_test, make_ref()}

    start_supervised!(
      {Hermetic.Listener,
       [
         transport: :memory,
         address: at,
         contract: Greeting,
         router: GreetingRouter,
         hello: %{site: "here"},
         authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
       ] ++ @fast_listener},
      id: make_ref()
    )

    at
  end

  defp client(at, opts \\ []) do
    [transport: :memory, address: at, contract: Greeting, hello: %{id: "runner"}] ++
      opts ++ @fast
  end

  defp gone(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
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

  test "a name no process has is :down, once, and is watched when a process takes it" do
    at = listen()
    name = :"watch_test_#{System.unique_integer([:positive])}"

    ref = Hermetic.watch(name)
    assert_receive {:hermetic, ^ref, :down}

    start_supervised!({Hermetic.Client, client(at, name: name)})
    assert_receive {:hermetic, ^ref, :up}, 2_000
    refute_received {:hermetic, ^ref, :down}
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
    gone(watch)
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
    gone(watch)
  end
end
