defmodule Hermetic.FaultsTest do
  @moduledoc "Layer 6: the network cutting, stalling, going silent and lagging, at chosen moments."
  use ExUnit.Case, async: false

  alias Hermetic.Test.{ServerHandler, ClientHandler, Proxy}

  @timing [heartbeat_ms: 100, dead_after_ms: 600, backoff_ms: {20, 100}]
  @timing_listener Keyword.delete(@timing, :backoff_ms)

  setup do
    test = self()

    listener =
      start_supervised!(
        {Hermetic.Listener,
         [
           protocol: "demo",
           handler: ServerHandler,
           transport: :tcp,
           anyone: true,
           port: 0,
           authenticate: fn h -> {:ok, h[:id], %{test: test}} end
         ] ++
           @timing_listener}
      )

    proxy = start_supervised!({Proxy, to: Hermetic.address(listener)})

    peer =
      start_supervised!(
        {Hermetic.Peer,
         [
           protocol: "demo",
           handler: ClientHandler,
           transport: :tcp,
           anyone: true,
           host: "127.0.0.1",
           port: Proxy.port(proxy),
           hello: %{id: "node"},
           assigns: %{test: test}
         ] ++ @timing}
      )

    assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}
    %{listener: listener, proxy: proxy, peer: peer}
  end

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "a cut in the middle of a call: the caller is told, and the next call works", ctx do
    task = Task.async(fn -> Hermetic.call(ctx.peer, {:slow, 300}, 2_000) end)
    assert_receive {:slow_started, 300}, 1_000
    Proxy.cut(ctx.proxy)

    assert {:error, :interrupted} = Task.await(task)
    assert_receive {:hermetic, _, :down}, 1_000
    assert_receive {:hermetic, _, :up}, 2_000
    assert {:ok, {:granted, 1}} = Hermetic.call(ctx.peer, {:grant, "a"})
  end

  test "a link that goes silent but stays open is noticed, and recovered from", ctx do
    Proxy.mode(ctx.proxy, :blackhole)
    assert_receive {:hermetic, _, :down}, 2_000

    Proxy.mode(ctx.proxy, :pass)
    assert_receive {:hermetic, _, :up}, 2_000
    assert {:ok, {:granted, 1}} = Hermetic.call(ctx.peer, {:grant, "a"})
  end

  test "a stall longer than a call's timeout: a timeout, the late answer ignored, the link kept",
       ctx do
    Proxy.mode(ctx.proxy, :stall)
    assert {:error, :timeout} = Hermetic.call(ctx.peer, {:grant, "a"}, 100)
    Proxy.mode(ctx.proxy, :pass)

    assert {:ok, {:granted, 2}} = Hermetic.call(ctx.peer, {:grant, "ab"})
    refute_received {:hermetic, _, :down}
  end

  test "a stall shorter than dead_after loses nothing and keeps order", ctx do
    Proxy.mode(ctx.proxy, :stall)
    for n <- 1..20, do: :ok = Hermetic.cast(ctx.peer, {:note, "#{n}"})
    Process.sleep(200)
    Proxy.mode(ctx.proxy, :pass)

    got = for _ <- 1..20, do: receive(do: ({:note, t} -> t), after: (1_000 -> :missing))
    assert got == Enum.map(1..20, &to_string/1)
  end

  test "latency on every frame: answers are right and in order", ctx do
    Proxy.delay(ctx.proxy, 50)

    answers =
      1..10
      |> Enum.map(fn n ->
        Task.async(fn -> Hermetic.call(ctx.peer, {:grant, String.duplicate("x", n)}) end)
      end)
      |> Enum.map(&Task.await/1)

    assert answers == Enum.map(1..10, &{:ok, {:granted, &1}})
  end

  test "the server cut off mid-revoke: the client reconnects and the server can revoke again",
       ctx do
    Proxy.cut(ctx.proxy)
    assert_receive {:hermetic, _, :up}, 2_000

    # The old connection's process may still be named for a moment; wait for the new one.
    assert eventually(fn -> up?(Hermetic.whereis(ctx.listener, "node")) end)
    assert :ok = Hermetic.cast(Hermetic.whereis(ctx.listener, "node"), {:revoke, "a"})
    assert_receive {:revoked, "a"}, 1_000
  end

  defp up?(nil), do: false

  defp up?(pid) do
    Hermetic.Test.Peers.info(pid).status == :up
  catch
    :exit, _ -> false
  end
end
