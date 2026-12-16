defmodule Hermetic.HandlerTest.CastsOnly do
  @moduledoc false
  # A handler that takes casts and has no handle_call/2 at all.
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:note, text}, peer) when is_binary(text),
    do: send(peer.assigns.test, {:note, text})
end

defmodule Hermetic.HandlerTest.Prices do
  @moduledoc false
  # The README's "A call can overtake a cast sent before it": a cast
  # that waits for the test to let it finish, and a call that reads.
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:set_price, item, cents}, peer) do
    send(peer.assigns.test, {:setting, self()})

    receive do
      :go -> Agent.update(peer.assigns.prices, &Map.put(&1, item, cents))
    end
  end

  @impl true
  def handle_call({:price, item}, peer), do: Agent.get(peer.assigns.prices, & &1[item])
end

defmodule Hermetic.HandlerTest.Crashing do
  @moduledoc false
  # A server's handler that ends its own process in ways no try/catch sees.
  @behaviour Hermetic.Handler

  # A handler that uses a linked helper which crashes (Task.async, a
  # linked GenServer, ...). The exit signal kills the handler process.
  @impl true
  def handle_call(:linked_crash, _peer) do
    spawn_link(fn -> exit(:helper_crashed) end)
    # Waits for the exit signal that kills it.
    Process.sleep(:infinity)
  end

  def handle_call({:grant, host}, _peer) when is_binary(host) and byte_size(host) <= 64,
    do: {:granted, byte_size(host)}

  # A cast handler that ends its own process in a way try/catch cannot see.
  @impl true
  def handle_cast(:die, _peer), do: Process.exit(self(), :kill)

  def handle_cast({:note, text}, peer) when is_binary(text),
    do: if(pid = peer.assigns[:test], do: send(pid, {:noted, text}))
end

defmodule Hermetic.HandlerTest.Asked do
  @moduledoc false
  # A client's handler the server calls: tells the test, takes `ms`, echoes.
  @behaviour Hermetic.Handler

  @impl true
  def handle_call({:ask, n, ms}, peer) when is_integer(n) and ms in 0..10_000 do
    if pid = peer.assigns[:test], do: send(pid, {:asked, n})
    # A handler that takes `ms` to answer: the work, not a wait.
    Process.sleep(ms)
    {:echo, n}
  end
end

defmodule Hermetic.HandlerTest.Holder do
  @moduledoc false
  # A server's handler that holds a call until it is told to answer.
  @behaviour Hermetic.Handler

  # Tells the test it is running, then waits to be told to answer. With
  # `trap: true` in the assigns it traps exits first, as a handler that
  # cleans up after itself might.
  @impl true
  def handle_call(:hold, peer) do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    send(peer.assigns.test, {:holding, self()})

    receive do
      :answer -> :done
    end
  end

  # Ends itself with reason :normal, an exit signal no try/catch sees.
  def handle_call(:vanish, peer) do
    send(peer.assigns.test, {:vanishing, self()})
    Process.exit(self(), :normal)
    :done
  end

  @impl true
  def handle_cast({:note, text}, peer) when is_binary(text) and byte_size(text) <= 16,
    do: send(peer.assigns.test, {:note, text})
end

defmodule Hermetic.HandlerTest.Hanger do
  @moduledoc false
  # A server's handlers that take long, or for good, and say where they run.
  @behaviour Hermetic.Handler

  @impl true
  def handle_call(:hang, peer), do: hang(:infinity, peer)

  def handle_call({:hang, ms}, peer) when is_integer(ms) and ms in 0..600_000,
    do: hang(ms, peer)

  def handle_call(:quick, _peer), do: :done

  # Tells the test which process handled it (the inbox), then takes
  # `cast_ms` from the assigns.
  @impl true
  def handle_cast({:blob, data}, peer) when is_binary(data) and byte_size(data) <= 1_000_000 do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    if pid = peer.assigns[:test], do: send(pid, {:blob, self()})
    # A handler that takes `cast_ms` to handle: the work, not a wait.
    Process.sleep(peer.assigns[:cast_ms] || 0)
  end

  # Tells the test where it runs, then takes `ms`. With `trap: true` in
  # the assigns it traps exits, so only a :kill stops it.
  defp hang(ms, peer) do
    if peer.assigns[:trap], do: Process.flag(:trap_exit, true)
    if pid = peer.assigns[:test], do: send(pid, {:hanging, self()})
    # A handler that takes `ms` (or never answers): the work, not a wait.
    Process.sleep(ms)
    :done
  end
end

defmodule Hermetic.HandlerTest do
  @moduledoc """
  What a side's handler does with what the other side sends, and how its
  handlers live and end: a message no clause matches is refused and
  nothing crashes, a failure deeper than the clause is a failure, a
  handler that dies is an error to its caller at once, and every handler
  ends with its connection, however that ends, without its answer being
  sent on another.
  """
  # Some tests count the lines capture_log hears, and it hears every
  # test's: nothing else may log meanwhile.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hermetic.Test.Helpers

  alias Hermetic.HandlerTest.{Asked, CastsOnly, Crashing, Hanger, Holder}
  alias Hermetic.Test.{ClientHandler, Listening, Proxy, ServerHandler, Wire}

  @moduletag :capture_log

  @events [[:hermetic, :refused], [:hermetic, :handler, :failed]]

  # Each test speaks a protocol of its own name, so the events it hears
  # are its own connections' and no other test's.
  setup do
    test = self()
    name = "handler_test_#{System.unique_integer([:positive])}"
    id = make_ref()

    :telemetry.attach_many(
      id,
      @events,
      &__MODULE__.heard/4,
      {test, name}
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{name: name}
  end

  @doc false
  def heard(event, _measurements, meta, {test, name}) do
    if meta.name == name, do: send(test, {:event, event, meta})
  end

  defp listen(name, opts \\ []) do
    test = self()

    {:ok, listener} =
      Hermetic.listen(
        opts ++
          [
            protocol: name,
            handler: ServerHandler,
            transport: :tcp,
            anyone: true,
            port: 0,
            authenticate: fn hello -> {:ok, hello[:id] || "c", %{test: test}} end
          ]
      )

    on_exit(fn -> Hermetic.stop(listener) end)
    listener
  end

  defp connect(listener, name, opts \\ []) do
    {:ok, client} =
      Hermetic.connect(
        opts ++
          [
            protocol: name,
            transport: :tcp,
            anyone: true,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            hello: %{id: "c"},
            backoff_ms: {10, 30}
          ]
      )

    on_exit(fn -> Hermetic.stop(client) end)
    wait_up(client)
  end

  # A listener whose handler holds each call (see Holder), a client up
  # on it, and the client's server peer.
  defp hold_pair(name, assigns \\ %{}) do
    test = self()

    listener =
      listen(name,
        handler: Holder,
        authenticate: fn _ -> {:ok, make_ref(), Map.put(assigns, :test, test)} end
      )

    client = connect(listener, name)
    [{_id, server}] = Listening.peers(listener)
    {listener, client, server}
  end

  # The pids of the next `n` handlers to say they are hanging.
  defp hanging(n \\ 1) do
    pids =
      for _ <- 1..n do
        receive do
          {:hanging, pid} -> pid
        after
          2_000 -> flunk("a handler didn't start")
        end
      end

    if n == 1, do: hd(pids), else: pids
  end

  # The next frame a by-hand peer is sent that isn't a heartbeat or an ack.
  defp answer(s) do
    case Wire.recv_term(s, 2_000) do
      {:ok, term} -> if Wire.unasked?(term), do: answer(s), else: {:ok, term}
      other -> other
    end
  end

  # Sends a frame by hand, and gives the answer to it (or the error).
  defp ask(s, term) do
    :ok = Wire.send_term(s, term)

    case answer(s) do
      {:ok, answer} -> answer
      error -> error
    end
  end

  # The connection closing, or the first answer to an honest call.
  defp until_closed(s) do
    case Wire.recv_term(s, 1_000) do
      {:ok, {:fail, _, reason}} when reason in [:refused, :not_understood] -> until_closed(s)
      {:ok, term} -> if Wire.unasked?(term), do: until_closed(s), else: {:ok, term}
      other -> other
    end
  end

  describe "a message no clause matches" do
    test "as a call is :not_understood, said to :telemetry, logged once, and the connection stays up",
         %{name: name} do
      listener = listen(name)
      client = connect(listener, name)

      log =
        capture_log(fn ->
          assert {:error, :not_understood} = Hermetic.call(client, {:nothing_like_it, 1})
          assert {:error, :not_understood} = Hermetic.call(client, :unheard_of)
          # A grant with a field too many for version 1.
          assert {:error, :not_understood} = Hermetic.call(client, {:grant, "a.example", "eu"})
          # Still up, and what it understands is answered: by the same
          # process that logged, after it did.
          assert {:ok, {:granted, 9}} = Hermetic.call(client, {:grant, "a.example"})
        end)

      for _ <- 1..3 do
        assert_receive {:event, [:hermetic, :refused],
                        %{role: :server, what: :call, reason: :not_understood}}
      end

      refute_received {:event, [:hermetic, :handler, :failed], _}
      assert length(String.split(log, "refused a call: :not_understood")) == 2
      assert Hermetic.Test.Peers.info(client).status == :up
    end

    test "as a cast is dropped, acknowledged in its turn, and said to :telemetry", %{name: name} do
      listener = listen(name)
      client = connect(listener, name)

      capture_log(fn ->
        assert :ok = Hermetic.cast(client, {:note, "before"})
        assert :ok = Hermetic.cast(client, {:scribble, 1})
        assert :ok = Hermetic.cast(client, {:note, "after"})
        assert :ok = Hermetic.sync(client)
      end)

      assert_received {:note, "before"}
      assert_received {:note, "after"}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :cast, reason: :not_understood}}

      refute_received {:event, [:hermetic, :handler, :failed], _}
      assert Hermetic.Test.Peers.info(client).unacknowledged == 0
    end

    test "is not a FunctionClauseError of a function the callback calls: that one is :raised",
         %{name: name} do
      listener = listen(name)
      client = connect(listener, name)

      capture_log(fn ->
        assert {:ok, :ok} = Hermetic.call(client, {:deeper, :something})
        assert {:error, :raised} = Hermetic.call(client, {:deeper, :nothing})
      end)

      assert_receive {:event, [:hermetic, :handler, :failed],
                      %{role: :server, what: :call, message: :deeper, reason: :raised}}

      refute_received {:event, [:hermetic, :refused], _}
    end

    test "a message no clause of the handler matches is not understood, and nothing crashes",
         %{name: name} do
      test = self()
      id = "not-understood-#{System.unique_integer()}"

      :telemetry.attach(
        id,
        [:hermetic, :refused],
        fn _, _, meta, _ ->
          if meta.name == name, do: send(test, {:refused, meta.what, meta.reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      listener = listen(name)
      peer = connect(listener, name, handler: ClientHandler, assigns: %{test: self()})

      capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(peer, {:launch, 1})
        assert_receive {:refused, :call, :not_understood}
        assert {:error, :not_understood} = Hermetic.call(peer, {:grant, 42})

        assert {:error, :not_understood} =
                 Hermetic.call(peer, {:grant, String.duplicate("x", 65)})

        # A cast no clause matches is dropped, and still acknowledged.
        assert :ok = Hermetic.cast(peer, {:revoke, "a.example"})
        assert :ok = Hermetic.sync(peer)
        assert_receive {:refused, :cast, :not_understood}

        # The client's handler has no handle_call/2 at all.
        [{_, server}] = Listening.peers(listener)
        assert {:error, :not_understood} = Hermetic.call(server, :anything)

        # A FunctionClauseError of a function the handler calls is a failure.
        assert {:error, :raised} = Hermetic.call(peer, {:deeper, :nothing})
        assert {:ok, :ok} = Hermetic.call(peer, {:deeper, :something})
      end)

      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a call no clause matches is not understood, and the connection stays", %{name: name} do
      listener = listen(name)
      {s, {:ready, 1}} = Wire.handshake(Hermetic.address(listener), protocol: name)

      capture_log(fn ->
        assert {:fail, 0, :not_understood} = ask(s, {:call, 0, {:launch, :missiles}, nil})
        assert {:fail, 1, :refused} = ask(s, {:call, 1, {:grant, self()}, nil})
        # Version 2's grant, on a connection that speaks version 1.
        assert {:fail, 2, :not_understood} = ask(s, {:call, 2, {:grant, "a", "extra"}, nil})
        # A message the server sends, not the client.
        assert {:fail, 4, :not_understood} = ask(s, {:call, 4, {:revoke, "a"}, nil})
      end)

      assert {:reply, 5, {:granted, 1}} = ask(s, {:call, 5, {:grant, "a"}, nil})
    end

    # A call no clause of the handler matches is answered {:fail, ref,
    # :not_understood} and the connection stays; a cast is dropped.
    test "a message the handler doesn't understand is refused, and the connection stays",
         %{name: name} do
      listener = listen(name)
      {s, {:ready, 1}} = Wire.handshake(Hermetic.address(listener), protocol: name)

      capture_log(fn ->
        :ok = Wire.send_term(s, {:call, 0, {:launch, :missiles}, nil})
        :ok = Wire.send_term(s, {:cast, 1, {:launch, :missiles}})
        :ok = Wire.send_term(s, {:call, 1, {:grant, "a"}, nil})

        # Ignoring heartbeats and acknowledgements (the dropped cast still
        # takes its number, and is acknowledged), what comes back is the
        # refusal and then the answer to the honest call that followed it,
        # on the same socket.
        assert {:ok, {:reply, 1, _}} = until_closed(s),
               "the connection closed after a message the handler doesn't understand"
      end)
    end
  end

  describe "a side that has no clause at all" do
    test "with only handle_cast/2 answers every call :not_understood, and takes its casts",
         %{name: name} do
      listener = listen(name, handler: CastsOnly)
      client = connect(listener, name)

      capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(client, {:grant, "a.example"})
        assert :ok = Hermetic.cast(client, {:note, "kept"})
        assert :ok = Hermetic.sync(client)
      end)

      assert_received {:note, "kept"}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :call, reason: :not_understood}}
    end

    test "with only handle_call/2 drops every cast", %{name: name} do
      listener = listen(name)
      connect(listener, name, handler: ClientHandler, assigns: %{test: self()})
      [{_id, server}] = Listening.peers(listener)

      capture_log(fn ->
        # The client's handler has handle_cast/2 only: the server's call
        # to it is not understood.
        assert {:error, :not_understood} = Hermetic.call(server, :anything)
        assert :ok = Hermetic.cast(server, {:revoke, "a.example"})
        assert :ok = Hermetic.sync(server)
      end)

      assert_received {:revoked, "a.example"}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :client, what: :call, reason: :not_understood}}
    end

    test "with no handler answers :not_understood, drops casts, and says :no_handler", %{
      name: name
    } do
      listener = listen(name, handler: nil)
      client = connect(listener, name)

      capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(client, {:grant, "a.example"})
        assert :ok = Hermetic.cast(client, {:note, "lost"})
        assert :ok = Hermetic.sync(client)
      end)

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :call, reason: :no_handler}}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :cast, reason: :no_handler}}

      refute_received {:note, _}
    end

    test "a side with no handler understands nothing", %{name: name} do
      listener = listen(name, handler: nil)
      peer = connect(listener, name)

      capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(peer, {:grant, "a"})
        assert :ok = Hermetic.cast(peer, {:note, "a"})
        assert :ok = Hermetic.sync(peer)
      end)
    end
  end

  describe "what a handler is given" do
    test "a handler gets the peer it is answering when it asks for it", %{name: name} do
      listener = listen(name)
      peer = connect(listener, name, hello: %{region: "sjc"})
      assert {:ok, {:you, "sjc"}} = Hermetic.call(peer, :whoami)
    end
  end

  describe "a handler that dies" do
    test "a call whose handler is killed by a linked exit is answered at once, not left to time out",
         %{name: name} do
      listener = listen(name, handler: Crashing)
      client = connect(listener, name)

      {micros, result} =
        :timer.tc(fn -> Hermetic.call(client, :linked_crash, 2_000) end)

      assert result == {:error, :raised}
      assert micros < 1_000_000
    end

    test "a cast handler that kills the inbox does not leave the peer with a dead inbox",
         %{name: name} do
      listener = listen(name, handler: Crashing)
      client = connect(listener, name)
      server = Listening.whereis(listener, "c")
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

    test "a handler killed from outside is :raised to its caller, and the connection stays up",
         %{name: name} do
      {_listener, client, server} = hold_pair(name)
      test = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:hermetic, :call, :stop],
        fn _, _, meta, _ -> if meta.name == name, do: send(test, {:call_stop, meta.result}) end,
        nil
      )

      try do
        caller = Task.async(fn -> Hermetic.call(client, :hold, 5_000) end)
        assert_receive {:holding, handler}, 1_000

        # The EXIT this sends the peer must not be taken for its inbox's.
        Process.exit(handler, :kill)
        assert {:error, :raised} = Task.await(caller)
        assert_receive {:call_stop, :raised}, 1_000

        assert Process.alive?(server)
        assert Hermetic.Test.Peers.info(client).status == :up
        assert :ok = Hermetic.cast(client, {:note, "still here"})
        assert_receive {:note, "still here"}, 1_000
      after
        :telemetry.detach(id)
      end
    end

    # A handler that ends with Process.exit(self(), :normal) sends no
    # answer and no exception: its caller is told at once all the same.
    test "a handler that exits :normal without answering is an error to its caller at once",
         %{name: name} do
      {_listener, client, _server} = hold_pair(name)
      started = System.monotonic_time(:millisecond)
      result = Hermetic.call(client, :vanish, 3_000)
      elapsed = System.monotonic_time(:millisecond) - started
      assert_received {:vanishing, _}
      assert {:error, :raised} = result
      assert elapsed < 1_000
    end
  end

  describe "handlers end with their connection" do
    test "a connection that ends leaves no handler process behind", %{name: name} do
      {_listener, client, server} = hold_pair(name)

      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000

      ref = Process.monitor(server)
      GenServer.stop(client)
      assert_receive {:DOWN, ^ref, :process, ^server, _}, 2_000

      assert eventually(fn -> not Process.alive?(handler) end, 500),
             "the connection and its server peer are gone; its handler still runs"
    end

    # A client makes calls whose handlers run long (or hang), then its
    # connection ends: the server peer stops every handler it ran.
    test "a handler still running when its connection ends is stopped", %{name: name} do
      listener = listen(name, handler: Hanger, max_calls: 5)
      client = connect(listener, name, hello: %{id: "h"})

      for _ <- 1..5, do: spawn(fn -> Hermetic.call(client, :hang, 60_000) end)
      handlers = hanging(5)

      Hermetic.stop(client)
      eventually(fn -> not Enum.any?(handlers, &Process.alive?/1) end)

      alive = Enum.count(handlers, &Process.alive?/1)
      assert alive == 0, "#{alive}/5 handlers still run after their connection ended"
    end

    test "a handler that doesn't trap exits goes with a peer killed outright", %{name: name} do
      {_listener, client, server} = hold_pair(name)
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000

      Process.exit(server, :kill)
      gone(handler)
    end

    # A handler that traps exits never reads the {:EXIT, peer, :killed}
    # of a peer killed outright: the peer's own supervisor kills it.
    test "a handler that traps exits goes with a peer killed outright", %{name: name} do
      {_listener, client, server} = hold_pair(name, %{trap: true})
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000
      on_exit(fn -> Process.exit(handler, :kill) end)

      Process.exit(server, :kill)
      gone(handler)
    end

    test "a handler that traps exits is still stopped when its connection ends", %{name: name} do
      {_listener, client, server} = hold_pair(name, %{trap: true})
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, handler}, 1_000

      # The connection ends the ordinary way: down/2 kills, which no trap stops.
      send(server, :replaced)
      gone(handler)
    end

    test "a peer killed outright mid-call takes its handlers and its inbox, even ones that trap exits",
         %{name: name} do
      test = self()

      listener =
        listen(name,
          handler: Hanger,
          authenticate: fn h -> {:ok, h.id, %{test: test, trap: true, cast_ms: 60_000}} end
        )

      c = connect(listener, name)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 60_000}, :infinity) end)
      handler = hanging()
      :ok = Hermetic.cast(c, {:blob, "x"})
      assert_receive {:blob, inbox}, 2_000
      [{_, s}] = Listening.peers(listener)

      Process.exit(s, :kill)

      assert eventually(fn -> not Process.alive?(handler) end), "a handler outlived its peer"
      assert eventually(fn -> not Process.alive?(inbox) end), "the inbox outlived its peer"
      assert {:error, :interrupted} = Task.await(caller)
    end
  end

  describe "an answer after its connection ended" do
    test "an answer from a handler started on the old connection is not sent on the new one",
         %{name: name} do
      listener = listen(name)
      proxy = start_supervised!({Proxy, to: Hermetic.address(listener)})

      _client =
        connect(listener, name,
          port: Proxy.port(proxy),
          handler: Asked,
          assigns: %{test: self()}
        )

      old = Listening.whereis(listener, "c")
      first = Task.async(fn -> Hermetic.call(old, {:ask, 1, 600}, 3_000) end)
      assert_receive {:asked, 1}, 1_000

      # The connection drops while the client's handler for ref 0 is still running.
      Proxy.cut(proxy)
      assert {:error, :interrupted} = Task.await(first)

      assert eventually(fn ->
               new = Hermetic.whereis(listener, "c")
               is_pid(new) and new != old
             end)

      new = Listening.whereis(listener, "c")
      # The new server peer numbers its calls from 0 again.
      assert {:ok, {:echo, 2}} = Hermetic.call(new, {:ask, 2, 1_500}, 3_000)
    end

    test "an answer in flight when its connection ends is dropped, not sent, and frees its slot",
         %{name: name} do
      {listener, client, server} = hold_pair(name)
      caller = Task.async(fn -> Hermetic.call(client, :hold, 5_000) end)
      assert_receive {:holding, handler}, 1_000

      # The answer is queued behind :replaced: the connection ends first.
      :sys.suspend(server)
      send(server, :replaced)
      send(handler, :answer)
      gone(handler)
      :sys.resume(server)

      assert {:error, :interrupted} = Task.await(caller)
      gone(server)
      assert eventually(fn -> Hermetic.peers(listener) == [] end)
    end
  end

  describe "max_calls" do
    # A client that makes max_calls slow calls, drops and reconnects,
    # again and again, has no more than max_calls running at once.
    test "max_calls bounds what one client can have running, across reconnects", %{name: name} do
      listener = listen(name, handler: Hanger, max_calls: 5)

      handlers =
        for round <- 1..6, reduce: [] do
          acc ->
            client = connect(listener, name, hello: %{id: "r#{round}"})
            for _ <- 1..5, do: spawn(fn -> Hermetic.call(client, :hang, 60_000) end)
            got = hanging(5)
            # The connection is cut, as a misbehaving client would.
            server = Listening.whereis(listener, "r#{round}")
            Process.exit(server, :kill)
            Hermetic.stop(client)
            acc ++ got
        end

      eventually(fn -> Enum.count(handlers, &Process.alive?/1) <= 5 end)
      alive = Enum.count(handlers, &Process.alive?/1)
      assert alive <= 5, "#{alive} handlers run at once for max_calls: 5"
    end

    test "max_calls counts only handlers still running on this connection", %{name: name} do
      test = self()

      listener =
        listen(name,
          handler: Holder,
          max_calls: 1,
          authenticate: fn _ -> {:ok, :same, %{test: test}} end
        )

      client = connect(listener, name)
      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, first}, 1_000
      assert {:error, {:remote, :busy}} = Hermetic.call(client, :hold, 1_000)

      # The connection ends; its handler goes, and the next one has the slot.
      [{_, server}] = Listening.peers(listener)
      ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^ref, :up}
      Process.exit(server, :kill)
      gone(first)
      # Up again on a new connection, not still up on the old one.
      assert_receive {:hermetic, ^ref, :down}, 4_000
      assert_receive {:hermetic, ^ref, :up}, 4_000

      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:holding, second}, 2_000
      send(second, :answer)
    end
  end

  describe "a long-lived connection" do
    test "a long-lived connection's handler set doesn't grow: thousands of calls, none kept",
         %{name: name} do
      listener = listen(name, handler: Hanger)
      c = connect(listener, name)
      [{_, s}] = Listening.peers(listener)
      # The server peer's own supervisor and its handlers' Task.Supervisor:
      # internal processes no public function names.
      %{supervisor: supervisor, tasks: tasks} = :sys.get_state(s)

      for _ <- 1..3_000, do: {:ok, :done} = Hermetic.call(c, :quick)

      assert eventually(fn -> Task.Supervisor.children(tasks) == [] end)

      assert eventually(fn ->
               # The peer process's own tables of its handlers (by ref and
               # by pid): info/1's `running` is the core's count, not these.
               state = :sys.get_state(s)
               {:monitors, monitors} = Process.info(s, :monitors)
               # Its inbox and its writer, and the listener.
               state.handlers == %{} and state.pids == %{} and length(monitors) <= 3
             end)

      # Its inbox, its writer and its handlers' supervisor; and what each
      # holds, not what it hasn't collected yet.
      assert length(Supervisor.which_children(supervisor)) == 3

      for pid <- [supervisor, tasks] do
        :erlang.garbage_collect(pid)
        {:memory, bytes} = Process.info(pid, :memory)
        assert bytes < 50_000, "a supervisor holds #{bytes} bytes after 3,000 calls"
      end
    end
  end

  describe "a peer that is stopped" do
    test "an orderly stop lets a call in flight finish and be answered, within shutdown_grace",
         %{name: name} do
      listener = listen(name, handler: Hanger)
      c = connect(listener, name)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 300}, 5_000) end)
      handler = hanging()
      [{_, s}] = Listening.peers(listener)

      :ok = GenServer.stop(s)

      refute Process.alive?(handler)
      assert {:ok, :done} = Task.await(caller)
    end

    test "past shutdown_grace a handler is killed, and the stop doesn't wait longer",
         %{name: name} do
      listener = listen(name, handler: Hanger, shutdown_grace_ms: 100)
      c = connect(listener, name)
      caller = Task.async(fn -> Hermetic.call(c, {:hang, 60_000}, 5_000) end)
      handler = hanging()
      [{_, s}] = Listening.peers(listener)

      {us, :ok} = :timer.tc(fn -> GenServer.stop(s) end)

      assert us < 1_000_000, "the stop took #{div(us, 1000)} ms"
      refute Process.alive?(handler)
      assert {:error, :interrupted} = Task.await(caller)
    end
  end

  describe "order (#73)" do
    test "a call can overtake a cast sent before it; after sync/2 it can't", %{name: name} do
      test = self()
      {:ok, prices} = Agent.start_link(fn -> %{latte: 400} end)

      listener =
        listen(name,
          handler: Hermetic.HandlerTest.Prices,
          authenticate: fn _hello -> {:ok, "c", %{test: test, prices: prices}} end
        )

      client = connect(listener, name)

      # As the README has it: the cast is being handled, and the call
      # that followed it reads the price from before.
      :ok = Hermetic.cast(client, {:set_price, :latte, 450})
      assert_receive {:setting, handler}, 5_000
      assert {:ok, 400} = Hermetic.call(client, {:price, :latte})

      send(handler, :go)
      :ok = Hermetic.sync(client)
      assert {:ok, 450} = Hermetic.call(client, {:price, :latte})
    end
  end
end
