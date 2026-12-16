defmodule Hermetic.MemoryTest.ServerHandler do
  @moduledoc false
  # The listener's side: names the client and its tier, and takes notes.
  @behaviour Hermetic.Handler

  @impl true
  def handle_call(:me, peer), do: {:you, peer.id, peer.assigns.tier}

  @impl true
  def handle_cast({:note, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.MemoryTest.ClientHandler do
  @moduledoc false
  # The client's side: takes blobs.
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:blob, data}, _peer) when is_binary(data), do: :ok
end

defmodule Hermetic.MemoryTest do
  @moduledoc """
  Two peers in one BEAM, over a socket made of processes (`transport:
  :memory`). Everything above the socket (handshake, codec, handler) runs
  as it would on a network, so this is also how the layers above are
  tested without one. The socket behaves like gen_tcp's: whole frames in
  order, then the close; a dialer or acceptor that times out or dies
  leaves nothing paired with it; a reader that stops reading holds its
  writer back rather than queueing without bound; and a listener's
  address is held by one listener at a time and freed when it goes.
  """
  # Not async: one test counts every process in the BEAM.
  use ExUnit.Case, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog
  import Hermetic.Test.Helpers

  alias Hermetic.MemoryTest.{ClientHandler, ServerHandler}
  alias Hermetic.Test.Listening
  alias Hermetic.Transport

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @secret :crypto.strong_rand_bytes(32)

  defp address, do: {:test, make_ref()}

  # Listener options; the caller's win.
  defp server(opts) do
    Keyword.merge(
      [
        transport: :memory,
        protocol: "greeting",
        handler: ServerHandler,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      ] ++ @fast_listener,
      opts
    )
  end

  # Client options; the caller's win.
  defp client(opts) do
    Keyword.merge(
      [transport: :memory, protocol: "greeting", handler: ClientHandler, hello: %{id: "runner"}] ++
        @fast,
      opts
    )
  end

  defp listen(opts), do: start_supervised({Hermetic.Listener, server(opts)}, id: make_ref())

  defp dial(opts), do: start_supervised!({Hermetic.Peer, client(opts)}, id: make_ref())

  # A connected pair of sockets, both ends owned by the test.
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
    %{listen: l, client: c, server: s, at: at}
  end

  # Runs `fun` `n` times; gives how many runs returned something other
  # than :ok, and the first few of those.
  defp trials(n, fun) do
    bad = for i <- 1..n, (r = fun.(i)) != :ok, do: r
    {length(bad), Enum.take(bad, 3)}
  end

  # Whether `writer` waits in a send, held back by a reader that doesn't read.
  defp held?(writer) do
    case Process.info(writer, :current_function) do
      {:current_function, {:gen, _, _}} -> true
      _ -> false
    end
  end

  # How many dialers wait in a memory listener. :sys.get_state reads its
  # Listen process's queue; nothing public says it.
  defp waiting_dialers(listen), do: :queue.len(:sys.get_state(listen).dialers)

  describe "peers in one BEAM" do
    test "talk through the whole stack, and say what carries them" do
      at = address()
      {:ok, listener} = listen(address: at)
      assert Hermetic.address(listener) == at

      peer = dial(address: at)
      assert eventually(fn -> up?(peer) end, 2_000)
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)

      assert {:ok, %{link: :memory, role: :client}} = Hermetic.info(peer)
      [{"runner", server}] = Listening.peers(listener)
      assert {:ok, %{link: :memory, role: :server, id: "runner"}} = Hermetic.info(server)
    end

    test "still prove a secret when there is one" do
      at = address()
      {:ok, _} = listen(address: at, secret: @secret)
      right = dial(address: at, secret: @secret)
      wrong = dial(address: at, secret: :crypto.strong_rand_bytes(32))
      assert eventually(fn -> up?(right) end, 2_000)
      refute up?(wrong)
    end

    test "notice the other side going, and come back" do
      at = address()
      {:ok, listener} = listen(address: at)
      peer = dial(address: at)
      assert eventually(fn -> up?(peer) end, 2_000)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}

      [{_, server}] = Listening.peers(listener)
      Process.exit(server, :kill)
      assert_receive {:hermetic, ^peer_ref, :down}, 1_000
      assert_receive {:hermetic, ^peer_ref, :up}, 1_000
    end

    test "dialing an address nobody listens at stays down" do
      peer = dial(address: address())
      assert never(fn -> up?(peer) end, 100)
      assert Hermetic.Test.Peers.info(peer).status == :down
    end
  end

  describe "the socket" do
    setup do
      pair(max_frame_bytes: 100)
    end

    test "carries whole frames, in order", %{client: c, server: s} do
      for n <- 1..50, do: :ok = Transport.send(c, ["frame ", Integer.to_string(n)])
      for n <- 1..50, do: assert(Transport.recv(s, 1_000) == {:ok, "frame #{n}"})
    end

    test "hands frames one at a time, as active: :once", %{client: c, server: s} do
      :ok = Transport.send(c, "one")
      :ok = Transport.send(c, "two")
      :ok = Transport.next(s)
      assert_receive message
      assert Transport.classify(s, message) == {:data, "one"}
      refute_receive _, 50
      :ok = Transport.next(s)
      assert_receive message
      assert Transport.classify(s, message) == {:data, "two"}
    end

    test "gives frames sent before a close, then the close", %{client: c, server: s} do
      :ok = Transport.send(c, "last words")
      Transport.close(c)
      assert {:ok, "last words"} = Transport.recv(s, 1_000)
      assert {:error, :closed} = Transport.recv(s, 1_000)
    end

    test "ends a connection sent a frame over the cap", %{client: c, server: s} do
      :ok = Transport.send(c, :binary.copy("x", 101))
      :ok = Transport.next(s)
      assert_receive message
      assert Transport.classify(s, message) == {:error, :emsgsize}
    end

    test "times a recv out", %{server: s} do
      assert {:error, :timeout} = Transport.recv(s, 20)
    end

    test "goes with its owner, and the other end hears", %{client: c, server: s} do
      # Holds the socket until it is killed.
      owner = spawn(fn -> Process.sleep(:infinity) end)
      :ok = Transport.give(s, owner)
      Process.exit(owner, :kill)
      assert eventually(fn -> not Process.alive?(s.socket) end, 2_000)
      assert {:error, :closed} = Transport.recv(c, 1_000)
    end

    test "only its owner may give it away", %{server: s} do
      task = Task.async(fn -> Transport.give(s, self()) end)
      assert {:error, :not_owner} = Task.await(task)
    end

    test "an address is taken once; a closed listener frees it", %{listen: l, at: at} do
      assert {:error, :eaddrinuse} = Transport.listen(:memory, 0, address: at)
      Transport.close(l)

      assert eventually(
               fn -> match?({:ok, _}, Transport.listen(:memory, 0, address: at)) end,
               2_000
             )
    end
  end

  describe "a dialer that goes while it waits to be accepted" do
    test "does not end the listen process" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      %Transport{socket: {listen, _}} = l

      dialer = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      assert eventually(fn -> waiting_dialers(listen) == 1 end, 2_000)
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

    # The acceptor is suspended, standing in for one busy under a burst,
    # while one client takes the accept already queued and a second dials
    # and is killed while queued.
    test "does not leave Hermetic.Listener a zombie that accepts nothing" do
      at = address()
      {:ok, listener} = listen(address: at)
      acceptor = Listening.acceptor(listener)
      %Transport{socket: {listen, _}} = Listening.socket(listener)

      :erlang.suspend_process(acceptor)

      # Takes the accept the acceptor queued before it was suspended.
      first = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      # Waits in the queue, then goes.
      second = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
      assert eventually(fn -> waiting_dialers(listen) == 1 end, 2_000)
      Process.exit(second, :kill)
      Process.exit(first, :kill)
      :erlang.resume_process(acceptor)
      assert never(fn -> not Process.alive?(listener) end, 200)

      assert Process.alive?(listener)
      client = dial(address: at)

      assert eventually(fn -> up?(client) end, 1_000),
             "the listener is alive but no client can connect (Listen alive? #{Process.alive?(listen)})"
    end

    # The same, with nothing suspended: dialers killed at random moments
    # during connect, as clients stopped by their supervisors would be.
    test "churn: dialers killed mid-connect never stop the listener serving" do
      {bad, _} =
        trials(20, fn _ ->
          at = address()
          {:ok, listener} = listen(address: at)

          for _ <- 1..300 do
            pid = spawn(fn -> Transport.connect(:memory, nil, nil, [address: at], 5_000) end)
            # Sometimes yields to the dialer before the kill, so it lands
            # before it dials, after, or while.
            if :rand.uniform(2) == 1, do: Process.sleep(0)
            Process.exit(pid, :kill)
          end

          client = dial(address: at)
          if eventually(fn -> up?(client) end, 1_000), do: :ok, else: {:dead, listener}
        end)

      assert bad == 0, "listener stopped serving in #{bad}/20 runs"
    end
  end

  describe "a connect or accept that timed out" do
    # :sys.get_state reads the far end of the stray connection, for the
    # failure message; nothing public names it.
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

    # :sys.get_state reads the Listen process's queues; nothing public
    # says them.
    test "connects and accepts that time out at once, thousands of them, leave nothing" do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at)
      %Transport{socket: {listen_pid, _}} = l
      # Lets processes the last test left finish going, so the count
      # starts from a settled BEAM; there is no one thing to wait on.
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

      # The ends closed above go, and the Listen process forgets them.
      eventually(
        fn ->
          state = :sys.get_state(listen_pid)

          length(Process.list()) <= procs and
            length(Process.info(listen_pid, :monitors) |> elem(1)) == 1 and
            :queue.len(state.dialers) == 0 and :queue.len(state.acceptors) == 0
        end,
        200
      )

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

  describe "handing a socket on" do
    test "moves frames already delivered to the old owner, as gen_tcp does" do
      %{client: c, server: s} = pair()
      :ok = Transport.next(s)
      :ok = Transport.send(c, "one")
      %Transport{socket: spid} = s

      assert eventually(
               fn ->
                 Process.info(self(), :messages)
                 |> elem(1)
                 |> Enum.any?(&match?({:hermetic_memory, ^spid, _}, &1))
               end,
               2_000
             )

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

  describe "a reader that stops reading" do
    # :sys.get_state reads the frames queued in the reader's end, for the
    # failure message; nothing public says it.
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

    test "frames held back by a full reader arrive whole and in order, across a hand-off" do
      {bad, examples} =
        trials(20, fn _ ->
          %{client: c, server: s, listen: l} = pair()
          frames = for i <- 1..12, do: :binary.copy(<<i>>, 300_000)
          me = self()

          writer =
            spawn_link(fn -> send(me, {:sent, Enum.map(frames, &Transport.send(c, &1))}) end)

          # The writer is held: 12 x 300 KB is past what an end holds.
          held? = eventually(fn -> held?(writer) end)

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

          eventually(fn -> held?(writer) end)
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

    # Each connection has a writer, so neither peer is ever blocked in a
    # write: both go on reading, and a caster past the send queue is told
    # :busy.
    test "both sides streaming, neither able to read: neither goes down, neither crashes" do
      {bad, examples} =
        trials(4, fn _ ->
          at = address()

          {:ok, listener} =
            Listening.start(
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

          true = eventually(fn -> up?(c) end, 2_000)
          [{_, s}] = Listening.peers(listener)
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

  describe "ordering and closes" do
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

  describe "a memory listener" do
    test "a listener stopped normally frees its address at once, every time" do
      at = address()

      for _ <- 1..200 do
        {:ok, l} = Listening.start(server(transport: :memory, address: at))
        GenServer.stop(l)
      end

      {:ok, l} = Listening.start(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end, 2_000)
      GenServer.stop(c)
      GenServer.stop(l)
    end

    test "a live listener's address: refused at once, and never taken" do
      at = address()

      {:ok, l} =
        Hermetic.Listener.start_link(server(transport: :memory, address: at, secret: @secret))

      Process.flag(:trap_exit, true)

      {took, result} =
        :timer.tc(fn ->
          Hermetic.Listener.start_link(server(transport: :memory, address: at, secret: @secret))
        end)

      assert {:error, _} = result
      assert took < 100_000, "an honest :eaddrinuse took #{div(took, 1000)} ms"
      assert Process.alive?(l)

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :memory, address: at, secret: @secret))

      assert eventually(fn -> up?(c) end, 3_000)
    end

    test "its Listen process killed: the listener stops as :shutdown, and its peers go" do
      Process.flag(:trap_exit, true)
      at = address()
      {:ok, l} = Hermetic.Listener.start_link(server(transport: :memory, address: at))
      {:ok, c} = Hermetic.Peer.start_link(client(transport: :memory, address: at))
      assert eventually(fn -> up?(c) end, 2_000)
      [{_, s}] = Listening.peers(l)
      %Transport{socket: {listen, _}} = Listening.socket(l)

      log =
        capture_log(fn ->
          Process.exit(listen, :kill)
          assert_receive {:EXIT, ^l, :shutdown}, 1_000
        end)

      assert log =~ "listening socket closed"
      assert eventually(fn -> not Process.alive?(s) end, 2_000)
      assert eventually(fn -> Hermetic.Test.Peers.info(c).status == :down end, 2_000)
    end

    # Each kill logs its listener's parts going.
    @tag :capture_log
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

          # Lets the burst start dialing, so the kill lands with dials queued.
          Process.sleep(10)
          Process.exit(l, :kill)
          # Restarted, or the supervisor gave up.
          eventually(fn -> restarted_or_gone?(sup, l) end, 200)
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

  defp restarted_or_gone?(sup, old) do
    match?([{_, p, _, _}] when is_pid(p) and p != old, Supervisor.which_children(sup))
  catch
    :exit, _ -> true
  end
end
