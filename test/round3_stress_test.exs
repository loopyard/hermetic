defmodule Hermetic.Round3.ServerHandler do
  @moduledoc false
  # The listener's side of the protocol "round3".
  @behaviour Hermetic.Handler

  # Never answers; tells the test (or a collector) where it runs.
  @impl true
  def handle_call(:hang, peer) do
    if pid = peer.assigns[:test], do: send(pid, {:hanging, self()})
    Process.sleep(:infinity)
  end

  def handle_call({:slow, ms, n}, _peer) when is_integer(ms) and is_integer(n) do
    Process.sleep(ms)
    {:slow, n}
  end

  @impl true
  def handle_cast({:note, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.Round3.ClientHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.Round3StressTest do
  @moduledoc """
  Round three: the round-two rewrites raced. The in-BEAM socket's
  pairing, backpressure and hand-off; `:local` paths claimed and given
  back; a listener that stops when it can't accept; handlers linked to
  their peer, across reconnects. Six failed at bdc89da; each says the
  scenario, the impact, a severity and the fix, and now holds it.
  Timing-sensitive ones run their scenario many
  times and report how many runs went wrong.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Transport
  alias Hermetic.Round3.{ServerHandler, ClientHandler}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp address, do: {:round3, make_ref()}

  # Listener options; `extra` first, so it wins over the defaults.
  defp server(extra) do
    test = self()

    extra ++
      [
        protocol: "round3",
        handler: ServerHandler,
        authenticate: fn hello -> {:ok, hello.id, %{test: test}} end
      ] ++ @fast_listener
  end

  defp client(extra),
    do: extra ++ [protocol: "round3", handler: ClientHandler, hello: %{id: "c"}] ++ @fast

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-r3-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp trials(n, fun) do
    bad = for i <- 1..n, (r = fun.(i)) != :ok, do: r
    {length(bad), Enum.take(bad, 3)}
  end

  defp hanging(n) do
    for _ <- 1..n do
      receive do
        {:hanging, pid} -> pid
      after
        1_000 -> flunk("a handler didn't start")
      end
    end
  end

  defp pair(opts \\ []) do
    at = address()
    {:ok, l} = Transport.listen(:memory, 0, [address: at] ++ opts)
    me = self()

    spawn_link(fn ->
      {:ok, s} = Transport.accept(l, 1_000)
      :ok = Transport.give(s, me)
      send(me, {:accepted, s})
    end)

    {:ok, c} = Transport.connect(:memory, nil, nil, [address: at] ++ opts, 1_000)
    assert_receive {:accepted, s}
    %{listen: l, client: c, server: s}
  end

  # =====================================================================
  # The in-BEAM socket: pairing
  # =====================================================================

  describe "memory: pairing raced by cancels" do
    test "connects and accepts that time out at once, thousands of them, leave nothing" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      %Transport{socket: {listen_pid, _}} = l
      Process.sleep(50)
      procs = length(Process.list())
      me = self()

      acceptor =
        spawn(fn ->
          loop = fn loop ->
            receive do
              :stop -> send(me, :stopped)
            after
              0 ->
                case Transport.accept(l, Enum.random(0..2)) do
                  {:ok, s} -> Transport.close(s)
                  _ -> :ok
                end

                loop.(loop)
            end
          end

          loop.(loop)
        end)

      results =
        for _ <- 1..2_000 do
          case Transport.connect(:memory, nil, nil, [address: at], Enum.random(0..2)) do
            {:ok, c} ->
              Transport.close(c)
              :ok

            {:error, e} ->
              e
          end
        end

      send(acceptor, :stop)
      assert_receive :stopped, 2_000
      Process.sleep(200)

      assert Enum.all?(results, &(&1 in [:ok, :timeout])), inspect(Enum.frequencies(results))
      assert length(Process.list()) - procs <= 0, "#{length(Process.list()) - procs} left"
      # Only its owner is monitored; nobody waits; nothing is stuck.
      assert length(Process.info(listen_pid, :monitors) |> elem(1)) == 1
      state = :sys.get_state(listen_pid)
      assert :queue.len(state.dialers) == 0 and :queue.len(state.acceptors) == 0
      assert {:message_queue_len, 0} = Process.info(self(), :message_queue_len)
      Transport.close(l)
    end
  end

  # =====================================================================
  # The in-BEAM socket: backpressure
  # =====================================================================

  describe "memory: backpressure" do
    test "frames held back by a full reader arrive whole and in order, across a hand-off" do
      {bad, examples} =
        trials(20, fn _ ->
          %{client: c, server: s, listen: l} = pair()
          frames = for i <- 1..12, do: :binary.copy(<<i>>, 300_000)
          me = self()

          writer =
            spawn_link(fn -> send(me, {:sent, Enum.map(frames, &Transport.send(c, &1))}) end)

          # The writer is held: 12 x 300 KB is past what an end holds.
          Process.sleep(20)
          held? = Process.info(writer, :current_function) |> elem(1) |> elem(0) == :gen

          # Handed on while the writer waits.
          reader =
            spawn_link(fn ->
              receive do
                :go -> send(me, {:read, for(_ <- frames, do: Transport.recv(s, 1_000))})
              end
            end)

          :ok = Transport.give(s, reader)
          send(reader, :go)

          result =
            receive do
              {:read, got} ->
                receive do
                  {:sent, sent} ->
                    cond do
                      not held? -> :writer_never_held
                      sent != List.duplicate(:ok, 12) -> {:sent, sent}
                      got != Enum.map(frames, &{:ok, &1}) -> :frames_lost_or_reordered
                      true -> :ok
                    end
                after
                  1_000 -> :writer_hung
                end
            after
              3_000 -> :reader_hung
            end

          Transport.close(c)
          Transport.close(s)
          Transport.close(l)
          result
        end)

      assert bad == 0, "#{bad}/20: #{inspect(examples)}"
    end

    test "a frame over the cap, read while a writer is held: the writer is let go, nothing hangs" do
      {bad, examples} =
        trials(20, fn _ ->
          %{client: c, server: s, listen: l} = pair()
          me = self()

          writer =
            spawn_link(fn ->
              send(me, {:sent, for(_ <- 1..4, do: Transport.send(c, :binary.copy("x", 400_000)))})
            end)

          Process.sleep(20)
          # Now the cap is lowered under the frames waiting, and one read.
          :ok = Hermetic.Transport.Memory.setopts(s.socket, packet_size: 1_000)
          read = Transport.recv(s, 500)
          after_read = Transport.send(c, "more")

          result =
            receive do
              {:sent, sent} ->
                cond do
                  read != {:error, :emsgsize} -> {:read, read}
                  Enum.any?(sent, &(&1 not in [:ok, {:error, :closed}])) -> {:sent, sent}
                  after_read != {:error, :closed} -> {:after, after_read}
                  true -> :ok
                end
            after
              1_000 -> {:writer_hung, Process.info(writer, :current_function)}
            end

          Transport.close(c)
          Transport.close(s)
          Transport.close(l)
          result
        end)

      assert bad == 0, "#{bad}/20: #{inspect(examples)}"
    end

    # Scenario: both sides stream to each other (a client casting notes
    # while its server casts blobs). Each peer is a single process that
    # both sends and reads; once both ends hold a megabyte unread, each
    # peer waits in Memory.send for the other to read, and neither can.
    # That much is TCP's deadlock too, and send_timeout ends it: the send
    # times out and Memory.send closes the sender's own end. But the peer
    # then goes on with the frame it was handling (a ping, say, answered
    # with a pong that fails too) and re-arms the socket with
    # `:ok = Transport.next(t)` (peer.ex, handle_info for data). Its own
    # end is closed, so setopts is {:error, :closed}: MatchError, and the
    # peer crashes instead of going :down.
    # Impact: F1's "declared down" becomes a crash with a stack trace on
    # both sides, every time. A client is restarted as a new pid (holders
    # of the old pid lose it), and crashes count toward its supervisor's
    # restart intensity: a few streaming clients stalling in 5 s take the
    # supervisor, and everything under it, down. Over :local the same
    # flood ends with a clean :down.
    # Severity: high.
    # Fix: in the peer, treat a failed `Transport.next/1` as the
    # connection ending (`case ... {:error, r} -> down(state, r)`), and
    # the same for `handshaken`/`next` in up/1; or check for a send that
    # failed before re-arming.
    # Since each connection has a writer (handshake revision 3), neither
    # peer is ever blocked in a write: both go on reading, so neither
    # stalls and neither goes down; a caster past the send queue is told
    # :busy. The test now holds that: both stay up, and neither crashes.
    test "both sides streaming, neither able to read: neither goes down, neither crashes" do
      {bad, examples} =
        trials(4, fn _ ->
          at = address()

          {:ok, listener} =
            Hermetic.Test.Listening.start(
              server(address: at, transport: :memory, dead_after_ms: 300, heartbeat_ms: 50)
            )

          {:ok, c} =
            GenServer.start(
              Hermetic.Peer,
              client(
                address: at,
                transport: :memory,
                dead_after_ms: 300,
                heartbeat_ms: 50,
                backoff_ms: {5_000, 5_000}
              )
            )

          true = eventually(fn -> up?(c) end)
          [{_, s}] = Hermetic.Test.Listening.peers(listener)
          mc = Process.monitor(c)
          ms = Process.monitor(s)
          big = :binary.copy("x", 500_000)

          flood = fn peer, m ->
            fn ->
              Stream.repeatedly(fn -> Hermetic.cast(peer, m) end)
              |> Stream.take(100)
              |> Enum.take_while(&(&1 == :ok))
            end
          end

          {f1, m1} = spawn_monitor(flood.(c, {:note, big}))
          {f2, m2} = spawn_monitor(flood.(s, {:blob, big}))

          for {f, m} <- [{f1, m1}, {f2, m2}] do
            receive do
              {:DOWN, ^m, _, _, _} -> :ok
            after
              30_000 -> Process.exit(f, :kill)
            end
          end

          exits =
            for {who, m} <- [client: mc, server: ms] do
              receive do
                {:DOWN, ^m, _, _, r} -> {who, r}
              after
                0 -> {who, if(up?(if(who == :client, do: c, else: s)), do: :up, else: :down)}
              end
            end

          if Process.alive?(c), do: GenServer.stop(c)
          GenServer.stop(listener)

          crashed = for {who, r} <- exits, r != :up, do: {who, r}
          if crashed == [], do: :ok, else: crashed
        end)

      assert bad == 0,
             "a peer went down or crashed in #{bad}/4 runs: #{inspect(examples, limit: 6)}"
    end
  end

  # =====================================================================
  # The in-BEAM socket: its listener's address after a crash
  # =====================================================================

  describe "memory: a listener killed outright" do
    # Scenario: a :memory Hermetic.Listener is killed outright (:kill, a
    # :brutal_kill shutdown, max_heap_size) while dialers are arriving.
    # Its Listen process isn't linked to it: it monitors its owner and
    # stops when it gets to the :DOWN, which waits behind every dial
    # already in its mailbox. Until then the address stays registered to
    # it, so the restarted listener's Memory.listen gets :eaddrinuse. The
    # supervisor restarts it again at once, and again, and gives up.
    # Impact: the listener's supervisor exceeds its restart intensity and
    # exits, taking its siblings with it; one kill under load takes down
    # the part of the tree that serves.
    # Severity: medium.
    # Fix: register the address from the owner (the process that called
    # listen/2), with the Listen pid as the value, as :local does with
    # Hermetic.Local: Registry frees a dead owner's unique key at once on
    # the next register. Or link the Listen to its owner and have it
    # unregister first thing on the owner's exit.
    test "is restarted by its supervisor at its address, under a burst of dialers" do
      Process.flag(:trap_exit, true)

      {bad, examples} =
        trials(8, fn _ ->
          at = address()

          {:ok, sup} =
            Supervisor.start_link([{Hermetic.Listener, server(transport: :memory, address: at)}],
              strategy: :one_for_one
            )

          [{_, l, _, _}] = Supervisor.which_children(sup)

          dialers =
            for _ <- 1..3_000,
                do: spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 2_000) end)

          Process.sleep(10)
          Process.exit(l, :kill)
          Process.sleep(200)
          for d <- dialers, do: Process.exit(d, :kill)

          if Process.alive?(sup) do
            Supervisor.stop(sup)
            :ok
          else
            receive do
              {:EXIT, ^sup, reason} -> {:supervisor_exited, reason}
            after
              100 -> :supervisor_gone
            end
          end
        end)

      assert bad == 0, "the supervisor gave up in #{bad}/8 runs: #{inspect(examples)}"
    end
  end

  # =====================================================================
  # Hermetic.Listener stopping
  # =====================================================================

  describe "listener: stopping" do
    # Scenario: the listening socket goes under a running listener (the
    # Listen process killed, the port closed). The acceptor's accept
    # fails, `open?` is false, the acceptor ends, and the listener stops
    # with {:shutdown, {:not_accepting, reason}}, as round 2 intended. But
    # its terminate calls Transport.unlisten on the socket that is gone:
    # for :memory, GenServer.stop on a dead pid exits :noproc; for
    # :local, :inet.sockname fails and `to_string({:error, :einval})`
    # raises Protocol.UndefinedError.
    # Impact: the listener exits with a crash (an error report, a reason
    # that isn't the documented one, so anything matching on
    # {:shutdown, {:not_accepting, _}} never sees it). For :local the
    # socket file is left behind (cleared later as stale).
    # Severity: low.
    # Fix: Memory.close_listen: catch the exit (or check Process.alive?);
    # Transport.unlisten(:local): skip the file and the Registry when
    # sockname fails, and remember the path from listen instead of
    # asking the socket for it.
    # Since #36 the acceptor finding the socket closed ends the listener
    # through the supervisor's automatic shutdown, whose reason is
    # :shutdown; the acceptor logs why.
    test "a listener whose listening socket is gone stops as :shutdown" do
      Process.flag(:trap_exit, true)

      memory =
        (fn ->
           {:ok, l} = Hermetic.Listener.start_link(server(transport: :memory, address: address()))
           %Transport{socket: {listen_pid, _}} = Hermetic.Test.Listening.socket(l)
           Process.exit(listen_pid, :kill)

           receive do
             {:EXIT, ^l, reason} -> reason
           after
             2_000 -> :no_exit
           end
         end).()

      path = Path.join(private_dir(), "gone.sock")

      local =
        (fn ->
           {:ok, l} = Hermetic.Listener.start_link(server(transport: :local, path: path))
           %Transport{socket: socket} = Hermetic.Test.Listening.socket(l)
           :gen_tcp.close(socket)

           receive do
             {:EXIT, ^l, reason} -> reason
           after
             2_000 -> :no_exit
           end
         end).()

      bad =
        for {kind, reason} <- [memory: memory, local: local],
            reason != :shutdown,
            do: {kind, reason}

      file_left = File.exists?(path)

      assert bad == [] and not file_left,
             "stopped with #{inspect(bad, limit: 4)}; :local socket file left: #{file_left}"
    end

    # Scenario: a listener stops (shut down, restarted) while clients are
    # connecting. Peers it started whose socket the acceptor hadn't
    # handed over yet sit in handle_continue(:welcome)'s receive, waiting
    # @hello_ms (5 s) for a :hermetic_go that won't come, and don't see
    # the DynamicSupervisor's shutdown; it waits its 5 s shutdown for
    # them, then kills them. Peers further on, in the handshake, call
    # the dead listener to register and exit :noproc with a crash report.
    # Impact: L4 doesn't hold for 5 s after a listener stops: its peer
    # supervisor and peers live on, alongside a restarted listener at the
    # same address; and a stop under load writes a crash report per
    # handshaking client.
    # Severity: low.
    # Fix: have the peer's wait for :hermetic_go also take {:EXIT, _, _}
    # from its parent (stop at once); and make register/2 treat a
    # listener that is gone as a refusal ({:error, :closed}), not an exit.
    test "a listener that stops mid-handshakes leaves no peer, and no peer crashes" do
      Process.flag(:trap_exit, true)

      {bad, examples} =
        trials(15, fn i ->
          at = address()
          {:ok, l} = Hermetic.Test.Listening.start(server(transport: :memory, address: at))
          sup = Hermetic.Test.Listening.peer_sup(l)

          clients =
            for j <- 1..80 do
              {:ok, c} =
                GenServer.start(
                  Hermetic.Peer,
                  client(transport: :memory, address: at, hello: %{id: "c#{j}"})
                )

              c
            end

          Process.sleep(rem(i, 3))

          peers =
            for {_, p, _, _} <- DynamicSupervisor.which_children(sup),
                is_pid(p),
                do: {p, Process.monitor(p)}

          GenServer.stop(l, :shutdown)
          Process.sleep(200)

          left = Enum.count(peers, fn {p, _} -> Process.alive?(p) end)
          sup_alive = Process.alive?(sup)

          crashed =
            for {_, m} <- peers,
                r =
                  (receive do
                     {:DOWN, ^m, _, _, r} -> r
                   after
                     0 -> :alive
                   end),
                r not in [:normal, :shutdown, :alive],
                do: r

          for c <- clients, do: GenServer.stop(c)

          if left == 0 and not sup_alive and crashed == [],
            do: :ok,
            else: %{peers_left: left, supervisor_alive: sup_alive, crashed: length(crashed)}
        end)

      assert bad == 0, "#{bad}/15 runs: #{inspect(examples)}"
    end
  end

  # =====================================================================
  # :local paths
  # =====================================================================

  describe "local: claiming a path" do
    test "listeners starting and stopping at one path from 16 processes: one at a time, each reachable, nothing left" do
      path = Path.join(private_dir(), "churn.sock")
      holders = :atomics.new(1, [])
      me = self()

      for w <- 1..16 do
        spawn_link(fn ->
          r =
            for _ <- 1..30, reduce: %{ok: 0, overlap: 0, unreachable: 0, other: []} do
              acc ->
                case Transport.listen(:local, 0, path: path, backlog: 64) do
                  {:ok, t} ->
                    acc =
                      if :atomics.add_get(holders, 1, 1) > 1,
                        do: %{acc | overlap: acc.overlap + 1},
                        else: acc

                    reached =
                      with {:ok, c} <- :gen_tcp.connect({:local, path}, 0, [active: false], 200) do
                        got = match?({:ok, _}, :gen_tcp.accept(t.socket, 200))
                        :gen_tcp.close(c)
                        got
                      end

                    acc =
                      if reached == true, do: acc, else: %{acc | unreachable: acc.unreachable + 1}

                    Process.sleep(:rand.uniform(3))
                    :atomics.sub(holders, 1, 1)
                    Transport.unlisten(t)
                    %{acc | ok: acc.ok + 1}

                  {:error, {:in_use, _}} ->
                    acc

                  {:error, e} ->
                    %{acc | other: [e | acc.other]}
                end
            end

          send(me, {:done, w, r})
        end)
      end

      rs = for w <- 1..16, do: receive(do: ({:done, ^w, r} -> r))
      assert Enum.sum(Enum.map(rs, & &1.ok)) > 0
      assert Enum.sum(Enum.map(rs, & &1.overlap)) == 0
      assert Enum.sum(Enum.map(rs, & &1.unreachable)) == 0
      assert Enum.flat_map(rs, & &1.other) == []
      refute File.exists?(path)
      assert Registry.lookup(Hermetic.Local, path) == []
    end

    test "a listener killed outright, leaving its file and registration, is started again at once" do
      Process.flag(:trap_exit, true)

      {bad, examples} =
        trials(30, fn _ ->
          path = Path.join(private_dir(), "k.sock")

          {:ok, sup} =
            Supervisor.start_link([{Hermetic.Listener, server(transport: :local, path: path)}],
              strategy: :one_for_one
            )

          [{_, l, _, _}] = Supervisor.which_children(sup)
          Process.exit(l, :kill)

          ok =
            eventually(
              fn ->
                Process.alive?(sup) and
                  match?([{_, p, _, _}] when is_pid(p) and p != l, Supervisor.which_children(sup)) and
                  match?(
                    {:ok, _},
                    :gen_tcp.connect({:local, path}, 0, [], 100)
                    |> tap(&with({:ok, s} <- &1, do: :gen_tcp.close(s)))
                  )
              end,
              10
            )

          if Process.alive?(sup), do: Supervisor.stop(sup)
          if ok, do: :ok, else: :not_restarted
        end)

      assert bad == 0, "#{bad}/30: #{inspect(examples)}"
    end

    # APFS doesn't reuse inode numbers soon, so this holds here; on a
    # filesystem that does (tmpfs, ext4), the new file can get the old
    # one's inode, and the first listener's unlisten would remove it. The
    # test is here to catch that where it can.
    test "a folder replaced under a listener: its stop leaves its successor's file" do
      dir = private_dir()
      path = Path.join(dir, "r.sock")
      {:ok, first} = Hermetic.Test.Listening.start(server(transport: :local, path: path))
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      {:ok, second} = Hermetic.Test.Listening.start(server(transport: :local, path: path))
      GenServer.stop(first)
      reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
      GenServer.stop(second)
      assert reachable
    end

    # Scenario: one path, two spellings. A listener at
    # /var/folders/…/app.sock and another at /private/var/folders/…/app.sock
    # (macOS: /var and /tmp are symlinks), or through any symlinked
    # folder, or differing in case on a case-insensitive volume. The
    # claim is keyed by Path.expand(path), which resolves none of these:
    # the :global lock and the Hermetic.Local lookup (held_here) see two
    # different paths. So the second listener falls back to clear/1's
    # connect probe, which can't tell a busy listener (backlog full) from
    # a stale file, and removes the first's live socket.
    # Impact: the round-2 fix for "a busy listener's socket is taken for
    # a stale one" is bypassed by spelling the path differently: the
    # first listener is silently cut off, clients reach the second.
    # Severity: medium.
    # Fix: key the claim by the folder's real path (resolve symlinks of
    # the folder, e.g. :file.read_link_all walk or `realpath` via the
    # folder's {dev, inode}) plus the base name, or key by the socket
    # file's {major_device, inode} instead of the spelled path.
    test "a busy listener's socket is not taken through another spelling of its path" do
      {bad, examples} =
        trials(5, fn i ->
          dir = private_dir()
          link = dir <> "-link"
          File.ln_s!(dir, link)
          on_exit(fn -> File.rm(link) end)
          path = Path.join(dir, "b#{i}.sock")

          {:ok, first} =
            Hermetic.Test.Listening.start(server(transport: :local, path: path, backlog: 1))

          acceptor = Hermetic.Test.Listening.acceptor(first)
          :erlang.suspend_process(acceptor)

          held =
            for _ <- 1..8 do
              case :gen_tcp.connect({:local, path}, 0, [], 200) do
                {:ok, s} -> s
                _ -> nil
              end
            end

          second =
            Hermetic.Test.Listening.start(
              server(transport: :local, path: Path.join(link, "b#{i}.sock"))
            )

          :erlang.resume_process(acceptor)
          for s <- held, s, do: :gen_tcp.close(s)
          GenServer.stop(first)

          case second do
            {:ok, pid} ->
              GenServer.stop(pid)
              :taken_over

            {:error, {:in_use, _}} ->
              :ok

            other ->
              other
          end
        end)

      assert bad == 0,
             "the live listener's socket was taken in #{bad}/5 runs: #{inspect(examples)}"
    end
  end

  # =====================================================================
  # Handlers across reconnects
  # =====================================================================

  # Counts hang handlers alive at once, per connection: the most ever, by
  # monitor. max_calls bounds one connection's handlers (docs/spec.md L2):
  # a server peer killed outright has its handlers killed just after it,
  # by its own supervisor, and a reconnect of the same id in that moment
  # may already run its own.
  defp collector do
    spawn_link(fn -> collect(%{}, 0, 0) end)
  end

  defp collect(alive, peak, started) do
    receive do
      {:hanging, pid} ->
        ref = Process.monitor(pid)

        # A handler is a task its server peer started: that peer is its
        # first caller. One already gone held no slot worth counting.
        case Process.info(pid, :dictionary) do
          {:dictionary, dict} ->
            [peer | _] = Keyword.fetch!(dict, :"$callers")
            alive = Map.put(alive, pid, peer)
            here = Enum.count(alive, fn {_, p} -> p == peer end)
            collect(alive, max(peak, here), started + 1)

          nil ->
            Process.demonitor(ref, [:flush])
            collect(alive, peak, started + 1)
        end

      {:DOWN, _, :process, pid, _} ->
        collect(Map.delete(alive, pid), peak, started)

      {:report, to} ->
        send(to, {:report, peak, started})
        collect(alive, peak, started)
    end
  end

  describe "peer: calls in flight across reconnect churn" do
    test "answers reach only their own caller, and never more than max_calls handlers run" do
      # On one connection: see collector/0.
      count = collector()
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          [authenticate: fn h -> {:ok, h.id, %{test: count}} end] ++
            server(transport: :memory, address: at, max_calls: 5)
        )

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, hello: %{id: "x"}))

      assert eventually(fn -> up?(c) end)
      stop = :atomics.new(1, [])
      test = self()

      for k <- 1..20 do
        spawn_link(fn ->
          loop = fn loop, i, wrong ->
            if :atomics.get(stop, 1) == 1 do
              send(test, {:wrong, wrong})
            else
              n = k * 1_000_000 + i

              r =
                if rem(i, 5) == 0,
                  do: Hermetic.call(c, :hang, 50),
                  else: Hermetic.call(c, {:slow, Enum.random(0..20), n}, 100)

              wrong =
                case r do
                  {:ok, {:slow, ^n}} -> wrong
                  {:ok, other} -> [{n, other} | wrong]
                  {:error, _} -> wrong
                end

              loop.(loop, i + 1, wrong)
            end
          end

          loop.(loop, 0, [])
        end)
      end

      # Cut the connection every 15 ms: kill the server peer, or its end.
      for j <- 1..100 do
        Process.sleep(15)

        case Hermetic.peers(listener) do
          [{_, s}] ->
            if rem(j, 2) == 0 do
              Process.exit(s, :kill)
            else
              case :sys.get_state(s, 100) do
                %{transport: %Transport{socket: e}} when is_pid(e) -> Process.exit(e, :kill)
                _ -> :ok
              end
            end

          _ ->
            :ok
        end
      end

      :atomics.put(stop, 1, 1)

      wrong =
        for _ <- 1..20, reduce: [] do
          acc -> receive do: ({:wrong, w} -> w ++ acc)
        end

      Process.sleep(100)
      send(count, {:report, self()})
      assert_receive {:report, peak, started}
      # Since round 4 a client's backoff resets only after a connection has
      # stayed up a heartbeat, so under this churn (a kill every 15 ms) it
      # spends more time waiting, and fewer calls get through.
      assert started > 0, "no hang handler started; the churn exercised nothing"
      assert wrong == [], "answers to other calls: #{inspect(Enum.take(wrong, 3))}"
      assert peak <= 5, "#{peak} handlers ran at once on one connection for max_calls: 5"
    end

    # Scenario: client identity "x" has max_calls handlers running on its
    # connection A, and A's server peer is blocked in a send (the client
    # stopped reading, and the server application is casting to it: a
    # broadcast, a stream). A new connection B says hello as "x". The
    # listener registers B and sends :replaced to A's peer, but A's peer
    # is inside Memory.send (or gen_tcp's send) and handles nothing for up
    # to send_timeout (dead_after, 45 s by default): not :replaced, not
    # anything. A's handlers run on; B starts max_calls more. Over TCP
    # the same: a client that stops reading can hold each old connection
    # for send_timeout.
    # Impact: L2/L4's "max_calls bounds what one client can have running,
    # across reconnects" fails: a client that stops reading and
    # reconnects every second runs max_calls x 45 handlers at once, and
    # "newest wins" doesn't stop the old connection speaking either.
    # Severity: high (an authenticated client can exhaust the server).
    # Fix: don't leave stopping a replaced connection to the replaced peer
    # itself: the listener (which knows the old pid) kills the old peer
    # outright, or the peer's handlers are linked to / supervised by
    # something the listener can stop; or move sends out of the peer
    # process (a writer process per connection), so the peer stays able
    # to handle :replaced and its heartbeat while a send waits.
    test "a replaced connection blocked in a send: its handlers don't run on beside its replacement's" do
      test = self()
      at = address()

      {:ok, listener} =
        Hermetic.Listener.start_link(
          [authenticate: fn h -> {:ok, h.id, %{test: test}} end] ++
            server(transport: :memory, address: at, max_calls: 5, dead_after_ms: 3_000)
        )

      {:ok, a} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: at, hello: %{id: "x"}, dead_after_ms: 3_000)
        )

      assert eventually(fn -> up?(a) end)
      for _ <- 1..5, do: spawn(fn -> Hermetic.call(a, :hang, 60_000) end)
      first = hanging(5)
      [{_, server_a}] = Hermetic.Test.Listening.peers(listener)

      # A stops reading; the server application keeps casting to it.
      :erlang.suspend_process(a)
      big = :binary.copy("x", 500_000)
      spawn(fn -> for _ <- 1..6, do: Hermetic.cast(server_a, {:blob, big}) end)
      Process.sleep(200)

      {:ok, b} =
        Hermetic.Peer.start_link(
          client(transport: :memory, address: at, hello: %{id: "x"}, dead_after_ms: 3_000)
        )

      assert eventually(fn -> up?(b) end)
      for _ <- 1..5, do: spawn(fn -> Hermetic.call(b, :hang, 60_000) end)
      second = hanging(5)
      Process.sleep(300)

      alive = Enum.count(first ++ second, &Process.alive?/1)
      old_alive = Process.alive?(server_a)
      :erlang.resume_process(a)

      assert alive <= 5,
             "#{alive} handlers run at once for client \"x\", max_calls: 5 " <>
               "(the replaced connection's peer alive: #{old_alive})"
    end
  end
end
