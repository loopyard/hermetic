defmodule Tether.SupervisionTest.Handler do
  @moduledoc false
  # What the listeners here answer with: the protocol "supervision".
  @behaviour Tether.Handler

  @impl true
  def handle_call(:ping, _peer), do: :pong
  def handle_call(:quick, _peer), do: :done

  @impl true
  # A cast that takes as long as it is asked to: slow work in a handler.
  def handle_cast({:slow, ms}, _peer) when is_integer(ms) and ms in 0..5_000,
    do: Process.sleep(ms)
end

defmodule Tether.SupervisionTest do
  @moduledoc """
  Supervision is the front door: `{Tether.Listener, opts}` and
  `{Tether.Client, opts}` in an application's children, each found by
  its `name:`, an atom or `{:via, ...}`, started again by its supervisor
  when it dies. A child spec is plain data: it keeps its id, name and
  restart, refuses a bad option as it is built, and starts again after
  `:tether` restarts or Tether's own modules are loaded anew.
  """
  # Fixed registered names, an Application.stop(:tether), and Tether's
  # own modules loaded again under every other test: nothing else may run.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Tether.Test.Helpers

  alias Tether.SupervisionTest.Handler
  alias Tether.Test.Greeter

  @secret String.duplicate("s", 32)
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {10, 50}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  def secret, do: @secret

  defp listener(opts),
    do:
      opts ++
        [
          protocol: "greeting",
          handler: Greeter,
          transport: :memory,
          secret: {__MODULE__, :secret, []},
          hello: %{site: "hq"},
          authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
        ]

  defp client(opts),
    do:
      opts ++
        [
          protocol: "greeting",
          transport: :memory,
          secret: {__MODULE__, :secret, []},
          hello: %{id: "shop"}
        ]

  # Both ends in one tree, as an application would start them.
  defp tree(listener_name, client_name) do
    at = {__MODULE__, make_ref()}

    start_supervised!(%{
      id: :tree,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {Tether.Listener, listener(name: listener_name, address: at)},
             {Tether.Client, client(name: client_name, address: at)}
           ],
           [strategy: :rest_for_one]
         ]}
    })
  end

  # Listener and client options of the protocol "supervision"; `extra`
  # first, so it wins.
  defp server(extra) do
    extra ++
      [
        protocol: "supervision",
        handler: Handler,
        secret: @secret,
        authenticate: fn hello -> {:ok, hello.id, %{}} end
      ] ++ @fast_listener
  end

  defp dialer(extra),
    do: extra ++ [protocol: "supervision", hello: %{id: "c"}, secret: @secret] ++ @fast

  defp address, do: {__MODULE__, make_ref()}

  # A listener and a client over TCP, each stopped when the test ends.
  defp tcp_listen do
    {:ok, l} = Tether.Test.Listening.start(server(transport: :tcp, port: 0))
    on_exit(fn -> halt(l) end)
    l
  end

  defp tcp_connect(l) do
    {:ok, c} =
      Tether.connect(dialer(transport: :tcp, host: "127.0.0.1", port: Tether.address(l)))

    Process.unlink(c)
    on_exit(fn -> halt(c) end)
    wait_up(c, 3_000)
  end

  defp halt(pid) do
    GenServer.stop(pid, :normal, 10_000)
  catch
    :exit, _ -> :ok
  end

  describe "both ends under a supervisor" do
    test "both ends start under a supervisor, each found by an atom name" do
      sup = tree(:supervision_hq, :supervision_shop)

      assert [
               {Tether.Client, client, :worker, _},
               {Tether.Listener, listener, :supervisor, _}
             ] =
               Supervisor.which_children(sup)

      assert Process.whereis(:supervision_hq) == listener
      assert Process.whereis(:supervision_shop) == client
      assert eventually(fn -> up?(:supervision_shop) end, 3_000)
      assert {:ok, {:you, "shop", :paid}} = Tether.call(:supervision_shop, :me)
      assert eventually(fn -> match?([{"shop", _}], Tether.peers(:supervision_hq)) end, 3_000)
    end

    test "a watch survives the gap while the application's Registry restarts" do
      registry = __MODULE__.Names
      shop = {:via, Registry, {registry, :shop, :metadata}}
      hq = {:via, Registry, {registry, :hq}}
      ref = Tether.watch({:via, Registry, {registry, :shop}})
      on_exit(fn -> Tether.unwatch(ref) end)
      assert_receive {:tether, ^ref, :down}

      for _ <- 1..2 do
        assert {:error, :disconnected} = Tether.call(shop, :me)
        assert {:error, :disconnected} = Tether.cast(shop, :note)
        assert {:error, :disconnected} = Tether.sync(shop)
        assert {:error, :disconnected} = Tether.info(shop)
        assert {:error, :disconnected} = Tether.broadcast(hq, :note)
        assert Tether.address(hq) == nil
        assert :ok = Tether.stop(shop)

        start_supervised!({Registry, keys: :unique, name: registry})
        tree(hq, shop)
        assert_receive {:tether, ^ref, :up}, 3_000
        assert {:ok, {:you, "shop", :paid}} = Tether.call(shop, :me)
        stop_supervised!(:tree)
        assert_receive {:tether, ^ref, :down}, 3_000
        stop_supervised!(registry)
      end
    end

    test "and by {:via, Registry, ...}" do
      registry = :"supervision_registry_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: registry})
      hq = {:via, Registry, {registry, :hq}}
      shop = {:via, Registry, {registry, :shop}}
      _sup = tree(hq, shop)

      assert [{listener, _}] = Registry.lookup(registry, :hq)
      assert [{client, _}] = Registry.lookup(registry, :shop)
      assert eventually(fn -> up?(shop) end, 3_000)
      assert {:ok, {:you, "shop", :paid}} = Tether.call(shop, :me)
      assert Tether.address(hq) == Tether.address(listener)
      assert eventually(fn -> match?([{"shop", _}], Tether.peers(hq)) end, 3_000)
      assert :ok = Tether.sync(shop)
      assert up?(client)
    end

    test "a client killed is started again by its supervisor, and connects again" do
      sup = tree(:supervision_hq2, :supervision_shop2)
      assert eventually(fn -> up?(:supervision_shop2) end, 3_000)
      first = Process.whereis(:supervision_shop2)
      Process.exit(first, :kill)

      assert eventually(
               fn ->
                 pid = Process.whereis(:supervision_shop2)
                 is_pid(pid) and pid != first and up?(pid)
               end,
               3_000
             )

      assert Process.alive?(sup)
    end
  end

  describe "child specs" do
    test "the child specs: ids, restart, and a bad option refused as the spec is built" do
      spec = Tether.Client.child_spec(client(address: :x))

      assert %{
               id: Tether.Client,
               restart: :transient,
               start: {Tether.Client, :start_link, [_]}
             } =
               spec

      assert Tether.Client.child_spec(client(address: :x, id: :mine)).id == :mine

      spec = Tether.Listener.child_spec(listener(address: :x))
      assert %{id: Tether.Listener, type: :supervisor} = spec

      assert_raise ArgumentError, ~r/secert:.*secret:/, fn ->
        Supervisor.child_spec({Tether.Client, client(address: :x, secert: @secret)}, [])
      end

      assert_raise ArgumentError, ~r/backoff_ms: is not an option of a listener/, fn ->
        Supervisor.child_spec({Tether.Listener, listener(address: :x, backoff_ms: {1, 2})}, [])
      end
    end

    test "keep :id, :name, overrides and restart semantics" do
      Process.flag(:trap_exit, true)
      at = address()
      name = :"supervision_listener_#{System.unique_integer([:positive])}"

      spec =
        Supervisor.child_spec(
          {Tether.Listener, server(transport: :memory, address: at, name: name)},
          id: :mine
        )

      assert spec.id == :mine
      {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
      first = Process.whereis(name)
      assert is_pid(first)

      # Permanent: killed, it's started again, under its name, at its address.
      Process.exit(first, :kill)

      assert eventually(
               fn -> is_pid(Process.whereis(name)) and Process.whereis(name) != first end,
               2_000
             )

      {:ok, c} =
        Tether.Peer.start_link(dialer(transport: :memory, address: at, name: :supervision_client))

      assert Process.whereis(:supervision_client) == c
      assert eventually(fn -> up?(c) end, 2_000)
      GenServer.stop(c)

      # A peer's spec: transient, and an :id given in opts is its id.
      peer_spec = Tether.Peer.child_spec(dialer(transport: :memory, address: at, id: :p))
      assert peer_spec.id == :p and peer_spec.restart == :transient
      assert {:ok, _} = Supervisor.start_child(sup, peer_spec)
      Supervisor.stop(sup)
    end

    # A hot code upgrade (a release upgrade, or recompiling Tether in a
    # running node) changes Tether.Listener and purges the old version.
    # A child spec that held a fun of the old module would raise
    # BadFunctionError on every restart, until its supervisor gave up. The
    # child spec is the options as given, plain data, and nothing Tether
    # keeps is a fun, so the listener starts again on the new code.
    test "survive a hot upgrade of Tether.Listener" do
      Process.flag(:trap_exit, true)

      {:ok, sup} =
        Supervisor.start_link(
          [{Tether.Listener, server(transport: :memory, address: address())}],
          strategy: :one_for_one
        )

      {:ok, plain} =
        Supervisor.start_link(
          [
            %{
              id: :plain,
              start:
                {Tether.Listener, :start_link, [server(transport: :memory, address: address())]},
              type: :supervisor
            }
          ],
          strategy: :one_for_one
        )

      source = File.read!(Path.expand("../lib/tether/listener.ex", __DIR__))

      upgraded =
        String.replace_suffix(
          String.trim_trailing(source),
          "end",
          "  def __upgraded__, do: 2\nend\n"
        )

      conflicts = Code.get_compiler_option(:ignore_module_conflict)

      try do
        Code.put_compiler_option(:ignore_module_conflict, true)
        Code.compile_string(upgraded, "listener_upgraded.ex")
        :code.purge(Tether.Listener)
        # Time for a supervisor whose restarts fail to run out of its
        # restart intensity and give up: what this test proves doesn't happen.
        Process.sleep(300)

        plain_ok =
          Process.alive?(plain) and
            match?([{:plain, p, _, _}] when is_pid(p), Supervisor.which_children(plain))

        listener_ok =
          Process.alive?(sup) and
            match?([{_, p, _, _}] when is_pid(p), Supervisor.which_children(sup))

        assert plain_ok, "even a child spec of data didn't survive; the test is wrong"
        assert listener_ok, "the supervisor holding the listener's child spec gave up"
      after
        Code.compile_string(source, Path.expand("../lib/tether/listener.ex", __DIR__))
        Code.put_compiler_option(:ignore_module_conflict, conflicts)
        if Process.alive?(sup), do: Supervisor.stop(sup)
        if Process.alive?(plain), do: Supervisor.stop(plain)
      end
    end

    # A child spec once held the options encrypted under a key made each
    # time :tether started: a spec built before a restart of :tether
    # could no longer start, and took its supervisor down. A child spec
    # holds the options as given now, which start the same after any
    # restart.
    test "a listener started before :tether restarts can still be restarted by its supervisor" do
      Process.flag(:trap_exit, true)

      {:ok, sup} =
        Supervisor.start_link(
          [{Tether.Listener, server(transport: :tcp, anyone: true, port: 0)}],
          strategy: :one_for_one,
          max_restarts: 3
        )

      [{_, l, _, _}] = Supervisor.which_children(sup)

      :ok = Application.stop(:tether)
      {:ok, _} = Application.ensure_all_started(:tether)

      Process.exit(l, :kill)

      restarted =
        eventually(
          fn ->
            Process.alive?(sup) and
              match?([{_, p, _, _}] when is_pid(p) and p != l, Supervisor.which_children(sup))
          end,
          3_000
        )

      if Process.alive?(sup), do: Supervisor.stop(sup)

      assert restarted,
             "after :tether restarted, the supervisor couldn't start the listener again " <>
               "(supervisor alive: #{Process.alive?(sup)})"
    end
  end

  describe "code loaded anew" do
    test "a connection, its supervisor, inbox and writer, and an accepting listener survive two loads" do
      l = tcp_listen()
      c = tcp_connect(l)
      # Its server peer is the listener's once it has read the client's :here.
      [{"c", server}] = Tether.Test.Listening.peers(l)
      # A peer's inbox, writer and supervisor are its own processes, which
      # no public function names: read from its state.
      %{inbox: inbox, writer: writer, supervisor: supervisor} = :sys.get_state(server)
      client_supervisor = :sys.get_state(c).supervisor
      c_ref = Tether.watch(c)
      assert_receive {:tether, ^c_ref, :up}

      for module <- [
            Tether.Peer,
            Tether.Peer.Inbox,
            Tether.Peer.Writer,
            Tether.Peer.Supervisor,
            Tether.Listener.Acceptor
          ] do
        {^module, bin, file} = :code.get_object_code(module)

        for _ <- 1..2 do
          :code.purge(module)
          {:module, ^module} = :code.load_binary(module, file, bin)
        end
      end

      # Time for anything the loads killed to be seen going: what this
      # test proves doesn't happen.
      Process.sleep(100)
      assert Process.alive?(inbox)
      assert Process.alive?(writer)
      assert Process.alive?(supervisor)
      assert Process.alive?(client_supervisor)
      assert Process.alive?(server)
      assert Process.alive?(l)
      refute_received {:tether, ^c_ref, :down}
      assert {:ok, :pong} = Tether.call(c, :ping)
      assert :ok = Tether.cast(c, {:slow, 0})
      assert :ok = Tether.sync(c)

      # And the listener still accepts.
      tcp_connect(l)
    end
  end
end
