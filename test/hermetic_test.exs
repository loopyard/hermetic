defmodule HermeticTest do
  use ExUnit.Case, async: false

  alias Hermetic.Test.{ServerHandler, ClientHandler}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  # Each side's handlers find this test through assigns: the server's from
  # what authenticate gives, the client's from what it connected with.
  defp listen(opts \\ []) do
    test = self()
    check = Keyword.get(opts, :authenticate, fn _hello -> {:ok, make_ref()} end)

    authenticate = fn hello ->
      case check.(hello) do
        {:ok, id} -> {:ok, id, %{test: test}}
        other -> other
      end
    end

    opts =
      Keyword.merge(
        [protocol: "demo", handler: ServerHandler, transport: :tcp, anyone: true, port: 0] ++
          @fast_listener,
        opts
      )
      |> Keyword.put(:authenticate, authenticate)

    id = make_ref()
    listener = start_supervised!({Hermetic.Listener, opts}, id: id)
    {listener, Hermetic.address(listener), id}
  end

  defp connect(port, opts \\ []) do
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
        ] ++
          @fast,
        opts
      )

    peer = start_supervised!({Hermetic.Peer, opts}, id: make_ref())
    assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
    peer
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  # A client by hand (see Hermetic.Test.Wire): says "demo", version 1,
  # unless told otherwise, proves nothing, and gives the socket and what
  # the server said last.
  defp raw(port, opts \\ []), do: Hermetic.Test.Wire.handshake(port, opts)

  defp ask(s, term) do
    :ok = :gen_tcp.send(s, Hermetic.Codec.frame(term))
    answer(s)
  end

  defp answer(s) do
    case :gen_tcp.recv(s, 0, 1_000) do
      {:ok, frame} ->
        term = Hermetic.Test.Wire.term(frame)
        if Hermetic.Test.Wire.unasked?(term), do: answer(s), else: term

      error ->
        error
    end
  end

  describe "calls and casts" do
    test "a call is answered with what its handler returns" do
      {_, port, _} = listen()
      peer = connect(port)

      assert {:ok, {:granted, 9}} = Hermetic.call(peer, {:grant, "a.example"})
      assert {:ok, :refused} = Hermetic.call(peer, {:grant, "nope.example"})
    end

    test "a cast reaches the other side, in either direction" do
      {listener, port, _} = listen(authenticate: fn _ -> {:ok, :node_1} end)
      peer = connect(port)

      assert :ok = Hermetic.cast(peer, {:note, "hello"})
      assert_receive {:note, "hello"}

      server_side = Hermetic.Test.Listening.whereis(listener, :node_1)
      assert :ok = Hermetic.cast(server_side, {:revoke, "a.example"})
      assert_receive {:revoked, "a.example"}
    end

    test "casts arrive in the order they were sent" do
      {_, port, _} = listen()
      peer = connect(port)
      for n <- 1..50, do: Hermetic.cast(peer, {:note, "#{n}"})
      got = for _ <- 1..50, do: receive(do: ({:note, text} -> text), after: (1_000 -> :missing))
      assert got == Enum.map(1..50, &to_string/1)
    end

    test "a handler gets the peer it is answering when it asks for it" do
      {_, port, _} = listen()
      peer = connect(port, hello: %{region: "sjc"})
      assert {:ok, {:you, "sjc"}} = Hermetic.call(peer, :whoami)
    end

    test "what is not plain data is never sent" do
      {_, port, _} = listen()
      peer = connect(port)

      deep = Enum.reduce(1..17, :leaf, fn _, acc -> [acc] end)

      for evil <- [self(), make_ref(), fn -> :ok end, %URI{}, deep, [1 | 2], <<1::3>>] do
        assert {:error, {:invalid, :not_plain}} = Hermetic.call(peer, {:grant, evil})
        assert {:error, {:invalid, :not_plain}} = Hermetic.cast(peer, {:note, evil})
      end

      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a message no clause of the handler matches is not understood, and nothing crashes" do
      test = self()
      id = "not-understood-#{System.unique_integer()}"

      :telemetry.attach(
        id,
        [:hermetic, :refused],
        fn _, _, meta, _ -> send(test, {:refused, meta.what, meta.reason}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      {listener, port, _} = listen()
      peer = connect(port)

      ExUnit.CaptureLog.capture_log(fn ->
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
        [{_, server}] = Hermetic.Test.Listening.peers(listener)
        assert {:error, :not_understood} = Hermetic.call(server, :anything)

        # A FunctionClauseError of a function the handler calls is a failure.
        assert {:error, :raised} = Hermetic.call(peer, {:deeper, :nothing})
        assert {:ok, :ok} = Hermetic.call(peer, {:deeper, :something})
      end)

      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a side with no handler understands nothing" do
      {_, port, _} = listen(handler: nil)
      peer = connect(port)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(peer, {:grant, "a"})
        assert :ok = Hermetic.cast(peer, {:note, "a"})
        assert :ok = Hermetic.sync(peer)
      end)
    end

    test "a handler that raises, or answers what is not plain data, is an error to the caller" do
      {_, port, _} = listen()
      peer = connect(port)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :raised} = Hermetic.call(peer, :boom)
        assert {:error, :bad_reply} = Hermetic.call(peer, :lie)
      end)

      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a call not answered in time is a timeout, and its late answer is ignored" do
      {_, port, _} = listen()
      peer = connect(port)

      assert {:error, :timeout} = Hermetic.call(peer, {:slow, 300}, 50)
      Process.sleep(400)
      assert {:ok, :done} = Hermetic.call(peer, {:slow, 0})
    end

    test "past max_calls at once, the server says busy, and the caller is told it was the other side" do
      {_, port, _} = listen(max_calls: 1)
      peer = connect(port)

      task = Task.async(fn -> Hermetic.call(peer, {:slow, 300}) end)
      assert_receive {:slow_started, 300}, 1_000
      assert {:error, {:remote, :busy}} = Hermetic.call(peer, {:slow, 0})
      assert {:ok, :done} = Task.await(task)
    end
  end

  describe "the seal" do
    test "a call no clause matches is not understood, and the connection stays" do
      {_, port, _} = listen()
      {s, {:ready, 1}} = raw(port)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:fail, 0, :not_understood} = ask(s, {:call, 0, {:launch, :missiles}, nil})
        assert {:fail, 1, :refused} = ask(s, {:call, 1, {:grant, self()}, nil})
        # Version 2's grant, on a connection that speaks version 1.
        assert {:fail, 2, :not_understood} = ask(s, {:call, 2, {:grant, "a", "extra"}, nil})
        # A message the server sends, not the client.
        assert {:fail, 4, :not_understood} = ask(s, {:call, 4, {:revoke, "a"}, nil})
      end)

      assert {:reply, 5, {:granted, 1}} = ask(s, {:call, 5, {:grant, "a"}, nil})
    end

    test "a function, a process id or a reference never gets through" do
      {_, port, _} = listen()
      {s, {:ready, 1}} = raw(port)

      ExUnit.CaptureLog.capture_log(fn ->
        # Each its own number: one said again is refused for that alone.
        for {evil, ref} <-
              Enum.with_index([fn -> :ok end, self(), make_ref(), %{__struct__: URI}]) do
          assert {:fail, ^ref, :refused} = ask(s, {:call, ref, {:grant, evil}, nil})
        end
      end)
    end

    test "a frame that is not a term, or not an envelope, ends the connection" do
      {_, port, _} = listen()

      {s, _} = raw(port)
      :ok = :gen_tcp.send(s, "this is not a term")
      assert {:error, :closed} = answer(s)

      {s, _} = raw(port)
      :ok = :gen_tcp.send(s, :erlang.term_to_binary({:please, :run, "rm -rf /"}))
      assert {:error, :closed} = answer(s)
    end

    test "a term naming an atom that does not exist is not decoded" do
      {_, port, _} = listen()
      {s, _} = raw(port)

      # Built by hand: term_to_binary of an atom no node has ever seen.
      name = "hermetic_never_an_atom_#{System.unique_integer([:positive])}"
      frame = <<131, 104, 2, 119, 4, "cast", 119, byte_size(name)>> <> name
      :ok = :gen_tcp.send(s, frame)
      assert {:error, :closed} = answer(s)
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "a frame over the size limit ends the connection" do
      {_, port, _} = listen(max_frame_bytes: 1_000)
      {s, _} = raw(port)

      :ok =
        :gen_tcp.send(
          s,
          :erlang.term_to_binary({:cast, 1, {:note, String.duplicate("x", 5_000)}})
        )

      assert {:error, :closed} = answer(s)
    end

    test "a hello that isn't one is refused" do
      {_, port, _} = listen()
      nonce = <<0::256>>

      assert {_, {:refused, :not_a_hello}} =
               raw(port, first: {:hello, <<5::32>>, "demo", 123, <<1_048_576::32>>, nonce})

      # Versions out of order, none, or more than 32 of them.
      assert {_, {:refused, :not_a_hello}} =
               raw(port,
                 first: {:hello, <<5::32>>, "demo", <<2::32, 1::32>>, <<1_048_576::32>>, nonce}
               )

      assert {_, {:refused, :not_a_hello}} =
               raw(port, first: {:hello, <<5::32>>, "demo", <<>>, <<1_048_576::32>>, nonce})

      assert {_, {:refused, :not_a_hello}} =
               raw(port,
                 first:
                   {:hello, <<5::32>>, "demo", Hermetic.Test.Wire.pack(Enum.to_list(1..33)),
                    <<1_048_576::32>>, nonce}
               )

      assert {_, {:refused, :handshake}} = raw(port, first: {:hello, 1, "demo", [], nonce})
      # Revision 4's hello: a name, a fingerprint and a nonce.
      assert {_, {:refused, :handshake}} =
               raw(port, first: {:hello, 4, "demo", <<1::128>>, nonce})
    end

    test "authenticate decides who may connect" do
      {_, port, _} =
        listen(
          authenticate: fn hello ->
            if hello[:token] == "secret", do: {:ok, :a}, else: {:error, :no}
          end
        )

      assert {_, {:refused, :not_allowed}} =
               raw(port, hello: %{token: "wrong"})

      assert {_, {:ready, 1}} =
               raw(port, hello: %{token: "secret"})

      # A hello is a map of plain data, whatever is in it.
      assert {_, {:refused, :bad_hello}} = raw(port, hello: [token: "secret"])
      assert {_, {:refused, :bad_hello}} = raw(port, hello: %{token: "secret", pid: self()})
    end
  end

  describe "versions" do
    test "two sides speak the highest version both know" do
      {listener, port, _} = listen(versions: [1, 2])

      old = connect(port, versions: [1])
      assert {:ok, %{version: 1, protocol: "demo"}} = Hermetic.info(old)
      assert {:ok, {:version, 1}} = Hermetic.call(old, :version)

      new = connect(port, versions: [2, 1, 3])
      assert {:ok, %{version: 2}} = Hermetic.info(new)
      assert {:ok, {:version, 2}} = Hermetic.call(new, :version)

      # Version 2's grant says where; version 1 does not understand it.
      assert {:ok, {:granted, 10}} = Hermetic.call(new, {:grant, "a", "sjc"})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(old, {:grant, "a", "sjc"})
      end)

      for {_, server} <- Hermetic.Test.Listening.peers(listener),
          do: assert(Hermetic.Test.Peers.info(server).version in [1, 2])
    end

    test "by hand: the welcome says the pick" do
      {_, port, _} = listen(versions: [1, 2, 5])
      assert {_, {:ready, 1}} = raw(port)
      assert {_, {:ready, 2}} = raw(port, versions: [2, 3, 4])
      assert {_, {:ready, 5}} = raw(port, versions: [1, 2, 5, 9])
    end

    test "no version in common, or another protocol, is refused" do
      test = self()
      id = "versions-#{System.unique_integer()}"

      :telemetry.attach(
        id,
        [:hermetic, :refused],
        fn _, _, meta, _ -> send(test, {:refused, meta.what, meta.reason}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      {_, port, _} = listen(versions: [2, 3])
      assert {_, {:refused, :no_common_version, <<2::32, 3::32>>}} = raw(port, versions: [1, 4])
      assert_receive {:refused, :hello, :no_common_version}
      assert {_, {:refused, :wrong_protocol}} = raw(port, protocol: "other", versions: [2])
      assert_receive {:refused, :hello, :wrong_protocol}

      # A real client with nothing in common stays down.
      opts =
        [
          protocol: "demo",
          versions: [1],
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port
        ] ++ @fast

      peer = start_supervised!({Hermetic.Peer, opts}, id: make_ref())
      assert_receive {:refused, :hello, :no_common_version}, 2_000
      assert Hermetic.Test.Peers.info(peer).status == :down
      assert {:ok, %{version: nil}} = Hermetic.info(peer)
    end

    test "versions: and protocol: are checked" do
      base = [transport: :tcp, anyone: true, host: "127.0.0.1", port: 1]

      assert_raise ArgumentError, ~r/missing option protocol:/, fn ->
        Hermetic.Options.validate!(base, :client)
      end

      for bad <- [[], [0], [1, 1], ["1"], 1, Enum.to_list(1..33)] do
        assert_raise ArgumentError, ~r/versions:/, fn ->
          Hermetic.Options.validate!([protocol: "demo", versions: bad] ++ base, :client)
        end
      end

      assert %{protocol: "Coffee.Protocol", versions: [1, 2, 3]} =
               Hermetic.Options.validate!(
                 [protocol: Coffee.Protocol, versions: [3, 1, 2]] ++ base,
                 :client
               )

      assert_raise ArgumentError, ~r/it is protocol: now/, fn ->
        Hermetic.Options.validate!([contract: Coffee.Protocol] ++ base, :client)
      end
    end

    test "a name with only an IPv6 address, and a listener bound to one address" do
      {_, port, _} = listen(ip: {0, 0, 0, 0, 0, 0, 0, 1})
      peer = connect(port, host: "::1")
      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
      assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = Hermetic.Transport.resolve("::1")
    end
  end

  describe "telemetry" do
    test "connections, calls and refusals are reported" do
      test = self()
      id = "telemetry-#{System.unique_integer()}"

      :telemetry.attach_many(
        id,
        [[:hermetic, :connection, :up], [:hermetic, :call, :stop], [:hermetic, :refused]],
        fn event, measurements, meta, _ -> send(test, {:event, event, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      {_, port, _} = listen()
      peer = connect(port)
      assert_receive {:event, [:hermetic, :connection, :up], _, %{role: :client, version: 1}}

      {:ok, _} = Hermetic.call(peer, {:grant, "a"})

      assert_receive {:event, [:hermetic, :call, :stop], %{duration: d},
                      %{message: :grant, result: :ok}}
                     when is_integer(d)

      {s, _} = raw(port)

      ExUnit.CaptureLog.capture_log(fn ->
        ask(s, {:call, 0, {:launch, 1}, nil})
      end)

      assert_receive {:event, [:hermetic, :refused], %{count: 1}, %{what: :call, role: :server}}
    end
  end

  describe "the network" do
    test "a client reconnects by itself, and its watchers are told" do
      {_listener, port, id} = listen()
      peer = connect(port)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}, 1_000

      stop_supervised!(id)
      assert_receive {:hermetic, ^peer_ref, :down}, 1_000
      assert {:error, :disconnected} = Hermetic.call(peer, {:grant, "a"})

      listen(port: port)
      assert_receive {:hermetic, ^peer_ref, :up}, 2_000
      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a server that goes silent is dead after dead_after" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(l)

      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(l)
        :ok = Hermetic.Test.Wire.welcome(s)
        :ok = Hermetic.Test.Wire.send_term(s, Hermetic.Test.Wire.ready())
        # Then say nothing, ever, and keep the socket open.
        Process.sleep(:infinity)
      end)

      # Watched from before it connects, so a busy machine can't hide the
      # short time it is up between two looks.
      opts =
        [
          protocol: "demo",
          handler: ClientHandler,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port
        ] ++
          Keyword.merge(@fast, heartbeat_ms: 50, dead_after_ms: 300)

      peer = start_supervised!({Hermetic.Peer, opts}, id: make_ref())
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

    # A listener stopped in order lets calls being answered finish, for
    # up to shutdown_grace (see the tight tests); with none, it drops
    # them as a connection that drops does.
    test "calls waiting when the connection drops are told at once" do
      {_listener, port, id} = listen(shutdown_grace_ms: 0)
      peer = connect(port)

      task = Task.async(fn -> Hermetic.call(peer, {:slow, 2_000}, 5_000) end)
      assert_receive {:slow_started, 2_000}, 1_000
      stop_supervised!(id)
      assert {:error, :interrupted} = Task.await(task, 1_000)
    end

    test "the newest connection under an id replaces the older" do
      {listener, port, _} = listen(authenticate: fn hello -> {:ok, hello[:id]} end)

      first = connect(port, hello: %{id: "node-1"})
      first_ref = Hermetic.watch(first)
      second = connect(port, hello: %{id: "node-1"})

      # The first is told, and stays out: no swapping back and forth.
      assert_receive {:hermetic, ^first_ref, :replaced}, 1_000
      Process.sleep(300)
      assert Hermetic.Test.Peers.info(first).status == :replaced
      assert Hermetic.Test.Peers.info(second).status == :up
      assert {:error, :disconnected} = Hermetic.call(first, {:grant, "a"})
      assert {:ok, {:granted, 1}} = Hermetic.call(second, {:grant, "a"})
      assert Hermetic.Test.Listening.whereis(listener, "node-1") |> is_pid()
    end
  end
end
