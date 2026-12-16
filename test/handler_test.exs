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

defmodule Hermetic.HandlerTest do
  @moduledoc """
  A callback module in place of a contract (`Hermetic.Handler`), and
  versions in place of a fingerprint: a message no clause matches is
  refused and nothing crashes, a failure deeper than the clause is a
  failure, only plain data crosses, and two sides speak the highest
  version of the protocol both list.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hermetic.HandlerTest.CastsOnly
  alias Hermetic.Test.{ClientHandler, Listening, ServerHandler, Wire}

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

  defp dial(listener, name, opts \\ []) do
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
    client
  end

  defp connect(listener, name, opts \\ []) do
    client = dial(listener, name, opts)
    up(Hermetic.watch(client))
    client
  end

  defp up(ref) do
    receive do
      {:hermetic, ^ref, :up} -> :ok
      {:hermetic, ^ref, :down} -> up(ref)
    after
      5_000 -> flunk("never came up")
    end
  end

  # The next frame a by-hand peer is sent that isn't a heartbeat or an ack.
  defp answer(s) do
    case Wire.recv_term(s, 2_000) do
      {:ok, term} -> if Wire.unasked?(term), do: answer(s), else: {:ok, term}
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
  end

  describe "versions" do
    test "two sides speak the highest both list, and the handler and info/1 are told", %{
      name: name
    } do
      listener = listen(name, versions: [2, 1])

      for {versions, speaks} <- [{[1], 1}, {[2], 2}, {[1, 2, 3], 2}, {[3, 2], 2}] do
        id = "speaks-#{inspect(versions)}"
        client = connect(listener, name, versions: versions, hello: %{id: id})

        assert {:ok, %{protocol: ^name, version: ^speaks, status: :up}} = Hermetic.info(client)
        # The server's handler is told the same, as peer.version.
        assert {:ok, {:version, ^speaks}} = Hermetic.call(client, :version)

        server = Hermetic.whereis(listener, id)
        assert {:ok, %{protocol: ^name, version: ^speaks, role: :server}} = Hermetic.info(server)
      end
    end

    test "a message of a version is understood only by a connection that speaks it", %{
      name: name
    } do
      listener = listen(name, versions: [1, 2])
      old = connect(listener, name, versions: [1], hello: %{id: "old"})
      new = connect(listener, name, versions: [1, 2], hello: %{id: "new"})

      capture_log(fn ->
        assert {:error, :not_understood} = Hermetic.call(old, {:grant, "a.example", "eu"})
      end)

      assert {:ok, {:granted, 90}} = Hermetic.call(new, {:grant, "a.example", "eu"})
      # What version 1 had, both still understand.
      assert {:ok, {:granted, 9}} = Hermetic.call(old, {:grant, "a.example"})
      assert {:ok, {:granted, 9}} = Hermetic.call(new, {:grant, "a.example"})
    end

    test "with no version in common the client is refused, and never comes up", %{name: name} do
      listener = listen(name, versions: [1, 2])
      client = dial(listener, name, versions: [3])
      ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^ref, :down}

      # Refused, and refused again at each redial.
      for _ <- 1..2 do
        assert_receive {:event, [:hermetic, :refused],
                        %{role: :server, what: :hello, reason: :no_common_version}},
                       5_000
      end

      refute_received {:hermetic, ^ref, :up}
      assert {:ok, %{status: :down, version: nil}} = Hermetic.info(client)
      assert Hermetic.peers(listener) == []
    end

    test "another protocol's client is refused :wrong_protocol", %{name: name} do
      listener = listen(name)
      client = dial(listener, name <> "_other")
      ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^ref, :down}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :hello, reason: :wrong_protocol}},
                     5_000

      refute_received {:hermetic, ^ref, :up}
      assert Hermetic.peers(listener) == []
    end

    test "by hand: the server says the version it picked and the ones it speaks", %{name: name} do
      listener = listen(name, versions: [1, 2])
      port = Hermetic.address(listener)

      assert {_s, {:ready, 1}} = Wire.handshake(port, protocol: name, versions: [1])
      assert {_s, {:ready, 2}} = Wire.handshake(port, protocol: name, versions: [1, 2, 7])

      assert {_s, {:refused, :no_common_version, <<1::32, 2::32>>}} =
               Wire.handshake(port, protocol: name, versions: [7])

      assert {_s, {:refused, :wrong_protocol}} = Wire.handshake(port, protocol: "another")

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello(name, [2]))

      assert {:ok, {:welcome, 5, <<5::32>>, 2, versions, <<1_048_576::32>>, _hello, _nonce, nil}} =
               Wire.recv_term(s)

      assert Wire.unpack(versions) == [1, 2]
    end

    test "by hand: versions that are not one to 32 of them, positive and ascending, are no hello",
         %{name: name} do
      listener = listen(name, versions: [1, 2])
      port = Hermetic.address(listener)
      nonce = :crypto.strong_rand_bytes(32)

      for versions <- [
            <<>>,
            <<1::32, 1::32>>,
            <<2::32, 1::32>>,
            <<0::32>>,
            <<1::32, 0>>,
            <<0x80000000::32>>,
            Wire.pack(Enum.to_list(1..33)),
            [1],
            1
          ] do
        assert {_s, {:refused, :not_a_hello}} =
                 Wire.handshake(port,
                   first: {:hello, <<5::32>>, name, versions, <<1_048_576::32>>, nonce}
                 ),
               inspect(versions)
      end

      # 32 of them is the most, and is taken.
      assert {_s, {:ready, 2}} =
               Wire.handshake(port, protocol: name, versions: Enum.to_list(1..32))

      # The revision before this one is told so, whatever else it said.
      assert {_s, {:refused, :handshake}} =
               Wire.handshake(port, first: {:hello, 4, name, <<0::128>>, nonce})
    end
  end

  describe "a server that picks another version than the highest in common" do
    # A server by hand: reads the hello, and welcomes with `version` and
    # `versions` (as bytes), unproven.
    defp by_hand(version, versions) do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)
      test = self()

      pid =
        spawn_link(fn ->
          {:ok, s} = :gen_tcp.accept(l)

          {:ok, {:hello, <<5::32>>, _name, said, <<1_048_576::32>>, _nonce}} =
            Wire.recv_term(s, 5_000)

          welcome =
            {:welcome, 5, <<5::32>>, version, versions, <<1_048_576::32>>,
             :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32), nil}

          :ok = Wire.send_term(s, welcome)
          # What the client does next: nothing but close.
          send(test, {:by_hand, Wire.unpack(said), :gen_tcp.recv(s, 0, 5_000)})

          receive do
            :close -> :ok
          end
        end)

      on_exit(fn -> send(pid, :close) end)
      port
    end

    defp client(port, name, versions) do
      opts = [
        protocol: name,
        versions: versions,
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: port
      ]

      {:ok, t} = Hermetic.Transport.connect(:tcp, "127.0.0.1", port, opts, 1_000)
      Hermetic.Handshake.client(t, opts, %{id: "c"}, "run")
    end

    test "is refused :wrong_version, and is sent nothing more", %{name: name} do
      for {version, theirs} <- [
            # An older one than the newest both speak: a downgrade.
            {1, [1, 2]},
            # One the client never said.
            {3, [1, 2, 3]},
            # One the server itself doesn't list.
            {2, [1]},
            {0, [1, 2]},
            {-1, [1, 2]}
          ] do
        port = by_hand(version, Wire.pack(theirs))
        assert {:error, :wrong_version} = client(port, name, [1, 2]), inspect({version, theirs})
        assert_receive {:by_hand, [1, 2], {:error, :closed}}, 5_000
      end
    end

    test "is taken when it is the highest in common", %{name: name} do
      port = by_hand(2, Wire.pack([1, 2, 3]))
      task = Task.async(fn -> client(port, name, [1, 2]) end)
      # The client goes on: its proof comes next.
      assert_receive {:by_hand, [1, 2], {:ok, proof}}, 5_000
      assert {:proof, nil, _bytes} = :erlang.binary_to_term(proof)
      Task.shutdown(task, :brutal_kill)
    end

    test "with a list that is not ascending, or is empty, is no welcome", %{name: name} do
      for theirs <- [<<2::32, 1::32>>, <<1::32, 1::32>>, <<0::32>>] do
        port = by_hand(1, theirs)
        assert {:error, :not_a_welcome} = client(port, name, [1, 2]), inspect(theirs)
        assert_receive {:by_hand, [1, 2], {:error, :closed}}, 5_000
      end
    end

    test "leaves a real client down", %{name: name} do
      port = by_hand(1, Wire.pack([1, 2]))

      {:ok, client} =
        Hermetic.connect(
          protocol: name,
          versions: [1, 2],
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: port,
          backoff_ms: {5_000, 5_000}
        )

      on_exit(fn -> Hermetic.stop(client) end)
      ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^ref, :down}
      assert_receive {:by_hand, [1, 2], {:error, :closed}}, 5_000
      refute_received {:hermetic, ^ref, :up}
      assert {:ok, %{status: :down, version: nil}} = Hermetic.info(client)
    end
  end

  describe "only plain data crosses" do
    test "a reply that is not plain data is :bad_reply to its caller, and a failure of the handler",
         %{name: name} do
      listener = listen(name)
      client = connect(listener, name)

      capture_log(fn ->
        assert {:error, :bad_reply} = Hermetic.call(client, :lie)
      end)

      assert_receive {:event, [:hermetic, :handler, :failed],
                      %{role: :server, what: :call, message: :lie, reason: :bad_reply}}

      assert {:ok, {:granted, 9}} = Hermetic.call(client, {:grant, "a.example"})
    end

    test "what is not plain data is never sent: {:invalid, :not_plain}", %{name: name} do
      listener = listen(name)
      client = connect(listener, name)

      for hostile <- [
            self(),
            make_ref(),
            fn -> :ok end,
            %URI{},
            <<1::3>>,
            [1 | 2],
            {:grant, self()},
            %{self() => 1},
            [[[%{key: {make_ref()}}]]]
          ] do
        assert {:error, {:invalid, :not_plain}} = Hermetic.call(client, hostile)
        assert {:error, {:invalid, :not_plain}} = Hermetic.cast(client, hostile)
      end

      # Nothing went, so nothing is waiting to be acknowledged or refused.
      assert %{unacknowledged: 0, pending: 0} = Hermetic.Test.Peers.info(client)
      refute_received {:event, _, _}

      # Plain data of every kind does go, whatever it is: no clause
      # matches it, which is another thing.
      capture_log(fn ->
        for plain <- [1, 1.5, "text", nil, [], {}, %{"a" => [1, {2, :three}]}, [a: 1]] do
          assert {:error, :not_understood} = Hermetic.call(client, plain)
        end
      end)
    end

    test "by hand: a call or cast that is not plain data is refused, and never reaches the handler",
         %{name: name} do
      listener = listen(name)
      {s, {:ready, 1}} = Wire.handshake(Hermetic.address(listener), protocol: name)

      capture_log(fn ->
        :ok = Wire.send_term(s, {:call, 0, {:grant, self()}, nil})
        assert {:ok, {:fail, 0, :refused}} = answer(s)

        :ok = Wire.send_term(s, {:cast, 1, {:note, make_ref()}})
        :ok = Wire.send_term(s, {:cast, 2, {:note, "fine"}})
        assert_receive {:note, "fine"}, 2_000

        # Seventeen deep is one too many.
        deep = Enum.reduce(1..17, "x", fn _, acc -> [acc] end)
        :ok = Wire.send_term(s, {:call, 1, {:grant, deep}, nil})
        assert {:ok, {:fail, 1, :refused}} = answer(s)
      end)

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :call, reason: :not_plain}}

      assert_receive {:event, [:hermetic, :refused],
                      %{role: :server, what: :cast, reason: :not_plain}}

      refute_received {:note, _}
      :gen_tcp.close(s)
    end

    test "a hello is any map of plain data, and nothing else", %{name: name} do
      listener = listen(name)
      port = Hermetic.address(listener)

      for hello <- [%{}, %{id: "x", tags: ["a", {1, 2}], n: 1.5}, %{"id" => "y"}] do
        assert {_s, {:ready, 1}} = Wire.handshake(port, protocol: name, hello: hello)
      end

      for hello <- [%{id: self()}, [id: "x"], "x", nil, %URI{}] do
        assert {_s, {:refused, :bad_hello}} = Wire.handshake(port, protocol: name, hello: hello)
      end

      assert_raise ArgumentError, ~r/hello: must be a map of plain data/, fn ->
        Hermetic.Options.validate!(
          [
            protocol: name,
            transport: :tcp,
            anyone: true,
            host: "h",
            port: 1,
            hello: %{at: self()}
          ],
          :client
        )
      end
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
