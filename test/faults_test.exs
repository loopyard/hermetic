defmodule Hermetic.FaultsTest.Streamer do
  @moduledoc false
  # Either side of a connection that streams big casts both ways: takes
  # every blob at once, and answers :quick.
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, _peer) when is_binary(data), do: :ok

  @impl true
  def handle_call(:quick, _peer), do: :done
end

defmodule Hermetic.FaultsTest do
  @moduledoc """
  The network failing a connection that is up: cut, stalled, silent while
  it stays open, slow on every frame, or the other side no longer reading.
  Each time the caller is told what became of its call, watchers hear
  `:down` within `dead_after`, the client comes back by itself, and nothing
  that got through is lost or reordered.
  """
  use ExUnit.Case, async: true

  import Hermetic.Test.Helpers

  alias Hermetic.Test.{ServerHandler, ClientHandler, Listening, Proxy, Wire}
  alias Hermetic.FaultsTest.Streamer

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  # A listener whose handlers find this test through assigns. Gives the
  # listener, its port, and its child id, for stop_supervised!/1.
  defp listen(opts) do
    test = self()

    opts =
      Keyword.merge(
        [
          protocol: "demo",
          handler: ServerHandler,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn h -> {:ok, h[:id] || make_ref(), %{test: test}} end
        ] ++ @fast_listener,
        opts
      )

    id = make_ref()
    listener = start_supervised!({Hermetic.Listener, opts}, id: id)
    {listener, Hermetic.address(listener), id}
  end

  defp dial(port, opts) do
    opts =
      Keyword.merge(
        [
          protocol: "demo",
          handler: ClientHandler,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          assigns: %{test: self()}
        ] ++ @fast,
        opts
      )

    start_supervised!({Hermetic.Peer, opts}, id: make_ref())
  end

  defp connect(port, opts \\ []) do
    peer = dial(port, opts)
    assert eventually(fn -> up?(peer) end)
    peer
  end

  # A server by hand that finishes the handshake and then says nothing,
  # reads nothing, and keeps the socket open.
  defp silent_server do
    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(l)

    spawn_link(fn ->
      {:ok, s} = :gen_tcp.accept(l)
      :ok = Wire.welcome(s)
      :ok = Wire.send_term(s, Wire.ready())
      # Then say nothing, ever, and keep the socket open.
      Process.sleep(:infinity)
    end)

    port
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  describe "a proxy between the two that cuts, stalls, swallows and lags" do
    setup do
      timing = [heartbeat_ms: 100, dead_after_ms: 600]
      {listener, port, _} = listen(timing)
      proxy = start_supervised!({Proxy, to: port})
      peer = connect(Proxy.port(proxy), [hello: %{id: "node"}] ++ timing)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}
      %{listener: listener, proxy: proxy, peer: peer}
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
      # The stall itself: frames held for a while, well short of dead_after.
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
  end

  describe "a connection that drops" do
    # A listener stopped in order lets calls being answered finish, for
    # up to shutdown_grace; with none, it drops them as a connection that
    # drops does.
    test "calls waiting when the connection drops are told at once" do
      {_listener, port, id} = listen(shutdown_grace_ms: 0)
      peer = connect(port)

      task = Task.async(fn -> Hermetic.call(peer, {:slow, 2_000}, 5_000) end)
      assert_receive {:slow_started, 2_000}, 1_000
      stop_supervised!(id)
      assert {:error, :interrupted} = Task.await(task, 1_000)
    end
  end

  describe "a server that goes silent" do
    test "a server that goes silent is dead after dead_after" do
      port = silent_server()

      # Watched from before it connects, so a busy machine can't hide the
      # short time it is up between two looks.
      peer = dial(port, heartbeat_ms: 50, dead_after_ms: 300)
      peer_ref = Hermetic.watch(peer)

      # First how it is now: down while it dials, or up if that was quick.
      assert_receive {:hermetic, ^peer_ref, now}
      if now == :down, do: assert_receive({:hermetic, ^peer_ref, :up}, 2_000)
      assert_receive {:hermetic, ^peer_ref, :down}, 1_000

      # And while it dials a server that never says welcome, it still answers at once.
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :down end)
      {micros, {:error, :disconnected}} = :timer.tc(fn -> Hermetic.call(peer, {:grant, "a"}) end)
      assert micros < 100_000
    end

    # The check runs on the heartbeat tick and asks for strictly more than
    # dead_after of silence, so down comes after dead_after, up to
    # dead_after + heartbeat_ms.
    test "a silent server is declared down within dead_after plus a heartbeat" do
      port = silent_server()
      dead_after = 1_100

      peer =
        dial(port, heartbeat_ms: 1_000, dead_after_ms: dead_after, backoff_ms: {5_000, 5_000})

      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, now}
      if now == :down, do: assert_receive({:hermetic, ^peer_ref, :up}, 2_000)
      up_at = System.monotonic_time(:millisecond)

      assert_receive {:hermetic, ^peer_ref, :down}, 5_000
      silent_for = System.monotonic_time(:millisecond) - up_at

      assert silent_for <= dead_after + 1_000 + 250,
             "declared down after #{silent_for} ms of silence; dead_after is #{dead_after} ms"
    end
  end

  describe "the other side stops reading" do
    test "a peer whose writes block on a reader that stopped reading is still declared dead after dead_after" do
      port = silent_server()
      client = connect(port, hello: %{id: "c"}, dead_after_ms: 400, heartbeat_ms: 100)
      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}

      big = String.duplicate("x", 60_000)

      spawn_link(fn ->
        Stream.repeatedly(fn -> Hermetic.cast(client, {:note, big}) end)
        |> Enum.take_while(&(&1 == :ok))
      end)

      # Silence alone should bring it down by ~500 ms. The peer is stuck in
      # gen_tcp.send (no send_timeout), so the heartbeat never runs.
      assert_receive {:hermetic, ^client_ref, :down}, 3_000
    end

    test "F1 holds anyway: a peer whose other side stops reading is down within dead_after" do
      at = {:faults, make_ref()}
      test = self()

      listener =
        start_supervised!(
          {Hermetic.Listener,
           [
             transport: :memory,
             address: at,
             protocol: "demo",
             handler: ServerHandler,
             authenticate: fn hello -> {:ok, hello.id, %{test: test}} end
           ] ++ @fast_listener},
          id: make_ref()
        )

      client =
        start_supervised!(
          {Hermetic.Peer,
           [
             transport: :memory,
             address: at,
             protocol: "demo",
             handler: ClientHandler,
             hello: %{id: "c"},
             assigns: %{test: test},
             dead_after_ms: 400,
             heartbeat_ms: 100
           ] ++ @fast},
          id: make_ref()
        )

      assert eventually(fn -> up?(client) end)
      [{_, server}] = Listening.peers(listener)
      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}

      :erlang.suspend_process(server)
      big = :binary.copy("x", 10_000)

      flooder =
        spawn(fn ->
          Stream.repeatedly(fn -> Hermetic.cast(client, {:note, big}) end)
          |> Enum.take_while(&(&1 == :ok))
        end)

      assert_receive {:hermetic, ^client_ref, :down}, 1_500
      Process.exit(flooder, :kill)
      :erlang.resume_process(server)
    end
  end

  describe "both sides writing at once" do
    test "two sides streaming big casts at each other over small buffers both keep answering, and neither goes down" do
      small = [socket: [sndbuf: 65_536, recbuf: 65_536], max_frame_bytes: 2_100_000]
      timing = [heartbeat_ms: 200, dead_after_ms: 5_000]
      queue = [send_timeout: 4_000, max_send_queue_bytes: 4_000_000]

      {l, port, _} = listen(small ++ timing ++ queue ++ [protocol: "wire", handler: Streamer])

      c =
        connect(
          port,
          small ++
            timing ++
            queue ++
            [protocol: "wire", handler: Streamer, hello: %{id: "c"}, backoff_ms: {10, 30}]
        )

      [{_, s}] = Listening.peers(l)
      s_ref = Hermetic.watch(s)
      assert_receive {:hermetic, ^s_ref, :up}
      blob = {:blob, :binary.copy("x", 1_500_000)}

      # Each side casts a stream at the other at once: before, each peer
      # was stuck writing to the other, neither read, and both dropped at
      # send_timeout.
      streams =
        for p <- [c, s] do
          Task.async(fn -> for _ <- 1..10, do: Hermetic.cast(p, blob) end)
        end

      # While they stream, both peers answer at once, and a small call
      # goes through.
      probe = fn probe, running, done, worst ->
        if running == [] do
          {done, worst}
        else
          {ms, infos} = timed(fn -> Enum.map([c, s], &Hermetic.Test.Peers.info/1) end)
          assert Enum.all?(infos, &(&1.status == :up)), inspect(infos)
          {call_ms, answer} = timed(fn -> Hermetic.call(c, :quick, 2_000) end)
          assert answer == {:ok, :done}

          {finished, running} =
            running |> Enum.map(&{&1, Task.yield(&1, 0)}) |> Enum.split_with(&elem(&1, 1))

          done = done ++ Enum.flat_map(finished, fn {_, {:ok, results}} -> results end)
          probe.(probe, Enum.map(running, &elem(&1, 0)), done, max(worst, max(ms, call_ms)))
        end
      end

      {results, worst} = probe.(probe, streams, [], 0)
      assert worst < 1_000, "a peer took #{worst} ms to answer while streaming"

      # Every cast was taken or told :busy (never sent); none timed out or
      # was cut off.
      assert results -- Enum.filter(results, &(&1 in [:ok, {:error, :busy}])) == []
      assert :ok in results

      for p <- [c, s] do
        assert :ok = Hermetic.sync(p, 20_000)
        assert {:ok, %{status: :up}} = Hermetic.info(p)
      end

      refute_received {:hermetic, _, :down}
    end
  end
end
