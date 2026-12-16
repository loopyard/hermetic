defmodule Hermetic.Round2.Handlers do
  @moduledoc false

  # A handler that never answers, and says where it runs.
  def hang(peer) do
    if pid = peer.assigns[:test], do: send(pid, {:hanging, self()})
    Process.sleep(:infinity)
  end

  def echo(n), do: {:echo, n}
  def note(text, peer), do: if(pid = peer.assigns[:test], do: send(pid, {:noted, text}))
  def blob(data, peer), do: if(pid = peer.assigns[:test], do: send(pid, {:blob, byte_size(data)}))

  # A telemetry handler: when a server peer of a test that asked comes up,
  # it casts a frame bigger than max_hello at once, from another process,
  # as an application reacting to :up would.
  def on_up(_event, _measurements, %{role: :server, id: {:r2big, _, size}}, _config) do
    me = self()
    spawn(fn -> Hermetic.cast(me, {:blob, :binary.copy("x", size)}) end)
  end

  def on_up(_event, _measurements, _meta, _config), do: :ok

  # Forwards connection events of the protocol "round2" to a test.
  def forward(event, _measurements, %{name: "round2"} = meta, test),
    do: send(test, {:telemetry, event, meta.role, meta.reason})

  def forward(_event, _measurements, _meta, _test), do: :ok
end

defmodule Hermetic.Round2.ServerHandler do
  @moduledoc false
  # The listener's side of the protocol "round2".
  @behaviour Hermetic.Handler
  alias Hermetic.Round2.Handlers

  @impl true
  def handle_call(:hang, peer), do: Handlers.hang(peer)
  def handle_call({:echo, n}, _peer) when is_integer(n), do: Handlers.echo(n)

  @impl true
  def handle_cast({:note, text}, peer) when is_binary(text), do: Handlers.note(text, peer)
end

defmodule Hermetic.Round2.ClientHandler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, peer) when is_binary(data) and byte_size(data) <= 500_000,
    do: Hermetic.Round2.Handlers.blob(data, peer)
end

defmodule Hermetic.Round2StressTest do
  @moduledoc """
  Round two of stress tests: the in-BEAM socket raced at its ends, the
  Unix socket's path, the peer's life around `version`, the listener's
  newest-wins, and churn. Seventeen of these failed on af64406; each
  says the scenario, the impact, a severity and the fix, and now holds
  it. Timing-
  sensitive ones run their scenario many times in one test and report
  how many runs went wrong.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Hermetic.Transport
  alias Hermetic.Round2.{ServerHandler, ClientHandler}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp address, do: {:round2, make_ref()}

  defp listen(opts) do
    test = self()

    defaults =
      [
        transport: :memory,
        protocol: "round2",
        handler: ServerHandler,
        authenticate: fn hello -> {:ok, hello.id, %{test: test}} end
      ] ++ @fast_listener

    opts = Keyword.merge(defaults, opts)
    start_supervised!({Hermetic.Listener, opts}, id: make_ref())
  end

  defp dial(opts) do
    defaults =
      [
        transport: :memory,
        protocol: "round2",
        handler: ClientHandler,
        hello: %{id: "c"},
        assigns: %{test: self()}
      ] ++ @fast

    start_supervised!({Hermetic.Peer, Keyword.merge(defaults, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-r2-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # Runs `fun` `n` times; gives how many runs returned something other
  # than :ok, and the first few of those.
  defp trials(n, fun) do
    bad = for i <- 1..n, (r = fun.(i)) != :ok, do: r
    {length(bad), Enum.take(bad, 3)}
  end

  # =====================================================================
  # The in-BEAM socket
  # =====================================================================

  describe "memory: a dialer that goes while it waits to be accepted" do
    # Scenario: a process dials a :memory listener and exits (killed,
    # timed out and gone, its supervisor stopping) before an acceptor
    # takes it. When an acceptor comes, `Listen.pair/1` starts an end
    # owned by the dead dialer; that end sees its owner's :DOWN (already
    # in its mailbox from init) and stops, so `:ok = GenServer.call(a,
    # {:other, b})` exits and takes the Listen process with it.
    # Impact: the listening address is gone. Every later dial is
    # :econnrefused, and the acceptor waiting in it gets {:error, :closed}.
    # Severity: high (one dead dialer ends the listener for everyone; S4).
    # Fix: in pair/1, don't match on :ok: start the ends, wire them with
    # calls that tolerate a dead end (or send {:other, pid} as a message
    # and monitor), and if the dialer's end is gone, put the acceptor
    # back at the head of the queue instead of crashing.
    test "does not end the listen process" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      %Transport{socket: {listen, _}} = l

      dialer = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      assert eventually(fn -> :sys.get_state(listen).dialers |> :queue.len() == 1 end)
      Process.exit(dialer, :kill)
      refute Process.alive?(dialer)

      # The acceptor gets the dead dialer, or nothing; either way the
      # listener must still be there for the next one.
      _ = Transport.accept(l, 200)
      assert Process.alive?(listen), "the Listen process died with the dead dialer"

      me = self()

      spawn(fn ->
        send(me, {:dialed, Transport.connect(:memory, nil, nil, [address: at], 1_000)})
      end)

      assert {:ok, _} = Transport.accept(l, 1_000)
      assert_receive {:dialed, {:ok, _}}, 1_000
    end

    # Scenario: the same, through Hermetic.Listener. Its acceptor is
    # busy (here: suspended, standing in for start_child/give under a
    # burst) while one client takes the accept already queued and a
    # second dials and is killed while queued.
    # Impact: Listen crashes; the acceptor's accept answers
    # {:error, :closed}, `Transport.open?/1` is false, so the acceptor
    # returns normally; the Listener ignores an :EXIT :normal and stays
    # alive accepting nothing: a zombie no supervisor restarts. Its
    # terminate then crashes on GenServer.stop of the dead listen pid.
    # Severity: high (silent total outage of a :memory listener).
    # Fix: the Listen fix above; and the Listener should treat its
    # acceptor ending for any reason as fatal ({:stop, ...}) so a
    # supervisor restarts it; close_listen should tolerate a dead pid.
    test "does not leave Hermetic.Listener a zombie that accepts nothing" do
      at = address()
      listener = listen(address: at)
      acceptor = Hermetic.Test.Listening.acceptor(listener)
      %Transport{socket: {listen, _}} = Hermetic.Test.Listening.socket(listener)

      :erlang.suspend_process(acceptor)

      # Takes the accept the acceptor queued before it was suspended.
      first = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      # Waits in the queue, then goes.
      second = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      assert eventually(fn -> :sys.get_state(listen).dialers |> :queue.len() == 1 end)
      Process.exit(second, :kill)
      Process.exit(first, :kill)
      :erlang.resume_process(acceptor)
      Process.sleep(200)

      assert Process.alive?(listener)
      client = dial(address: at)

      assert eventually(fn -> up?(client) end, 50),
             "the listener is alive but no client can connect (Listen alive? #{Process.alive?(listen)})"
    end

    # The same, with nothing suspended: dialers killed at random moments
    # during connect, as clients stopped by their supervisors would be.
    test "churn: dialers killed mid-connect never stop the listener serving" do
      {bad, _} =
        trials(20, fn _ ->
          at = address()
          listener = listen(address: at)

          for _ <- 1..300 do
            pid = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
            # Sometimes before it dials, sometimes after, sometimes while.
            if :rand.uniform(2) == 1, do: Process.sleep(0)
            Process.exit(pid, :kill)
          end

          client = dial(address: at)
          if eventually(fn -> up?(client) end, 50), do: :ok, else: {:dead, listener}
        end)

      assert bad == 0, "listener stopped serving in #{bad}/20 runs"
    end
  end

  describe "memory: timeouts that leave the other side holding a connection" do
    # Scenario: Memory.connect times out (no acceptor in time), but its
    # dial stays queued in Listen. When an acceptor comes, it is paired
    # with an end owned by the dialer, which still runs and never learns
    # of it (its reply went to a dead alias).
    # Impact: the acceptor gets a connection to no one that never closes
    # while the dialer lives, and the dialer's end process leaks (one per
    # timed-out connect, for the dialer's lifetime). gen_tcp closes a
    # socket whose connect timed out.
    # Severity: medium (leak and a ghost connection; a server peer would
    # hold it until its hello timeout, the dialer's end forever).
    # Fix: on a call timeout, tell Listen to drop the dialer (a cancel
    # call keyed by `from`), or have pair/1 check the dialer is still
    # waiting (e.g. use a monitor/alias and a {:cancel, ref} message).
    test "a connect that timed out is not accepted later" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      assert {:error, :timeout} = Transport.connect(:memory, nil, nil, [address: at], 20)

      # Nobody is dialing any more: an accept should not get a connection.
      result = Transport.accept(l, 200)

      case result do
        {:ok, %Transport{socket: b}} ->
          other = :sys.get_state(b).other

          flunk(
            "accept got a connection to a dial that had timed out; its end #{inspect(other)} " <>
              "is alive (#{Process.alive?(other)}) and owned by the test process"
          )

        _ ->
          :ok
      end
    end

    # Scenario: the mirror image. Memory.accept times out but its accept
    # stays queued; the next dialer is paired with it.
    # Impact: that dialer gets {:ok, socket} to an end owned by a process
    # that stopped waiting: it is never read; a hello sent on it waits
    # out its timeout. The accept-side end leaks while that process lives.
    # Severity: low for Hermetic (its Listener accepts with :infinity),
    # medium for anyone using the transport as the gen_tcp it imitates.
    # Fix: as above, cancel the queued accept on timeout.
    test "an accept that timed out does not swallow the next dialer" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      assert {:error, :timeout} = Transport.accept(l, 20)

      me = self()

      spawn(fn ->
        send(me, {:dialed, Transport.connect(:memory, nil, nil, [address: at], 300)})
      end)

      # With nobody accepting, a dial should time out, not connect.
      assert_receive {:dialed, result}, 1_000
      assert result == {:error, :timeout}, "dialed into an accept that had timed out"
    end
  end

  describe "memory: the frame cap is applied when a frame arrives, not when it is read" do
    # Scenario: the server finishes the handshake, raises its cap to
    # max_frame and at once sends a frame bigger than max_hello (64 KB),
    # here a cast from a process reacting to telemetry's :up. The
    # client's end still has the handshake's cap: the client's connector
    # hasn't yet read :ready, handed the socket over and called
    # `handshaken/2`. Memory checks the cap as the frame arrives, so the
    # client end records :emsgsize, and the client's first `next` gets
    # an error instead of the frame. gen_tcp holds the bytes in the
    # kernel and frames them when read, under the cap set by then.
    # Impact: the cast is lost and the connection is dropped right after
    # it came up; if the server does this on every :up the client never
    # stays connected. Only over :memory.
    # Severity: medium.
    # Fix: in Memory, queue frames as they come and check `size` in
    # deliver/1, when a frame is handed over (as gen_tcp does on read).
    # Alone, the server rarely wins the race; a burst of clients (as
    # after a server restart) makes it common.
    test "a frame over max_hello sent right after :ready reaches the client (memory)" do
      {rounds, lost} = big_after_ready(5, 100, :memory)

      assert lost == 0,
             "#{lost} of 500 connections were lost to :emsgsize, in #{rounds}/5 rounds"
    end

    # The same over a Unix socket holds: gen_tcp frames when it reads.
    test "a frame over max_hello sent right after :ready reaches the client (local)" do
      {rounds, lost} = big_after_ready(3, 100, :local)

      assert lost == 0,
             "#{lost} of 300 connections were lost to :emsgsize, in #{rounds}/3 rounds"
    end

    # Scenario: the other direction of the same root cause. A dialer
    # sends a frame bigger than max_hello as its first frame, at once.
    # The server end was made with the listener's cap (max_frame, 1 MB);
    # the server peer lowers it to max_hello only after the acceptor has
    # started it and handed it the socket. A frame that arrived before
    # that is taken whole, and decoded.
    # Impact: S2 "nothing over max_hello before the handshake" does not
    # hold over :memory: a hello up to max_frame is held and decoded.
    # Severity: low (both ends share a BEAM, which :memory trusts), but
    # it is the cap the server relies on before the client is proven.
    # Fix: as above (check the cap on delivery), or make the accepted end
    # with max_hello's cap rather than max_frame's.
    test "a first frame over max_hello is refused as too big, not decoded" do
      at = address()
      _listener = listen(address: at)

      {bad, examples} =
        trials(30, fn _ ->
          {:ok, t} = Transport.connect(:memory, nil, nil, [address: at], 1_000)

          big =
            {:hello, <<5::32>>, "round2", :binary.copy("x", 200_000), <<1_048_576::32>>,
             :crypto.strong_rand_bytes(32)}

          :ok = Transport.send(t, :erlang.term_to_binary(big))

          answer =
            case Transport.recv(t, 2_000) do
              {:ok, frame} -> :erlang.binary_to_term(frame)
              error -> error
            end

          Transport.close(t)

          case answer do
            {:refused, :emsgsize} -> :ok
            # Closed without a word is fine too.
            {:error, :closed} -> :ok
            other -> other
          end
        end)

      assert bad == 0,
             "a 200 KB first frame was taken and decoded in #{bad}/30 runs: #{inspect(examples)}"
    end
  end

  # `rounds` rounds of `n` clients dialing at once; each server peer
  # casts a 100 KB blob the moment it is up. Gives the rounds in which a
  # connection was lost to :emsgsize, and how many such losses in all.
  defp big_after_ready(rounds, n, kind) do
    handler = {:r2big, make_ref()}

    :telemetry.attach(
      handler,
      [:hermetic, :connection, :up],
      &Hermetic.Round2.Handlers.on_up/4,
      nil
    )

    downs = {:r2downs, make_ref()}

    :telemetry.attach(
      downs,
      [:hermetic, :connection, :down],
      &Hermetic.Round2.Handlers.forward/4,
      self()
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      :telemetry.detach(downs)
    end)

    losses =
      for round <- 1..rounds do
        where =
          case kind do
            :memory -> [address: address()]
            :local -> [path: Path.join(private_dir(), "r2-#{round}.sock")]
          end

        test = self()

        listener =
          listen(
            [
              transport: kind,
              authenticate: fn h -> {:ok, {:r2big, h.id, 100_000}, %{test: test}} end
            ] ++ where
          )

        clients = for i <- 1..n, do: dial([transport: kind, hello: %{id: "big#{i}"}] ++ where)
        # Every client gets its blob in the end (it reconnects if not).
        for _ <- 1..n, do: assert_receive({:blob, 100_000}, 10_000)
        Process.sleep(100)
        lost = count_messages({:telemetry, [:hermetic, :connection, :down], :client, :emsgsize})
        for c <- clients, do: stop_supervised(find_child_id(c))
        stop_supervised(find_child_id(listener))
        flush_all()
        lost
      end

    {Enum.count(losses, &(&1 > 0)), Enum.sum(losses)}
  end

  defp count_messages(pattern, count \\ 0) do
    receive do
      ^pattern -> count_messages(pattern, count + 1)
    after
      0 -> count
    end
  end

  defp flush_all do
    receive do
      _ -> flush_all()
    after
      0 -> :ok
    end
  end

  describe "memory: handing a socket on" do
    # Scenario: an owner in active: :once gets a frame as a message, then
    # hands the socket to another process before reading it.
    # gen_tcp:controlling_process moves the socket's messages already in
    # the old owner's mailbox to the new one; Memory's does not.
    # Impact: the frame stays with the old owner; the new owner never
    # sees it. Hermetic itself always hands over in active: false, so
    # this is the transport not doing what it says it imitates.
    # Severity: low.
    # Fix: in controlling_process/2 (run by the owner), set active: false,
    # receive any {:hermetic_memory*, socket, ...} messages and re-send
    # them to the new owner before the give, as inet does.
    test "moves frames already delivered to the old owner, as gen_tcp does" do
      %{client: c, server: s} = pair()
      :ok = Transport.next(s)
      :ok = Transport.send(c, "one")
      %Transport{socket: spid} = s

      assert eventually(fn ->
               Process.info(self(), :messages)
               |> elem(1)
               |> Enum.any?(&match?({:hermetic_memory, ^spid, _}, &1))
             end)

      me = self()

      heir =
        spawn(fn ->
          receive do
            :go ->
              receive do
                {:hermetic_memory, ^spid, frame} -> send(me, {:heir_got, frame})
              after
                500 -> send(me, :heir_got_nothing)
              end
          end
        end)

      :ok = Transport.give(s, heir)
      send(heir, :go)
      assert_receive {:heir_got, "one"}, 1_000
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

  describe "memory: a reader that stops reading" do
    # Scenario: one end's owner stops reading (busy, suspended, stuck).
    # The other side keeps sending. Over gen_tcp the kernel's buffers fill,
    # send blocks, and after send_timeout the socket closes (Transport's
    # moduledoc). Memory.send casts to the other end and returns :ok at
    # once, always: nothing pushes back, and the frames pile up in the
    # reading end's process.
    # Impact: memory grows without bound for as long as the reader is
    # stuck (for a Hermetic peer, until dead_after, at whatever rate the
    # sender manages); L1 "a flood closes the connection rather than
    # filling memory" doesn't hold over :memory. F1 still holds (the
    # heartbeat catches the silence, see the green test below).
    # Severity: medium.
    # Fix: bound the queue in the receiving end (bytes or frames, say a
    # socket buffer's worth), and make send a call that the receiving end
    # answers only when there is room, with send_timeout ->
    # {:error, :timeout} and the connection closed.
    test "sends are pushed back, not queued without bound" do
      # A send waits on a reader that has stopped, as over TCP, and past
      # send_timeout the socket closes.
      %{client: c, server: s} = pair(send_timeout: 200)
      frame = :binary.copy("x", 32_768)

      # 1,000 frames, 32 MB, to an end nobody reads.
      results = for _ <- 1..1_000, do: Transport.send(c, frame)
      %Transport{socket: spid} = s
      {:message_queue_len, _} = Process.info(spid, :message_queue_len)
      queued = :sys.get_state(spid).frames |> :queue.len()

      assert Enum.any?(results, &(&1 != :ok)),
             "all 1,000 sends said :ok; #{queued} frames (#{div(queued * 32, 1024)} MB) wait in the reader's end"
    end

    test "F1 holds anyway: a peer whose other side stops reading is down within dead_after" do
      at = address()
      listener = listen(address: at)
      client = dial(address: at, dead_after_ms: 400, heartbeat_ms: 100)
      assert eventually(fn -> up?(client) end)
      [{_, server}] = Hermetic.Test.Listening.peers(listener)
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

  describe "memory: ordering and closes" do
    property "frames sent then a close arrive whole, in order, then the close, in either mode" do
      check all(
              frames <- list_of(binary(max_length: 64), max_length: 30),
              mode <- member_of([:passive, :active]),
              max_runs: 50
            ) do
        %{client: c, server: s, listen: l} = pair()
        for f <- frames, do: :ok = Transport.send(c, f)
        Transport.close(c)

        got = drain(s, mode, [])
        assert got == Enum.map(frames, &{:data, &1}) ++ [:closed]
        Transport.close(s)
        Transport.close(l)
      end
    end

    test "a close racing a send: the send is :ok and delivered, or {:error, :closed}; never a hang" do
      {bad, examples} =
        trials(200, fn _ ->
          %{client: c, server: s, listen: l} = pair()
          t = Task.async(fn -> Transport.send(c, "x") end)
          Transport.close(c)
          r = Task.await(t, 1_000)
          got = drain(s, :passive, [])
          Transport.close(s)
          Transport.close(l)

          case {r, got} do
            {:ok, [{:data, "x"}, :closed]} -> :ok
            {{:error, :closed}, [:closed]} -> :ok
            # Sent from the end before it stopped, but the send's reply
            # was lost to the stop: allowed (it may have happened).
            {{:error, :closed}, [{:data, "x"}, :closed]} -> :ok
            other -> other
          end
        end)

      assert bad == 0, "#{bad}/200: #{inspect(examples)}"
    end
  end

  defp drain(s, :passive, acc) do
    case Transport.recv(s, 500) do
      {:ok, f} -> drain(s, :passive, [{:data, f} | acc])
      {:error, :closed} -> Enum.reverse([:closed | acc])
      other -> Enum.reverse([other | acc])
    end
  end

  defp drain(%Transport{} = s, :active, acc) do
    Transport.next(s)

    receive do
      message ->
        case Transport.classify(s, message) do
          {:data, f} -> drain(s, :active, [{:data, f} | acc])
          :closed -> Enum.reverse([:closed | acc])
          other -> Enum.reverse([other | acc])
        end
    after
      500 -> Enum.reverse([:timeout | acc])
    end
  end

  # =====================================================================
  # The Unix socket
  # =====================================================================

  describe "local: the socket file" do
    # Scenario: `path:` names a file that is not a socket (a typo, a
    # config pointing at the wrong thing). `clear/1` tries to connect,
    # fails, and deletes whatever is there.
    # Impact: the listener silently deletes a regular file of the user's.
    # Severity: medium (data loss on misconfiguration).
    # Fix: in clear/1, File.lstat the path first and remove it only if
    # its type is :other (a socket); otherwise {:error, {:not_a_socket, path}}.
    test "a regular file at the path is not deleted" do
      path = Path.join(private_dir(), "notes.txt")
      File.write!(path, "precious")

      result =
        Hermetic.Test.Listening.start(
          transport: :local,
          path: path,
          protocol: "round2",
          handler: ServerHandler
        )

      case result do
        {:ok, pid} -> GenServer.stop(pid)
        _ -> :ok
      end

      assert File.read(path) == {:ok, "precious"},
             "starting a listener (#{inspect(result)}) deleted the regular file at #{path}"
    end

    # Scenario: two listeners start at the same path at once (a restart
    # racing its old self, two instances of one program). Each `clear/1`
    # may find nothing answering and remove the path, and each binds; one
    # can remove the file the other has just bound. Seen both ways:
    # both start (one listening on an unlinked file nobody can reach),
    # or both fail, each with {:not_private, dir, "it belongs to another
    # user"} (its chmod/stat of a path the other removed failed, which
    # the else branch misreports) after removing the path again.
    # Impact: an unreachable "running" listener, or no listener and a
    # misleading error.
    # Severity: medium.
    # Fix: take a lock file (File.open with :exclusive on path <> ".lock")
    # around clear+bind, or bind to a temporary name and rename(2) into
    # place only when nothing answers.
    test "two listeners starting at one path: exactly one starts, and it is reachable" do
      {bad, examples} =
        trials(30, fn i ->
          path = Path.join(private_dir(), "race-#{i}.sock")
          opts = [transport: :local, path: path, protocol: "round2", handler: ServerHandler]
          Process.flag(:trap_exit, true)

          results =
            [1, 2]
            |> Enum.map(fn _ ->
              Task.async(fn -> Hermetic.Test.Listening.start(opts) end)
            end)
            |> Enum.map(&Task.await/1)

          started = for {:ok, pid} <- results, do: pid
          reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
          for pid <- started, do: GenServer.stop(pid)

          if length(started) == 1 and reachable, do: :ok, else: {started, reachable, results}
        end)

      assert bad == 0, "#{bad}/30: #{inspect(examples)}"
    end

    # Scenario: a live listener whose kernel backlog is full (its
    # acceptor busy, a burst) refuses connects: on macOS with
    # ECONNREFUSED, the same answer a socket file with nothing behind it
    # gives. A second listener's clear/1 takes it for stale, removes it
    # and binds its own. When the first then stops, its terminate removes
    # the path, which is now the second's.
    # Impact: a live listener is silently taken over (new clients reach
    # the second), and later the second is made unreachable too.
    # Severity: medium.
    # Fix: a connect can't tell busy from gone, so don't decide by one:
    # hold a lock beside the socket for the listener's life (a
    # path <> ".lock" file created :exclusive, holding an OS pid checked
    # for liveness, or flock through a port) and remove the socket only
    # when the lock is free; and in terminate, remove the path only if
    # its inode is still the one this listener bound.
    test "a busy listener's socket is not taken for a stale one" do
      {bad, examples} =
        trials(10, fn i ->
          path = Path.join(private_dir(), "busy-#{i}.sock")
          base = [transport: :local, path: path, protocol: "round2", handler: ServerHandler]
          {:ok, first} = Hermetic.Test.Listening.start(base ++ [backlog: 1])
          acceptor = Hermetic.Test.Listening.acceptor(first)
          :erlang.suspend_process(acceptor)

          # Fill the backlog: connects that nobody accepts.
          held =
            for _ <- 1..8 do
              case :gen_tcp.connect({:local, path}, 0, [], 200) do
                {:ok, s} -> s
                _ -> nil
              end
            end

          # What clear/1 will see.
          probe = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 500)
          second = Hermetic.Test.Listening.start(base)
          :erlang.resume_process(acceptor)
          for s <- held, s, do: :gen_tcp.close(s)
          GenServer.stop(first)

          case second do
            {:ok, pid} ->
              exists? = File.exists?(path)
              GenServer.stop(pid)
              {:taken_over, probe: probe, second_file_left_after_first_stopped: exists?}

            {:error, {:in_use, ^path}} ->
              :ok
          end
        end)

      assert bad == 0, "a live listener's path was taken in #{bad}/10 runs: #{inspect(examples)}"
    end

    # The terminate half on its own: a listener whose path was taken
    # over (by the race or the backlog case above) removes the newer
    # listener's socket file when it stops.
    test "a listener that stops removes only its own socket file" do
      dir = private_dir()
      path = Path.join(dir, "mine.sock")
      base = [transport: :local, path: path, protocol: "round2", handler: ServerHandler]
      {:ok, first} = Hermetic.Test.Listening.start(base)
      # The path is taken over (here by hand, as clear/1 does above).
      File.rm!(path)
      {:ok, second} = Hermetic.Test.Listening.start(base)
      GenServer.stop(first)

      reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
      GenServer.stop(second)
      assert reachable, "the first listener's terminate removed the second's socket file"
    end
  end

  # =====================================================================
  # The peer
  # =====================================================================

  describe "peer: handlers outlive their connection" do
    # Scenario: a client makes calls whose handlers run long (or hang),
    # then its connection ends (it stops, reconnects, or is cut). The
    # server peer forgets them (`running: %{}`) and exits, but each
    # handler was spawn_monitor'ed, not linked, so it runs on.
    # Impact: L4 ("a connection that ends leaves no process") is broken,
    # and L2's max_calls bounds handlers per connection, not per client:
    # a client that makes max_calls slow calls, drops and reconnects,
    # again and again, has the server run unboundedly many at once.
    # Severity: high (an authenticated client can exhaust the server).
    # Fix: in down/2 and terminate/2, Process.exit(pid, :kill) every
    # handler in `running` (they can't answer anyone now), as the inbox
    # is killed already.
    test "a handler still running when its connection ends is stopped" do
      at = address()
      _listener = listen(address: at, max_calls: 5)
      client = dial(address: at, hello: %{id: "h"})
      assert eventually(fn -> up?(client) end)

      for _ <- 1..5, do: spawn(fn -> Hermetic.call(client, :hang, 60_000) end)
      handlers = hanging(5)

      stop_supervised!(find_child_id(client))
      Process.sleep(200)

      alive = Enum.count(handlers, &Process.alive?/1)
      assert alive == 0, "#{alive}/5 handlers still run after their connection ended"
    end

    test "max_calls bounds what one client can have running, across reconnects" do
      at = address()
      listener = listen(address: at, max_calls: 5)

      handlers =
        for round <- 1..6, reduce: [] do
          acc ->
            client = dial(address: at, hello: %{id: "r#{round}"})
            assert eventually(fn -> up?(client) end)
            for _ <- 1..5, do: spawn(fn -> Hermetic.call(client, :hang, 60_000) end)
            got = hanging(5)
            # The connection is cut, as a misbehaving client would.
            [{_, server}] =
              Enum.filter(Hermetic.peers(listener), fn {id, _} -> id == "r#{round}" end)

            Process.exit(server, :kill)
            stop_supervised!(find_child_id(client))
            acc ++ got
        end

      Process.sleep(100)
      alive = Enum.count(handlers, &Process.alive?/1)
      assert alive <= 5, "#{alive} handlers run at once for max_calls: 5"
    end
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

  # The id start_supervised! gave the child with this pid.
  defp find_child_id(pid) do
    {:ok, sup} = ExUnit.fetch_test_supervisor()
    {id, _, _, _} = Enum.find(Supervisor.which_children(sup), &(elem(&1, 1) == pid))
    id
  end

  describe "peer: a cast on a connection already gone" do
    # Scenario: the connection has ended (the other side's end is gone)
    # but the peer hasn't processed the close yet when a cast reaches it.
    # handle_call({:cast, ...}) calls send_frame, which returns
    # {:error, :closed} (and posts :hermetic_send_failed), and then
    # replies :ok regardless.
    # Impact: cast/2 says :ok, "on its way", for a cast that the socket
    # refused; its doc says a cast to a peer that is down answers
    # {:error, :disconnected}. broadcast/2 counts it as sent. The caller
    # can't resend what it doesn't know was lost (C3/L5 in small).
    # Severity: low-medium.
    # Fix: in handle_call({:cast, ...}), reply {:error, :disconnected}
    # when send_frame returns {:error, _}. Since casts are numbered and
    # acknowledged (Hermetic.Casts) the answer is {:error, :interrupted}:
    # the write may be half out, so it is not "never sent", and it is not
    # held to be handed back either, so it is told here, once.
    # Since writes are a writer process's (handshake revision 3), a cast
    # is :ok once queued and never written in the caller's call: one the
    # socket then refuses is held, unacknowledged, and handed back when
    # the connection ends. Told once, still: there, not here.
    test "is not answered :ok when the socket refused it, without being handed back" do
      at = address()
      # No heartbeat in the time this takes: one landing while the client
      # is suspended is held by its end of the link, which then waits to
      # be read before it says the other end has gone.
      quiet = [heartbeat_ms: 60_000, dead_after_ms: 180_000]
      listener = listen([address: at] ++ quiet)
      client = dial([address: at] ++ quiet)
      assert eventually(fn -> up?(client) end)
      [{_, server}] = Hermetic.Test.Listening.peers(listener)
      end_pid = :sys.get_state(client).transport.socket
      client_ref = Hermetic.watch(client)

      :sys.suspend(client)
      caster = Task.async(fn -> Hermetic.cast(client, {:note, "lost"}) end)
      assert eventually(fn -> Process.info(client, :message_queue_len) |> elem(1) >= 1 end)

      Process.exit(server, :kill)
      assert eventually(fn -> not Process.alive?(end_pid) end)
      :sys.resume(client)

      assert Task.await(caster) == :ok
      assert_receive {:hermetic, ^client_ref, {:unacknowledged, [{:note, "lost"}]}}, 2_000
    end
  end

  describe "peer: telemetry" do
    # Scenario: a peer that is up is stopped (its supervisor shuts it
    # down, GenServer.stop). terminate/2 tells watchers :down but emits
    # no [:hermetic, :connection, :down].
    # Impact: telemetry shows an :up with no :down; a gauge of connected
    # peers built from these events drifts upward on every deploy/stop.
    # Severity: low.
    # Fix: in terminate/2, when status is :up, also call
    # Hermetic.Telemetry.connection(state, :down, {:shutdown, reason}).
    test "every :up is followed by a :down, including when the peer is stopped" do
      handler = {:r2tele, make_ref()}

      :telemetry.attach_many(
        handler,
        [[:hermetic, :connection, :up], [:hermetic, :connection, :down]],
        &Hermetic.Round2.Handlers.forward/4,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      at = address()
      _listener = listen(address: at)
      client = dial(address: at)
      assert_receive {:telemetry, [:hermetic, :connection, :up], :client, _}, 1_000

      stop_supervised!(find_child_id(client))
      assert_receive {:telemetry, [:hermetic, :connection, :down], :client, _}, 1_000
    end
  end

  describe "peer: monitor and info around up/down" do
    test "a watcher sees up and down alternate, starting from the state at monitor time" do
      at = address()
      listener = listen(address: at)
      client = dial(address: at)
      assert eventually(fn -> up?(client) end)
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

      Process.sleep(100)
      statuses = told.()

      assert statuses |> Enum.chunk_every(2) |> Enum.all?(&(&1 == [:down, :up])),
             "statuses not alternating: #{inspect(statuses)}"
    end

    test "info is consistent while calls race a reconnect: version is nil iff not up" do
      at = address()
      listener = listen(address: at)
      client = dial(address: at)
      assert eventually(fn -> up?(client) end)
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
  end

  # =====================================================================
  # The listener
  # =====================================================================

  describe "listener: newest connection wins" do
    property "clients under one id dialing at once: exactly one stays up, the rest :replaced" do
      check all(n <- integer(2..6), max_runs: 20) do
        at = address()
        listener = listen(address: at)
        clients = for _ <- 1..n, do: dial(address: at, hello: %{id: "same"})
        # Settled when one is up and the rest have been told: a client
        # overtaken while arriving dials again first, so it takes a moment.
        settled = fn ->
          statuses = Enum.map(clients, &Hermetic.Test.Peers.info(&1).status)
          Enum.count(statuses, &(&1 == :replaced)) == n - 1 and :up in statuses
        end

        eventually(settled, 500)
        statuses = Enum.map(clients, &Hermetic.Test.Peers.info(&1).status)
        up = Enum.count(statuses, &(&1 == :up))
        assert up == 1, "#{up} up of #{n}: #{inspect(statuses)}"
        assert Enum.count(statuses, &(&1 == :replaced)) == n - 1

        assert [{"same", server}] = Hermetic.Test.Listening.peers(listener)
        assert Hermetic.Test.Peers.info(server).status == :up

        # The survivor's calls reach the registered server.
        [survivor] = for {c, :up} <- Enum.zip(clients, statuses), do: c
        assert {:ok, {:echo, 7}} = Hermetic.call(survivor, {:echo, 7})
        assert map_size(Hermetic.Test.Listening.rules(listener).registry.pids) == 1

        for c <- clients, do: stop_supervised(find_child_id(c))
        stop_supervised(find_child_id(listener))
      end
    end
  end

  # =====================================================================
  # Churn
  # =====================================================================

  describe "churn" do
    test "a thousand connect/disconnect cycles leave no process, registration or atom" do
      at = address()
      listener = listen(address: at)
      # Warm up: first connection loads code, starts what's lazy.
      c = dial(address: at, hello: %{id: "warm"})
      assert eventually(fn -> up?(c) end)
      stop_supervised!(find_child_id(c))
      # And what this test asks last: a module loaded after the count
      # below would add its own atoms to it.
      _ = Hermetic.Test.Listening.rules(listener)
      Process.sleep(100)

      procs = length(Process.list())
      atoms = :erlang.system_info(:atom_count)
      ports = length(Port.list())
      registry = Registry.count(Hermetic.Memory)

      for i <- 1..1_000 do
        {:ok, peer} =
          Hermetic.Peer.start_link(
            [
              transport: :memory,
              address: at,
              protocol: "round2",
              handler: ClientHandler,
              hello: %{id: "churn#{rem(i, 7)}"}
            ] ++ @fast
          )

        peer_ref = Hermetic.watch(peer)

        receive do
          {:hermetic, ^peer_ref, :down} -> assert_receive {:hermetic, ^peer_ref, :up}, 1_000
          {:hermetic, ^peer_ref, :up} -> :ok
        after
          1_000 -> flunk("no status")
        end

        # Half stop cleanly, half are killed mid-life.
        if rem(i, 2) == 0 do
          GenServer.stop(peer)
        else
          Process.unlink(peer)
          Process.exit(peer, :kill)
        end
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      Process.sleep(300)

      state = Hermetic.Test.Listening.rules(listener).registry
      assert state.ids == %{}
      assert state.pids == %{}

      assert length(Process.list()) - procs <= 5,
             "#{length(Process.list()) - procs} processes left"

      assert :erlang.system_info(:atom_count) == atoms
      assert length(Port.list()) == ports
      # No more than before: one going as the count was taken is not a leak.
      assert Registry.count(Hermetic.Memory) <= registry
    end

    test "clients killed during their handshake leave nothing behind" do
      at = address()
      listener = listen(address: at)
      Process.sleep(50)
      procs = length(Process.list())

      for _ <- 1..500 do
        {:ok, peer} =
          GenServer.start(
            Hermetic.Peer,
            [transport: :memory, address: at, protocol: "round2", hello: %{id: "k"}] ++ @fast
          )

        Process.sleep(:rand.uniform(2) - 1)
        Process.exit(peer, :kill)
      end

      assert eventually(fn -> Hermetic.peers(listener) == [] end)
      Process.sleep(500)

      assert length(Process.list()) - procs <= 5,
             "#{length(Process.list()) - procs} processes left"

      # And it still serves.
      client = dial(address: at)
      assert eventually(fn -> up?(client) end)
    end
  end
end
