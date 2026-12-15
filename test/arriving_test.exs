defmodule Hermetic.ArrivingTest do
  @moduledoc """
  A connection takes its id from the one before it only once its client
  has said `:here`, after the handshake: until then it is arriving, and
  evicts no one. Found by test/whole_test.exs (seed 202): a client gave
  up on a handshake whose `authenticate:` was slow and dialed again; the
  first handshake then finished, registered, and the listener told the
  live connection `:replaced`, under proof, for a connection no one was
  on. The client stopped for good. Each test failed before handshake
  revision 4, for the reason its name gives.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeting, GreetingRouter, Listening, Wire}

  @moduletag :capture_log

  @fast [heartbeat: 100, dead_after: 2_000]

  # The first `authenticate:` of this listener takes `slow` ms, and says
  # when it starts; the rest take none.
  defp listen(opts) do
    test = self()
    # A pid, not a counter: a listener's options are sealed, as bytes.
    calls = start_supervised!({Agent, fn -> 0 end}, id: make_ref())
    slow = Keyword.get(opts, :slow, 0)

    authenticate = fn hello ->
      if Agent.get_and_update(calls, &{&1 + 1, &1 + 1}) == 1 and slow > 0 do
        send(test, :slow_authenticate)
        Process.sleep(slow)
      end

      {:ok, hello.id, %{tier: :paid, test: test}}
    end

    defaults = [
      contract: Greeting,
      router: GreetingRouter,
      hello: %{site: "here"},
      authenticate: authenticate
    ]

    {:ok, l} =
      start_supervised(
        {Hermetic.Listener, Keyword.delete(opts, :slow) ++ defaults ++ @fast},
        id: make_ref()
      )

    l
  end

  defp memory, do: [transport: :memory, address: {:arriving, make_ref()}]
  defp tcp, do: [transport: :tcp, anyone: true, port: 0]

  defp dial(opts) do
    defaults = [contract: Greeting, hello: %{id: "runner"}, backoff: {20, 50}]
    c = start_supervised!({Hermetic.Peer, opts ++ defaults ++ @fast}, id: make_ref())
    :ok = Hermetic.monitor(c)
    c
  end

  defp up(c) do
    receive do
      {:hermetic, ^c, :up} -> :ok
      {:hermetic, ^c, :down} -> up(c)
    after
      5_000 -> flunk("never came up")
    end
  end

  defp until(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && until(fun, tries - 1)
    end
  end

  # The server peers a listener holds, registered or not.
  defp server_peers(l) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Listening.peer_sup(l)),
        is_pid(pid),
        do: pid
  end

  defp gone(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  describe "an abandoned handshake that finishes late" do
    test "evicts no one: the client that gave up on it and dialed again stays up" do
      where = memory()
      l = listen(where ++ [slow: 600])

      c = dial(where ++ [connect_timeout: 200])
      assert_receive :slow_authenticate, 2_000
      # The peer whose handshake is in the slow authenticate.
      [stale] = server_peers(l)

      # The client gives up on it, dials again, and that one comes up.
      up(c)
      assert until(fn -> match?([{"runner", _}], Hermetic.peers(l)) end)
      [{"runner", live}] = Hermetic.peers(l)
      assert live != stale

      # The first handshake finishes: no one is on it, and it goes.
      gone(stale)

      assert Hermetic.peers(l) == [{"runner", live}]
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(c, :me)
      assert Hermetic.info(c).status == :up
      refute_received {:hermetic, ^c, :replaced}
      refute_received {:hermetic, ^c, :down}
    end

    test "evicts no one when it was another run's: a client started after it stays up" do
      where = memory()
      l = listen(where ++ [slow: 600])

      old = dial(where ++ [connect_timeout: 60_000])
      assert_receive :slow_authenticate, 2_000
      [stale] = server_peers(l)
      # The old run ends with its handshake still in authenticate.
      :ok = Hermetic.stop(old)

      new = dial(where)
      up(new)
      assert until(fn -> match?([{"runner", _}], Hermetic.peers(l)) end)
      [{"runner", live}] = Hermetic.peers(l)
      assert live != stale

      gone(stale)

      assert Hermetic.peers(l) == [{"runner", live}]
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(new, :me)
      assert Hermetic.info(new).status == :up
      refute_received {:hermetic, ^new, :replaced}
    end
  end

  describe "a connection that has its :ready and has not said :here" do
    test "evicts nothing, and is closed at handshake_timeout" do
      l = listen(tcp() ++ [handshake_timeout: 400])
      port = Hermetic.port(l)

      c = dial(transport: :tcp, anyone: true, host: "127.0.0.1", port: port)
      up(c)
      assert until(fn -> match?([{"runner", _}], Hermetic.peers(l)) end)
      [{"runner", live}] = Hermetic.peers(l)

      {s, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "runner"}, here: false)

      # Closed by the listener, having said nothing more.
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 3_000)

      assert Hermetic.peers(l) == [{"runner", live}]
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(c, :me)
      refute_received {:hermetic, ^c, :replaced}
      refute_received {:hermetic, ^c, :down}
      assert until(fn -> server_peers(l) == [live] end)
      assert Listening.state(l).admission.handshaking == %{}
    end

    test "is held to max_handshakes until it says :here" do
      l = listen(tcp() ++ [max_handshakes: 1, handshake_timeout: 5_000])
      port = Hermetic.port(l)

      {s, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "a"}, here: false)

      assert map_size(Listening.state(l).admission.handshaking) == 1

      # No room for another while it has not arrived.
      other = Wire.open(port)
      assert {:error, :closed} = :gen_tcp.recv(other, 0, 2_000)

      :ok = Wire.send_term(s, Wire.here())
      assert until(fn -> Listening.state(l).admission.handshaking == %{} end)
      assert [{"a", _}] = Hermetic.peers(l)
    end

    test "that has said :here does not wait on a listener slow to answer, and a listener that answers late registers no one who has gone" do
      l = listen(tcp() ++ [handshake_timeout: 600])
      port = Hermetic.port(l)

      c = dial(transport: :tcp, anyone: true, host: "127.0.0.1", port: port)
      up(c)
      assert until(fn -> match?([{"runner", _}], Hermetic.peers(l)) end)
      [{"runner", live}] = Hermetic.peers(l)

      {s, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "runner"}, here: false)

      [arriving] = server_peers(l) -- [live]
      # The listener is busy (as it is while it starts a peer, or stops).
      registrar = Listening.registrar(l)
      :ok = :sys.suspend(registrar)
      :ok = Wire.send_term(s, Wire.here())

      # The peer has asked to be registered, and goes on: it answers, and
      # its handshake_timeout still closes it. Waiting on the listener it
      # would do neither, and a listener stopping its peers would wait on
      # each for as long.
      assert until(fn -> :sys.get_state(arriving).registering != nil end)
      assert %{status: :down} = Hermetic.info(arriving)
      gone(arriving)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000)

      # The listener gets to the request once its peer has gone: no one
      # is registered by it, and no one replaced.
      :ok = :sys.resume(registrar)
      assert Hermetic.peers(l) == [{"runner", live}]
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(c, :me)
      refute_received {:hermetic, ^c, :replaced}
      refute_received {:hermetic, ^c, :down}
      assert Listening.state(l).admission.handshaking == %{}
    end

    test "is closed by any frame but :here, as not an envelope" do
      l = listen(tcp())
      port = Hermetic.port(l)

      for frame <- [{:call, 0, :me, nil}, {:ping, 0, 0}, {:cast, 1, {:shout, "hi"}}, {:here}, 7] do
        {s, {:ready, nil}} =
          Wire.handshake(port, contract: Greeting, hello: %{id: "w"}, here: false)

        :ok = Wire.send_term(s, frame)
        assert {:error, :closed} = :gen_tcp.recv(s, 0, 2_000), inspect(frame)
      end

      refute_received {:shouted, _}
      assert Hermetic.peers(l) == []
    end

    test "is not among the listener's peers, and has no watcher told :up, until it says :here" do
      :telemetry.attach(
        {__MODULE__, self()},
        [:hermetic, :connection, :up],
        fn _, _, meta, test -> send(test, {:connection_up, meta.role, meta.id}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, self()}) end)

      l = listen(tcp())
      port = Hermetic.port(l)

      {s, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "seen"}, here: false)

      assert [arriving] = server_peers(l)
      assert Hermetic.peers(l) == []
      assert Hermetic.whereis(l, "seen") == nil
      assert Hermetic.info(arriving).status == :down
      assert {:error, :disconnected} = Hermetic.call(arriving, :me)
      # (The handler hears every test's connections: this one's id only.)
      refute_received {:connection_up, :server, "seen"}

      :ok = Wire.send_term(s, Wire.here())
      assert_receive {:connection_up, :server, "seen"}, 2_000
      assert Hermetic.peers(l) == [{"seen", arriving}]
      assert Hermetic.whereis(l, "seen") == arriving
      assert Hermetic.info(arriving).status == :up
    end

    test "is closed, having evicted no one, when another connection under its id says :here first" do
      l = listen(tcp())
      port = Hermetic.port(l)

      {first, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "w"}, here: false)

      {second, {:ready, nil}} =
        Wire.handshake(port, contract: Greeting, hello: %{id: "w"}, here: false)

      :ok = Wire.send_term(second, Wire.here())
      assert until(fn -> match?([{"w", _}], Hermetic.peers(l)) end)
      [{"w", live}] = Hermetic.peers(l)

      # The first is overtaken: whatever it says now, it does not arrive.
      _ = Wire.send_term(first, Wire.here())
      assert {:error, :closed} = :gen_tcp.recv(first, 0, 2_000)
      assert Hermetic.peers(l) == [{"w", live}]

      # The one that arrived is still served.
      :ok = Wire.send_term(second, {:call, 0, :me, nil})
      assert {:ok, {:reply, 0, {:you, "w", :paid}}} = answer(second)
    end
  end

  describe "a client" do
    test "says :here first, before anything else it sends" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      c = dial(transport: :tcp, anyone: true, host: "127.0.0.1", port: port)
      {:ok, s} = :gen_tcp.accept(listen, 2_000)
      :ok = Wire.welcome(s, %{site: "by hand"})
      :ok = Wire.send_term(s, Wire.ready())

      assert {:ok, :here} = Wire.recv_term(s, 2_000)
      up(c)
    end
  end

  defp answer(s) do
    case Wire.recv_term(s, 2_000) do
      {:ok, frame} -> if Wire.unasked?(frame), do: answer(s), else: {:ok, frame}
      other -> other
    end
  end
end
