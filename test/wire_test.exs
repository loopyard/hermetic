defmodule Hermetic.WireTest.Handlers do
  @moduledoc false

  # Tells the test it has a cast, then waits to be let go (`:go`), unless
  # the peer's assigns say it doesn't hold casts (`hold: false`).
  def blob(data, peer) do
    if pid = peer.assigns[:test], do: send(pid, {:blob, self(), byte_size(data)})

    if Map.get(peer.assigns, :hold, true) do
      receive do
        :go -> :ok
      end
    end
  end
end

defmodule Hermetic.WireTest.ServerHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, peer) when is_binary(data),
    do: Hermetic.WireTest.Handlers.blob(data, peer)

  # Never returns, as a handler stuck on a lock would.
  def handle_cast(:stuck, peer) do
    if pid = peer.assigns[:test], do: send(pid, {:stuck, self()})
    Process.sleep(:infinity)
  end

  @impl true
  def handle_call({:slow, ms}, peer) when ms in 0..600_000 do
    if pid = peer.assigns[:test], do: send(pid, {:slow, self()})
    Process.sleep(ms)
    :done
  end

  def handle_call(:quick, _peer), do: :done

  def handle_call({:reply_of, bytes}, peer),
    do: Hermetic.WireTest.BigHandler.handle_call({:reply_of, bytes}, peer)
end

defmodule Hermetic.WireTest.BigHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  # A reply of as many bytes as it is asked for.
  @impl true
  def handle_call({:reply_of, bytes}, _peer) when bytes in 0..100_000,
    do: :binary.copy("x", bytes)
end

defmodule Hermetic.WireTest.ClientHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, peer) when is_binary(data),
    do: Hermetic.WireTest.Handlers.blob(data, peer)

  @impl true
  def handle_call(:ping, _peer), do: :done
end

defmodule Hermetic.WireTest do
  @moduledoc """
  What crosses the wire once a connection is up, and what each side may
  make the other hold: casts windowed in bytes as well as in number, and
  kept within the sender's own limits (A); a writer per connection, so
  two sides writing to each other never wait on each other (B); calls
  that carry their deadline and can be cancelled, and handlers with a
  time limit (C). Each test failed before its change, for the reason its
  name gives.
  """
  use ExUnit.Case, async: false

  alias Hermetic.WireTest.{ServerHandler, ClientHandler}
  alias Hermetic.Test.{Listening, Wire}

  @moduletag :capture_log

  @fast [heartbeat_ms: 200, dead_after_ms: 5_000]

  defp server(opts) do
    test = self()

    [
      protocol: "wire",
      handler: ServerHandler,
      transport: :tcp,
      anyone: true,
      port: 0,
      authenticate: fn h -> {:ok, h.id, %{test: test}} end
    ]
    |> Keyword.merge(@fast)
    |> Keyword.merge(opts)
  end

  defp client(port, opts) do
    [
      protocol: "wire",
      handler: ClientHandler,
      transport: :tcp,
      anyone: true,
      host: "127.0.0.1",
      port: port,
      hello: %{id: "c"},
      backoff_ms: {10, 30},
      assigns: %{test: self()}
    ]
    |> Keyword.merge(@fast)
    |> Keyword.merge(opts)
  end

  defp listen(opts \\ []) do
    {:ok, l} = Hermetic.listen(server(opts))
    on_exit(fn -> Hermetic.stop(l) end)
    {l, Hermetic.address(l)}
  end

  # Connected, watched, and up: the first word from watch/1 is :up.
  defp connect(port, opts \\ []) do
    {:ok, c} = Hermetic.connect(client(port, opts))
    on_exit(fn -> Hermetic.stop(c) end)
    up(Hermetic.watch(c))
    c
  end

  defp up(ref) do
    receive do
      {:hermetic, ^ref, :up} -> :ok
      {:hermetic, ^ref, :down} -> up(ref)
    after
      5_000 -> flunk("never came up")
    end
  end

  defp blob(bytes), do: {:blob, :binary.copy("x", bytes)}

  # The handler of each cast, as it starts.
  defp handling do
    receive do
      {:blob, pid, _size} -> pid
    after
      2_000 -> flunk("no cast was handled")
    end
  end

  defp telemetry(events) do
    ref = make_ref()
    test = self()

    :telemetry.attach_many(
      ref,
      events,
      fn event, measurements, meta, _ ->
        # This protocol's connections only: others' can still be ending.
        if meta.name == "wire",
          do: send(test, {:telemetry, event, measurements, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  # =====================================================================
  # A. The cast window is in bytes too, agreed in the handshake, and the
  #    sender keeps to its own limits
  # =====================================================================

  describe "the cast window in bytes" do
    test "an honest sender of large casts is told :busy before the other side's max_cast_bytes, and nothing is closed" do
      telemetry([[:hermetic, :connection, :down]])
      {_l, port} = listen(max_cast_bytes: 100_000)
      c = connect(port)

      # Three of 30 KB fit in 100 KB; a fourth would not.
      for _ <- 1..3, do: assert(:ok = Hermetic.cast(c, blob(30_000)))
      assert {:error, :busy} = Hermetic.cast(c, blob(30_000))
      first = handling()

      # Still up: nothing was closed as :overloaded.
      assert {:ok, %{status: :up, unacknowledged: 3}} = Hermetic.info(c)
      refute_received {:telemetry, [:hermetic, :connection, :down], _, _}
      refute_received {:hermetic, _, :down}

      # Handled, acknowledged, and there is room again.
      send(first, :go)
      for _ <- 2..3, do: send(handling(), :go)
      assert :ok = Hermetic.sync(c)
      assert :ok = Hermetic.cast(c, blob(30_000))
      send(handling(), :go)
      assert :ok = Hermetic.sync(c)
      assert {:ok, %{status: :up}} = Hermetic.info(c)
    end

    test "a sender holds no more casts than its own max_casts, whatever the other side announces" do
      {_l, port} = listen(max_casts: 1_000_000, max_cast_bytes: 1_000_000_000_000)
      c = connect(port, max_casts: 5)

      for _ <- 1..5, do: assert(:ok = Hermetic.cast(c, blob(10)))
      assert {:error, :busy} = Hermetic.cast(c, blob(10))
      assert {:ok, %{unacknowledged: 5}} = Hermetic.info(c)
    end

    test "a sender holds no more bytes than its own max_cast_bytes, whatever the other side announces" do
      {_l, port} = listen(max_casts: 1_000_000, max_cast_bytes: 1_000_000_000_000)
      c = connect(port, max_cast_bytes: 100_000)

      for _ <- 1..3, do: assert(:ok = Hermetic.cast(c, blob(30_000)))
      assert {:error, :busy} = Hermetic.cast(c, blob(30_000))
      assert {:ok, %{unacknowledged: 3}} = Hermetic.info(c)
    end

    test "a cast bigger than the whole byte window is {:invalid, :too_big}, never sent" do
      {_l, port} = listen(max_cast_bytes: 50_000)
      c = connect(port)

      assert {:error, {:invalid, :too_big}} = Hermetic.cast(c, blob(60_000))
      assert {:ok, %{status: :up, unacknowledged: 0}} = Hermetic.info(c)

      # Nothing reached the other side, and a cast that fits still goes.
      assert :ok = Hermetic.cast(c, blob(10))
      assert_receive {:blob, pid, 10}, 2_000
      send(pid, :go)
      assert :ok = Hermetic.sync(c)
      refute_received {:blob, _, 60_000}
    end

    test "a sender that ignores the byte window is closed as :overloaded" do
      telemetry([[:hermetic, :connection, :down]])
      {_l, port} = listen(max_cast_bytes: 100_000)
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})
      {_, data} = blob(40_000)

      for seq <- 1..3, do: :ok = Wire.send_term(s, {:cast, seq, {:blob, data}})

      assert_receive {:telemetry, [:hermetic, :connection, :down], _, %{reason: :overloaded}},
                     2_000

      :gen_tcp.close(s)
    end

    test "each side announces both its limits under its proof, and the revision is in what the proofs cover" do
      secret = :crypto.strong_rand_bytes(32)
      {_l, port} = listen(secret: secret, max_casts: 7, max_cast_bytes: 12_345)
      s = Wire.open(port)
      nonce = :crypto.strong_rand_bytes(32)
      :ok = Wire.send_term(s, Wire.hello("wire", [1], nonce))

      {:ok, {:welcome, 5, <<5::32>>, 1, versions, <<1_048_576::32>>, theirs, server_nonce, mac}} =
        Wire.recv_term(s)

      assert Wire.unpack(versions) == [1]

      # T, written out from the docs: the revision first, and both
      # sides' largest frames.
      transcript =
        Hermetic.Canonical.encode(
          {5, [5], [5], "wire", [1], [1], 1, 1_048_576, 1_048_576, nonce, server_nonce, <<>>}
        )

      framed = [<<byte_size(transcript)::32>>, transcript]
      assert mac == :crypto.mac(:hmac, :sha256, secret, ["hermetic server", 0, framed, theirs])

      # Without the revision, the proof is not over the same T.
      old =
        Hermetic.Canonical.encode(
          {[5], [5], "wire", [1], [1], 1, 1_048_576, 1_048_576, nonce, server_nonce, <<>>}
        )

      old = [<<byte_size(old)::32>>, old]
      refute mac == :crypto.mac(:hmac, :sha256, secret, ["hermetic server", 0, old, theirs])

      said = :erlang.term_to_binary(Wire.said(%{id: "w"}, "run", {3, 4_096}))
      proof = :crypto.mac(:hmac, :sha256, secret, ["hermetic client", 0, framed, said])
      :ok = Wire.send_term(s, {:proof, proof, said})
      {:ok, {:ready, bytes, ready_mac}} = Wire.recv_term(s)

      assert ready_mac ==
               :crypto.mac(:hmac, :sha256, secret, ["hermetic ready", 0, framed, bytes])

      assert {7, 12_345} = :erlang.binary_to_term(bytes)
      :gen_tcp.close(s)
    end

    test "a window that isn't {count, bytes}, both positive, is refused" do
      {_l, port} = listen()

      for window <- [1_000, {0, 10}, {10, 0}, {10, -1}, {1_000_001, 10}, {10, 1.5}, {10}, nil] do
        bytes = :erlang.term_to_binary(Wire.said(%{id: "w"}, "run", window))
        s = Wire.open(port)
        :ok = Wire.send_term(s, Wire.hello("wire"))
        {:ok, {:welcome, _, _, _, _, _, _, _, _}} = Wire.recv_term(s)
        :ok = Wire.send_term(s, {:proof, nil, bytes})
        assert {:ok, {:refused, :bad_hello}} = Wire.recv_term(s), inspect(window)
        :gen_tcp.close(s)
      end
    end
  end

  # =====================================================================
  # B. A writer per connection: the peer never writes itself, so it keeps
  #    reading while its frames go out
  # =====================================================================

  # A server by hand that shakes hands and then never reads again, over a
  # socket with small buffers: whatever the client writes past them waits.
  defp deaf_server do
    {:ok, l} =
      :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}, recbuf: 8_192])

    {:ok, port} = :inet.port(l)
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(l)
        :ok = :inet.setopts(s, recbuf: 8_192)
        # It says it reads frames as big as any these tests send.
        :ok = Wire.welcome(s, %{}, Wire.max_frame(64 * 1_048_576))
        :ok = Wire.send_term(s, Wire.ready())
        send(test, {:deaf, s})

        receive do
          :close -> :gen_tcp.close(s)
        end
      end)

    on_exit(fn -> send(pid, :close) end)
    port
  end

  # Whether the writer gets everything handed to it so far written, asked
  # of the peer until it says so (each answer is a round trip, no sleep).
  # How long `fun` takes, in milliseconds, and what it gave.
  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  describe "the largest frame each side reads" do
    test "is said in the handshake, and a cast or call the other side would close on is never sent" do
      {l, port} = listen(max_frame_bytes: 4_096)
      c = connect(port, max_frame_bytes: 65_536)

      # The client reads more than the server: it is the server's limit
      # that its casts and calls keep to.
      assert {:error, {:invalid, :too_big}} = Hermetic.cast(c, blob(8_000))
      assert {:error, {:invalid, :too_big}} = Hermetic.call(c, {:slow, :binary.copy("x", 8_000)})

      # Nothing was sent, so nothing closed: the connection is the one it
      # was, and what fits goes.
      assert :ok = Hermetic.cast(c, blob(1_000))
      send(handling(), :go)
      assert :ok = Hermetic.sync(c, 2_000)
      assert {:ok, :done} = Hermetic.call(c, :quick)
      assert {:ok, %{status: :up}} = Hermetic.info(c)

      # The other way, the server may send what the client reads.
      [{"c", peer}] = Listening.peers(l)
      assert :ok = Hermetic.cast(peer, blob(8_000))
      assert {:error, {:invalid, :too_big}} = Hermetic.cast(peer, blob(70_000))
    end

    test "a reply bigger than its caller reads is :bad_reply to the caller, and the connection stays up" do
      {l, port} = listen(max_frame_bytes: 65_536)
      c = connect(port, max_frame_bytes: 4_096, handler: Hermetic.WireTest.BigHandler)
      [{"c", peer}] = Listening.peers(l)

      # The server calls the client; the client's reply is fine for the
      # server. The client calls nothing big; the server's reply to it
      # would be 8,000 bytes, more than the client reads.
      assert {:ok, reply} = Hermetic.call(peer, {:reply_of, 8_000})
      assert byte_size(reply) == 8_000
      assert {:error, :bad_reply} = Hermetic.call(c, {:reply_of, 8_000})
      assert {:ok, reply} = Hermetic.call(c, {:reply_of, 1_000})
      assert byte_size(reply) == 1_000
      assert {:ok, %{status: :up}} = Hermetic.info(c)
    end

    test "a server with no revision in common is a failed dial, and the log says once which end to upgrade" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)
      test = self()

      # A server of a later build, by hand: it speaks revision 6 alone,
      # and says so to every dial.
      server =
        spawn_link(fn ->
          for n <- 1..3 do
            {:ok, s} = :gen_tcp.accept(l)
            {:ok, {:hello, <<5::32>>, "wire", _, _, _}} = Wire.recv_term(s, 5_000)
            :ok = Wire.send_term(s, {:refused, :handshake, Wire.pack([6])})
            send(test, {:refused, n})
          end
        end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, c} = Hermetic.connect(client(port, []))
          for n <- 1..3, do: assert_receive({:refused, ^n}, 5_000)
          assert {:ok, %{status: :down}} = Hermetic.info(c)
          Hermetic.stop(c)
        end)

      said =
        "no handshake revision in common: this side speaks 5, the server speaks 6. " <>
          "This side is the older: upgrade it"

      assert [_, _] = String.split(log, said), "said once, in: #{log}"
      Process.unlink(server)
      Process.exit(server, :kill)
    end
  end

  describe "a writer per connection" do
    test "two sides streaming big casts at each other over small buffers both keep answering, and neither goes down" do
      small = [socket: [sndbuf: 65_536, recbuf: 65_536], max_frame_bytes: 2_100_000]
      test = self()

      {l, port} =
        listen(
          small ++
            [
              send_timeout: 4_000,
              max_send_queue_bytes: 4_000_000,
              authenticate: fn h -> {:ok, h.id, %{test: test, hold: false}} end
            ]
        )

      c =
        connect(
          port,
          small ++
            [
              send_timeout: 4_000,
              max_send_queue_bytes: 4_000_000,
              assigns: %{test: test, hold: false}
            ]
        )

      [{_, s}] = Listening.peers(l)
      s_ref = Hermetic.watch(s)
      assert_receive {:hermetic, ^s_ref, :up}
      blob = blob(1_500_000)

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

    test "past max_send_queue a cast or call is :busy and nothing is queued; a peer that never reads still ends the connection within send_timeout" do
      port = deaf_server()
      blob = blob(1_500_000)

      frame = byte_size(Hermetic.Codec.encode({:cast, 1, blob}))

      c =
        connect(port,
          handler: nil,
          socket: [sndbuf: 8_192],
          max_frame_bytes: 2_100_000,
          send_timeout: 1_500,
          max_send_queue_bytes: 5 * frame,
          heartbeat_ms: 60_000,
          dead_after_ms: 120_000
        )

      assert_receive {:deaf, _socket}, 2_000

      # The first frame goes out a slice at a time, each said written as
      # the socket takes it. How much a socket nobody reads takes in
      # (the kernel's buffers on both ends) is the machine's to say, and
      # it takes it as it gets to it: the writer is held once it has got
      # some of the frame out, so what is counted stays put from here.
      assert :ok = Hermetic.cast(c, blob)
      writer = :sys.get_state(c).writer
      assert until(fn -> Hermetic.Test.Peers.info(c).send_queue < frame end)
      :erlang.suspend_process(writer)
      held = Hermetic.Test.Peers.info(c).send_queue
      assert held > 0 and held < frame
      results = for _ <- 1..7, do: Hermetic.cast(c, blob)

      # Four more went to the writer (the rest of the first is still
      # held); the rest were told :busy, not queued.
      assert results == List.duplicate(:ok, 4) ++ List.duplicate({:error, :busy}, 3)

      # A cast that fills what room is left goes too; then a call is
      # :busy as well.
      overhead = frame - 1_500_000
      assert :ok = Hermetic.cast(c, blob(frame - held - overhead))
      assert {:error, :busy} = Hermetic.call(c, :quick, 1_000)

      # Still answering while its writer waits on the socket.
      {ms, info} = timed(fn -> Hermetic.Test.Peers.info(c) end)
      assert ms < 500 and info.status == :up
      assert info.send_queue == 5 * frame
      assert info.unacknowledged == 6
      :erlang.resume_process(writer)

      # The writer can't finish within send_timeout: the connection ends,
      # and every cast taken is handed back, as when a peer wrote itself.
      assert_receive {:hermetic, _, {:unacknowledged, back}}, 5_000
      assert length(back) == 6
      assert_receive {:hermetic, _, :down}, 1_000
    end
  end

  # =====================================================================
  # C. Calls carry their deadline and can be cancelled; handlers have a
  #    time limit
  # =====================================================================

  # Asked of `fun` until it says true, each time a round trip to a peer
  # (no sleep): false if it never does.
  defp until(fun, tries \\ 500) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> until(fun, tries - 1)
    end
  end

  defp running(l) do
    case Hermetic.peers(l) do
      [{_, s}] -> Hermetic.Test.Peers.info(s).running
      _ -> :none
    end
  end

  # The next frame a hand-written client reads that a real peer says
  # unasked (heartbeats, acknowledgements) doesn't hide.
  defp answer(s) do
    case Wire.recv_term(s, 2_000) do
      {:ok, term} -> if Wire.unasked?(term), do: answer(s), else: {:ok, term}
      other -> other
    end
  end

  describe "deadlines and cancelling" do
    test "many short-timeout calls to a slow handler leave nothing running once their callers time out, and later calls succeed" do
      {l, port} = listen()
      c = connect(port)

      results = for _ <- 1..120, do: Hermetic.call(c, {:slow, 60_000}, 10)
      assert Enum.uniq(results) -- [{:error, :timeout}, {:error, :busy}] == []

      # Before, all 100 slots stayed taken for the handlers' whole minute,
      # and every later call was :busy.
      assert until(fn -> running(l) == 0 end), "still running: #{running(l)}"
      assert {:ok, :done} = Hermetic.call(c, :quick)
      assert {:ok, %{pending: 0}} = Hermetic.info(c)
    end

    test "a caller that dies while its call waits cancels it: the handler is stopped and its slot freed" do
      {l, port} = listen()
      c = connect(port)

      caller = spawn(fn -> Hermetic.call(c, {:slow, 60_000}, :infinity) end)
      assert_receive {:slow, handler}, 2_000
      ref = Process.monitor(handler)
      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^ref, :process, ^handler, :killed}, 2_000
      assert until(fn -> running(l) == 0 end)
      assert {:ok, :done} = Hermetic.call(c, :quick)
    end

    test "a handler past call_timeout is stopped, its caller told :timeout at once, and it is a telemetry event" do
      telemetry([[:hermetic, :handler, :timeout]])
      {l, port} = listen(call_handler_timeout: 200)
      c = connect(port)

      {ms, answer} = timed(fn -> Hermetic.call(c, {:slow, 60_000}, :infinity) end)
      assert answer == {:error, :timeout}
      assert ms < 2_000
      assert_receive {:slow, handler}
      refute Process.alive?(handler)
      assert running(l) == 0

      assert_receive {:telemetry, [:hermetic, :handler, :timeout], %{count: 1},
                      %{what: :call, message: :slow, role: :server}}
    end

    test "a call carries what is left of its caller's time, and its handler is stopped when that runs out" do
      {l, port} = listen()
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})

      # By hand, so no cancel follows: the deadline alone stops it.
      :ok = Wire.send_term(s, {:call, 0, {:slow, 60_000}, 300})
      assert_receive {:slow, handler}
      ref = Process.monitor(handler)
      assert_receive {:DOWN, ^ref, :process, ^handler, reason}, 2_000
      assert reason in [:killed, :noproc]
      assert until(fn -> running(l) == 0 end)

      # Its caller stopped waiting at that deadline, so it is told
      # nothing: the next frame is the answer to the next call.
      :ok = Wire.send_term(s, {:call, 1, :quick, nil})
      assert {:ok, {:reply, 1, _}} = answer(s)
    end

    test "what a call says of its deadline is checked: anything but an integer of at least 0, or nil, ends the connection" do
      {_l, port} = listen()

      for left <- [-1, 1.5, "10", :infinity, [], {1}] do
        {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})
        :ok = Wire.send_term(s, {:call, 0, :quick, left})
        assert {:error, :closed} = answer(s), inspect(left)
      end

      # The old form, with no deadline, is no envelope either.
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})
      :ok = Wire.send_term(s, {:call, 0, :quick})
      assert {:error, :closed} = answer(s)

      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})

      for {ref, left} <- [{1, nil}, {2, 2 ** 70}] do
        :ok = Wire.send_term(s, {:call, ref, :quick, left})
        assert {:ok, {:reply, ^ref, :done}} = answer(s)
      end
    end

    test "a call that arrives with nothing left of its caller's time is not run, and nothing is said of it" do
      {_l, port} = listen()
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})

      # 0 is an envelope, and its caller has stopped waiting: as at any
      # deadline that is the caller's, it is told nothing.
      :ok = Wire.send_term(s, {:call, 0, {:slow, 0}, 0})
      :ok = Wire.send_term(s, {:call, 1, :quick, nil})
      assert {:ok, {:reply, 1, :done}} = answer(s)
      refute_received {:slow, _}
    end

    test "a call asked with nothing left of its time is never sent" do
      {_l, port} = listen()
      c = connect(port)
      assert {:error, :timeout} = Hermetic.call(c, {:slow, 0}, 0)
      # A call sent with any time left tells the test it ran.
      assert {:ok, :done} = Hermetic.call(c, :quick)
      refute_received {:slow, _}
    end

    test "a call number said again is never run again" do
      {_l, port} = listen()
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})

      :ok = Wire.send_term(s, {:call, 5, {:slow, 0}, nil})
      assert {:ok, {:reply, 5, :done}} = answer(s)
      assert_receive {:slow, _}

      for ref <- [5, 4] do
        :ok = Wire.send_term(s, {:call, ref, {:slow, 0}, nil})
        assert {:ok, {:fail, ^ref, :refused}} = answer(s)
      end

      refute_received {:slow, _}
    end

    test "a cancel for a call not running, or ended, is ignored" do
      {_l, port} = listen()
      {s, {:ready, 1}} = Wire.handshake(port, protocol: "wire", hello: %{id: "w"})

      :ok = Wire.send_term(s, {:cancel, 99})
      :ok = Wire.send_term(s, {:call, 0, :quick, nil})
      assert {:ok, {:reply, 0, :done}} = answer(s)
      :ok = Wire.send_term(s, {:cancel, 0})
      :ok = Wire.send_term(s, {:call, 1, :quick, nil})
      assert {:ok, {:reply, 1, :done}} = answer(s)

      # A cancel whose number is not a number is no envelope.
      :ok = Wire.send_term(s, {:cancel, "0"})
      assert {:error, :closed} = answer(s)
    end

    test "stopped in order, a peer tells every call still waiting :interrupted, with its telemetry, and one not yet taken :disconnected" do
      telemetry([[:hermetic, :call, :stop]])
      {_l, port} = listen()
      c = connect(port)

      waiting = Task.async(fn -> Hermetic.call(c, {:slow, 60_000}, 30_000) end)
      assert_receive {:slow, _handler}, 2_000

      # Held, so the next call is still in its mailbox when it stops.
      :ok = :sys.suspend(c)
      unsent = Task.async(fn -> Hermetic.call(c, :quick, 30_000) end)

      assert until(fn ->
               {:messages, waiting} = Process.info(c, :messages)
               Enum.any?(waiting, &match?({:"$gen_call", _, {:call, :quick, _}}, &1))
             end)

      # Stopped as it is: a stop is taken ahead of what waits behind it.
      assert :ok = Hermetic.stop(c)

      assert Task.await(waiting) == {:error, :interrupted}
      assert Task.await(unsent) == {:error, :disconnected}

      assert_receive {:telemetry, [:hermetic, :call, :stop], _,
                      %{role: :client, message: :slow, result: :interrupted}}

      refute_received {:telemetry, [:hermetic, :call, :stop], _, %{message: :quick}}
    end

    test "a client told :replaced while it dials gives that dial up, and later dials again" do
      # A server that takes the connection and says nothing.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      {:ok, c} = Hermetic.connect(client(port, connect_timeout: 60_000))
      on_exit(fn -> Hermetic.stop(c) end)
      c_ref = Hermetic.watch(c)
      assert_receive {:hermetic, ^c_ref, :down}
      {:ok, s} = :gen_tcp.accept(listen, 2_000)
      {:ok, {:hello, _, _, _, _, _}} = Wire.recv_term(s, 2_000)
      connector = :sys.get_state(c).connector
      assert is_pid(connector)
      ref = Process.monitor(connector)

      send(c, :replaced)
      assert_receive {:hermetic, ^c_ref, :replaced}
      assert_receive {:DOWN, ^ref, :process, ^connector, _}, 2_000
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 2_000)
      assert {:ok, %{status: :replaced}} = Hermetic.info(c)
      # It waits, and dials again: a new connection, not the old one.
      assert {:ok, s2} = :gen_tcp.accept(listen, 5_000)
      assert {:ok, {:hello, _, _, _, _, _}} = Wire.recv_term(s2, 2_000)
    end

    test "a cast handler past cast_timeout ends the connection as :stuck, and the sender gets its casts back" do
      telemetry([[:hermetic, :handler, :timeout], [:hermetic, :connection, :down]])
      {_l, port} = listen(cast_handler_timeout: 300)
      c = connect(port)

      assert :ok = Hermetic.cast(c, :stuck)
      assert :ok = Hermetic.cast(c, blob(10))
      assert_receive {:stuck, handler}, 2_000

      assert_receive {:hermetic, _, {:unacknowledged, [:stuck, {:blob, _}]}}, 3_000
      assert_receive {:hermetic, _, :down}

      assert_receive {:telemetry, [:hermetic, :handler, :timeout], %{count: 1},
                      %{what: :cast, message: :stuck, role: :server}}

      assert_receive {:telemetry, [:hermetic, :connection, :down], _,
                      %{role: :server, reason: :stuck}}

      refute Process.alive?(handler)
    end
  end
end
