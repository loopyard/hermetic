defmodule HermeticTest do
  use ExUnit.Case, async: false

  alias Hermetic.Test.{V1, V2, ServerRouter, ClientRouter}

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
        [contract: V1, router: ServerRouter, transport: :tcp, anyone: true, port: 0] ++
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
          contract: V1,
          router: ClientRouter,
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

  # A client by hand (see Hermetic.Test.Wire): offers V1 unless told
  # otherwise, proves nothing, and gives the socket and what the server
  # said last.
  defp raw(port, opts \\ []),
    do: Hermetic.Test.Wire.handshake(port, Keyword.put_new(opts, :contract, V1))

  defp ask(s, term) do
    :ok = :gen_tcp.send(s, :erlang.term_to_binary(term))
    answer(s)
  end

  defp answer(s) do
    case :gen_tcp.recv(s, 0, 1_000) do
      {:ok, frame} ->
        term = :erlang.binary_to_term(frame)
        if Hermetic.Test.Wire.unasked?(term), do: answer(s), else: term

      error ->
        error
    end
  end

  describe "calls and casts" do
    test "a call is answered with a reply the contract allows" do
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

    test "what this side would send that the contract does not allow is never sent" do
      {_, port, _} = listen()
      peer = connect(port)

      assert {:error, {:invalid, {:no_such_message, :launch}}} = Hermetic.call(peer, {:launch, 1})
      assert {:error, {:invalid, {:bad_field, :host}}} = Hermetic.call(peer, {:grant, 42})

      assert {:error, {:invalid, {:bad_field, :host}}} =
               Hermetic.call(peer, {:grant, String.duplicate("x", 65)})

      # Only the server may revoke.
      assert {:error, {:invalid, {:not_from, :client, :revoke}}} =
               Hermetic.cast(peer, {:revoke, "a.example"})

      assert {:ok, {:granted, 1}} = Hermetic.call(peer, {:grant, "a"})
    end

    test "a handler that raises, or answers outside the contract, is an error to the caller" do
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
    test "a call the contract does not allow is refused, and the connection stays" do
      {_, port, _} = listen()
      {s, {:ready, nil}} = raw(port)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:fail, 0, :refused} = ask(s, {:call, 0, {:launch, :missiles}, nil})
        assert {:fail, 1, :refused} = ask(s, {:call, 1, {:grant, self()}, nil})
        assert {:fail, 2, :refused} = ask(s, {:call, 2, {:grant, "a", "extra"}, nil})
        assert {:fail, 3, :refused} = ask(s, {:call, 3, {:grant, <<0xFF, 0xFE>>}, nil})
        # A message the server sends, not the client.
        assert {:fail, 4, :refused} = ask(s, {:call, 4, {:revoke, "a"}, nil})
      end)

      assert {:reply, 5, {:granted, 1}} = ask(s, {:call, 5, {:grant, "a"}, nil})
    end

    test "a function, a process id or a reference never gets through as a field" do
      {_, port, _} = listen()
      {s, {:ready, nil}} = raw(port)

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
      assert {_, {:refused, :not_a_hello}} = raw(port, print: 123)
      assert {_, {:refused, :handshake}} = raw(port, first: {:hello, 1, "demo", [], <<0::256>>})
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

      assert {_, {:ready, nil}} =
               raw(port, hello: %{token: "secret"})
    end
  end

  describe "shapes" do
    test "the same shape: the fingerprints match, and nothing more is said" do
      {_, port, _} = listen()
      assert {_, {:ready, nil}} = raw(port)
      peer = connect(port)
      assert {:ok, %{shared: :all, contract: V1}} = Hermetic.info(peer)
    end

    test "a grown contract: each side speaks what both describe alike" do
      {listener, port, _} = listen()
      grown = connect(port, contract: V2, router: nil)
      assert eventually(fn -> Hermetic.Test.Peers.info(grown).status == :up end)

      shared = Hermetic.Test.Peers.info(grown).shared
      assert :whoami in shared and :note in shared and :revoke in shared
      refute :grant in shared

      # What the other side doesn't share is never sent.
      assert {:error, :not_shared} = Hermetic.call(grown, {:grant, "a", "sjc"})
      assert {:ok, {:you, _}} = Hermetic.call(grown, :whoami)

      [{_, server}] = Hermetic.Test.Listening.peers(listener)
      assert Hermetic.Test.Peers.info(server).shared == shared
      assert :ok = Hermetic.cast(server, {:revoke, "a"})
    end

    test "a message sent anyway that isn't shared is refused" do
      {_, port, _} = listen()
      assert {s, {:ready, shape}} = raw(port, contract: V2, shape: V2.__hermetic__(:shape))
      assert shape == V1.__hermetic__(:shape)
      assert {:fail, 0, :refused} = ask(s, {:call, 0, {:grant, "a"}, nil})
      assert {:reply, 1, {:you, _}} = ask(s, {:call, 1, :whoami, nil})
    end

    test "another name, other pins, or nothing in common is refused" do
      {_, port, _} = listen()
      shape = V1.__hermetic__(:shape)
      assert {_, {:refused, :wrong_contract}} = raw(port, name: "other")

      for theirs <- [
            Map.put(shape, "pins", [{{"amount"}, {"cents"}}]),
            Map.put(shape, "messages", %{}),
            nil
          ] do
        assert {_, {:refused, :contract_mismatch}} = raw(port, print: "different", shape: theirs)
      end
    end

    test "a contract is its name, pins and shape, and the fingerprint is the shape's" do
      assert V1.__hermetic__(:fingerprint) != V2.__hermetic__(:fingerprint)

      assert V1.__hermetic__(:fingerprint) ==
               Hermetic.Contract.fingerprint(V1.__hermetic__(:shape))

      [{named, _}] =
        Code.compile_string("""
        defmodule HermeticTest.Named do
          use Hermetic.Contract, pins: [amount: :cents]
          cast :note, [text: :string], from: :client
        end
        """)

      assert named.__hermetic__(:name) == "HermeticTest.Named"
      assert named.__hermetic__(:pins) == [amount: :cents]

      assert_raise CompileError, ~r/has no version/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.Versioned do
          use Hermetic.Contract, version: 2
        end
        """)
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
      assert_receive {:event, [:hermetic, :connection, :up], _, %{role: :client, shared: :all}}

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
          contract: V1,
          router: ClientRouter,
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

  describe "routers are checked when they compile" do
    test "a message the other side may send with no route" do
      assert_raise CompileError, ~r/no route for note/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.Missing do
          use Hermetic.Router, contract: Hermetic.Test.V1, role: :server
          call :grant, Hermetic.Test.Server, :grant
          call :slow, Hermetic.Test.Server, :slow
          call :boom, Hermetic.Test.Server, :boom
          call :lie, Hermetic.Test.Server, :lie
          call :whoami, Hermetic.Test.Server, :whoami, peer: true
        end
        """)
      end
    end

    test "a message routed twice" do
      assert_raise CompileError, ~r/revoke is routed twice/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.Twice do
          use Hermetic.Router, contract: Hermetic.Test.V1, role: :client
          cast :revoke, Hermetic.Test.Client, :revoke, peer: true
          cast :revoke, Hermetic.Test.Client, :revoke, peer: true
        end
        """)
      end
    end

    test "a route for a message this side sends, or that does not exist" do
      assert_raise CompileError, ~r/sent by the client/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.WrongSide do
          use Hermetic.Router, contract: Hermetic.Test.V1, role: :client
          cast :revoke, Hermetic.Test.Client, :revoke
          call :grant, Hermetic.Test.Server, :grant
        end
        """)
      end

      assert_raise CompileError, ~r/has no message launch/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.NoSuch do
          use Hermetic.Router, contract: Hermetic.Test.V1, role: :client
          cast :revoke, Hermetic.Test.Client, :revoke
          cast :launch, Hermetic.Test.Client, :revoke
        end
        """)
      end
    end

    # A warning, once the handler is compiled: the router does not depend
    # on its handlers at compile time (see test/router_test.exs).
    test "a route to a function that does not exist" do
      {_, [warning]} =
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Code.with_diagnostics(fn ->
            Code.compile_string("""
            defmodule HermeticTest.NoFunction do
              use Hermetic.Router, contract: Hermetic.Test.V1, role: :client
              cast :revoke, Hermetic.Test.Client, :revoke_all
            end
            """)
          end)
        end)
        |> elem(0)

      assert warning.message =~ ~r/revoke_all\/1, which does not exist/
      assert warning.position == 3
    end

    test "a contract with a type Hermetic does not know, or a call with no replies" do
      assert_raise CompileError, ~r/is not a type/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.BadType do
          use Hermetic.Contract, name: :bad
          cast :run, [code: :function], from: :client
        end
        """)
      end

      assert_raise CompileError, ~r/needs reply/, fn ->
        Code.compile_string("""
        defmodule HermeticTest.NoReply do
          use Hermetic.Contract, name: :bad
          call :ask, [], from: :client
        end
        """)
      end
    end
  end
end
