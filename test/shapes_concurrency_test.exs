# Contracts and routers for this file only. All but the last few are named
# "shapes", so they are the same contract at different shapes.

defmodule Hermetic.Test.Shapes.Base do
  use Hermetic.Contract, name: :shapes

  call(:ask, [], from: :client, reply: [ok: []])
  cast(:tell, [text: {:string, max: 64}], from: :server)
  cast(:data, [bytes: {:binary, max: 1024}], from: :either)
end

# Base, grown: a new call from the client and a new cast from the server.
defmodule Hermetic.Test.Shapes.Plus do
  use Hermetic.Contract, name: :shapes

  call(:ask, [], from: :client, reply: [ok: []])
  call(:ask2, [], from: :client, reply: [ok: []])
  cast(:tell, [text: {:string, max: 64}], from: :server)
  cast(:announce, [text: {:string, max: 64}], from: :server)
  cast(:data, [bytes: {:binary, max: 1024}], from: :either)
end

# Base with :ask changed (another reply): shares :tell and :data with Base.
defmodule Hermetic.Test.Shapes.Changed do
  use Hermetic.Contract, name: :shapes

  call(:ask, [], from: :client, reply: [ok: [], nope: []])
  cast(:tell, [text: {:string, max: 64}], from: :server)
  cast(:data, [bytes: {:binary, max: 1024}], from: :either)
end

# Shares only :tell with Base: the only shared message is the server's.
defmodule Hermetic.Test.Shapes.ServerSide do
  use Hermetic.Contract, name: :shapes

  call(:ask, [], from: :client, reply: [yes: []])
  cast(:tell, [text: {:string, max: 64}], from: :server)
  cast(:data, [bytes: {:binary, max: 2048}], from: :either)
end

# Base's messages exactly, but the client must now say who it is.
defmodule Hermetic.Test.Shapes.HelloRequired do
  use Hermetic.Contract, name: :shapes

  hello([id: {:string, max: 16}], from: :client)
  call(:ask, [], from: :client, reply: [ok: []])
  cast(:tell, [text: {:string, max: 64}], from: :server)
  cast(:data, [bytes: {:binary, max: 1024}], from: :either)
end

defmodule Hermetic.Test.Shapes.Handlers do
  @moduledoc false
  def ask, do: :ok
  def ask2, do: :ok
  def data(bytes, peer), do: notify(peer, {:data, peer.pid, bytes})
  def tell(text, peer), do: notify(peer, {:tell, peer.pid, text})
  def announce(text, peer), do: notify(peer, {:announce, peer.pid, text})
  defp notify(peer, message), do: if(pid = peer.assigns[:test], do: send(pid, message))
end

defmodule Hermetic.Test.Shapes.BaseServer do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.Base, role: :server
  call(:ask, Hermetic.Test.Shapes.Handlers, :ask)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

defmodule Hermetic.Test.Shapes.PlusServer do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.Plus, role: :server
  call(:ask, Hermetic.Test.Shapes.Handlers, :ask)
  call(:ask2, Hermetic.Test.Shapes.Handlers, :ask2)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

defmodule Hermetic.Test.Shapes.BaseClient do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.Base, role: :client
  cast(:tell, Hermetic.Test.Shapes.Handlers, :tell, peer: true)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

defmodule Hermetic.Test.Shapes.PlusClient do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.Plus, role: :client
  cast(:tell, Hermetic.Test.Shapes.Handlers, :tell, peer: true)
  cast(:announce, Hermetic.Test.Shapes.Handlers, :announce, peer: true)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

defmodule Hermetic.Test.Shapes.ChangedClient do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.Changed, role: :client
  cast(:tell, Hermetic.Test.Shapes.Handlers, :tell, peer: true)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

defmodule Hermetic.Test.Shapes.ServerSideClient do
  use Hermetic.Router, contract: Hermetic.Test.Shapes.ServerSide, role: :client
  cast(:tell, Hermetic.Test.Shapes.Handlers, :tell, peer: true)
  cast(:data, Hermetic.Test.Shapes.Handlers, :data, peer: true)
end

# A large but ordinary contract: 300 calls of three fields and two replies.
defmodule Hermetic.Test.Shapes.Big do
  use Hermetic.Contract, name: :big

  for i <- 1..300 do
    call(
      :"op_#{i}",
      [a: {:string, max: 64}, b: {:integer, min: 0, max: 100}, c: {:list, :string, max: 10}],
      from: :client,
      reply: [ok: [], error: [reason: :string]]
    )
  end
end

# The same, grown by one message.
defmodule Hermetic.Test.Shapes.BigPlus do
  use Hermetic.Contract, name: :big

  for i <- 1..301 do
    call(
      :"op_#{i}",
      [a: {:string, max: 64}, b: {:integer, min: 0, max: 100}, c: {:list, :string, max: 10}],
      from: :client,
      reply: [ok: [], error: [reason: :string]]
    )
  end
end

# Different pins: an atom, and a one-tuple of the atom's text.
defmodule Hermetic.Test.Shapes.PinAtom do
  use Hermetic.Contract, name: :pinned, pins: [unit: :cents]
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.PinTuple do
  use Hermetic.Contract, name: :pinned, pins: [unit: {"cents"}]
  cast(:x, [], from: :client)
end

# The same message, its options written in another order.
defmodule Hermetic.Test.Shapes.OrderA do
  use Hermetic.Contract, name: :order
  call(:q, [n: {:integer, min: 0, max: 9}], from: :client, reply: [ok: []])
  cast(:r, [], from: :client)
end

defmodule Hermetic.Test.Shapes.OrderB do
  use Hermetic.Contract, name: :order
  call(:q, [n: {:integer, max: 9, min: 0}], from: :client, reply: [ok: []])
  cast(:r, [], from: :client)
end

# The same shape under two module names, with and without name:.
defmodule Hermetic.Test.Shapes.SameA do
  use Hermetic.Contract
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.SameB do
  use Hermetic.Contract
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.NamedA do
  use Hermetic.Contract, name: "Shared.Name", pins: [limits: %{"a" => [1, 2.5, %{"b" => :c}]}]
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.NamedB do
  use Hermetic.Contract, name: "Shared.Name", pins: [limits: %{"a" => [1, 2.5, %{"b" => :c}]}]
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.NamedOtherPins do
  use Hermetic.Contract, name: "Shared.Name", pins: [limits: %{"a" => [1, 2.5, %{"b" => :d}]}]
  cast(:x, [], from: :client)
end

defmodule Hermetic.Test.Shapes.Empty do
  use Hermetic.Contract, name: :empty
end

defmodule Hermetic.Test.Shapes.EmptyHello do
  use Hermetic.Contract, name: :empty
  hello([id: {:optional, :string}], from: :client)
end

defmodule Hermetic.ShapesConcurrencyTest do
  @moduledoc """
  Stress for contract-shape negotiation: reconnects across shape changes,
  listeners serving mixed shapes, broadcast, races between calls and
  reconnects, odd contracts, and properties of `shared/2` and `diff/2`.

  Tests tagged `@tag :red` expose a bug and FAIL against 22845e0. Run
  only the green ones with `mix test --exclude red`.
  """
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Hermetic.Contract
  alias Hermetic.Test.Shapes

  alias Hermetic.Test.Shapes.{
    Base,
    Plus,
    Changed,
    ServerSide,
    HelloRequired,
    BaseServer,
    PlusServer,
    BaseClient,
    PlusClient,
    ChangedClient,
    ServerSideClient
  }

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp address, do: {:shapes, make_ref()}

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-shapes-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # A listener whose server peers tell this test what arrives.
  defp listen(opts) do
    test = self()

    defaults =
      [
        contract: Base,
        router: BaseServer,
        transport: :memory,
        authenticate: fn _ -> {:ok, make_ref(), %{test: test}} end
      ] ++ @fast_listener

    opts = Keyword.merge(defaults, opts)
    id = Keyword.get(opts, :id, make_ref())
    listener = start_supervised!({Hermetic.Listener, opts}, id: id)
    {listener, id}
  end

  defp dial(opts) do
    defaults = [contract: Base, router: BaseClient, transport: :memory, assigns: %{test: self()}]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  defp server_for(listener) do
    [{_, server}] = Hermetic.Test.Listening.peers(listener)
    server
  end

  # ---- reconnecting to a server whose contract changed ----

  describe "a server whose contract changes between connections" do
    test "shared is worked out again on each connection, never kept" do
      at = address()
      {_, l1} = listen(address: at, contract: Plus, router: PlusServer)
      client = dial(address: at, contract: Plus, router: PlusClient)
      assert eventually(fn -> up?(client) end)
      assert Hermetic.Test.Peers.info(client).shared == :all
      assert {:ok, :ok} = Hermetic.call(client, :ask2)

      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}
      :ok = stop_supervised(l1)
      assert_receive {:hermetic, ^client_ref, :down}, 2_000

      # The server comes back older: Base doesn't know :ask2 or :announce.
      {listener, l2} = listen(address: at, contract: Base, router: BaseServer)
      assert_receive {:hermetic, ^client_ref, :up}, 3_000
      assert Hermetic.Test.Peers.info(client).shared == [:ask, :data, :tell]
      assert Hermetic.Test.Peers.info(server_for(listener)).shared == [:ask, :data, :tell]
      assert {:error, :not_shared} = Hermetic.call(client, :ask2)
      assert {:ok, :ok} = Hermetic.call(client, :ask)

      # And back to the same shape: everything again.
      :ok = stop_supervised(l2)
      assert_receive {:hermetic, ^client_ref, :down}, 2_000
      {_, _} = listen(address: at, contract: Plus, router: PlusServer)
      assert_receive {:hermetic, ^client_ref, :up}, 3_000
      assert Hermetic.Test.Peers.info(client).shared == :all
      assert {:ok, :ok} = Hermetic.call(client, :ask2)
    end

    test "calls racing a reconnect to a narrower shape never reach a server that doesn't share them" do
      at = address()
      {_, l1} = listen(address: at, contract: Plus, router: PlusServer)
      client = dial(address: at, contract: Plus, router: PlusClient)
      assert eventually(fn -> up?(client) end)

      stop = :atomics.new(1, [])

      callers =
        for _ <- 1..20 do
          Task.async(fn ->
            Stream.repeatedly(fn ->
              if :atomics.get(stop, 1) == 1, do: :halt, else: Hermetic.call(client, :ask2, 2_000)
            end)
            |> Enum.take_while(&(&1 != :halt))
            |> Enum.frequencies()
          end)
        end

      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}
      Process.sleep(100)
      :ok = stop_supervised(l1)
      # The new server starts at once, perhaps before the client has seen
      # the old connection go.
      {_, _} = listen(address: at, contract: Base, router: BaseServer)
      assert_receive {:hermetic, ^client_ref, :down}, 2_000
      assert_receive {:hermetic, ^client_ref, :up}, 3_000
      Process.sleep(200)
      :atomics.put(stop, 1, 1)

      results =
        callers
        |> Enum.map(&Task.await(&1, 10_000))
        |> Enum.reduce(%{}, &Map.merge(&1, &2, fn _, a, b -> a + b end))

      # Answered on the old connection, cut off, or not shared on the new
      # one. Never :refused (sent where it wasn't shared), never a timeout.
      assert Map.keys(results) --
               [
                 {:ok, :ok},
                 {:error, :disconnected},
                 {:error, :interrupted},
                 {:error, :not_shared}
               ] ==
               []

      assert results[{:error, :not_shared}] > 0
      assert results[{:ok, :ok}] > 0
    end

    test "a call in flight when the connection drops is answered :interrupted, then the new shape applies" do
      at = address()
      {_, l1} = listen(address: at, contract: Plus, router: PlusServer)
      client = dial(address: at, contract: Plus, router: PlusClient)
      assert eventually(fn -> up?(client) end)

      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}
      task = Task.async(fn -> Hermetic.call(client, :ask2, 5_000) end)
      :ok = stop_supervised(l1)
      assert Task.await(task) in [{:ok, :ok}, {:error, :interrupted}]

      # The listener's server peers end just after it does: wait until the
      # client has seen its connection go before the new server starts.
      assert_receive {:hermetic, ^client_ref, :down}, 2_000
      {_, _} = listen(address: at, contract: Base, router: BaseServer)
      assert_receive {:hermetic, ^client_ref, :up}, 3_000
      assert {:error, :not_shared} = Hermetic.call(client, :ask2)
    end
  end

  # ---- one listener, many shapes ----

  describe "a listener serving peers of different shapes at once" do
    test "a hundred mixed clients at once: each shares what it should, broadcast reaches only those that share" do
      {listener, _} =
        listen(transport: :tcp, anyone: true, port: 0, contract: Plus, router: PlusServer)

      port = Hermetic.address(listener)
      before = length(Process.list())

      kinds = [{Base, BaseClient}, {Plus, PlusClient}, {Changed, ChangedClient}]

      # Dialing is asynchronous: all hundred handshakes run at once.
      clients =
        for i <- 1..100 do
          {contract, router} = Enum.at(kinds, rem(i, 3))

          {contract,
           dial(
             transport: :tcp,
             anyone: true,
             host: "127.0.0.1",
             port: port,
             contract: contract,
             router: router
           )}
        end

      assert eventually(fn -> Enum.all?(clients, fn {_, c} -> up?(c) end) end)
      assert eventually(fn -> length(Hermetic.peers(listener)) == 100 end)

      expected = %{
        Base => [:ask, :data, :tell],
        Plus => :all,
        Changed => [:data, :tell]
      }

      for {contract, c} <- clients do
        assert Hermetic.Test.Peers.info(c).shared == expected[contract]
      end

      # The server's side of each agrees with the client's.
      server_shared =
        listener
        |> Hermetic.peers()
        |> Enum.map(fn {_, s} -> Hermetic.Test.Peers.info(s).shared end)

      client_shared = Enum.map(clients, fn {_, c} -> Hermetic.Test.Peers.info(c).shared end)
      assert Enum.sort(server_shared) == Enum.sort(client_shared)

      # Every one shares :tell; only Plus shares :announce.
      assert {:ok, 100} = Hermetic.broadcast(listener, {:tell, "all"})
      plus = Enum.count(clients, fn {c, _} -> c == Plus end)
      assert {:ok, ^plus} = Hermetic.broadcast(listener, {:announce, "new"})

      for {contract, c} <- clients do
        assert_receive {:tell, ^c, "all"}, 2_000
        if contract == Plus, do: assert_receive({:announce, ^c, "new"}, 2_000)
      end

      refute_receive {:announce, _, _}, 200

      # Only Plus clients may call :ask2; Changed clients may not call :ask.
      for {contract, c} <- clients do
        case contract do
          Plus -> assert {:ok, :ok} = Hermetic.call(c, :ask2)
          Base -> assert {:ok, :ok} = Hermetic.call(c, :ask)
          Changed -> assert {:error, :not_shared} = Hermetic.call(c, :ask)
        end
      end

      # Nothing is left behind once they go.
      for {_, c} <- clients, do: GenServer.stop(c)
      assert eventually(fn -> Hermetic.peers(listener) == [] end)

      sup = Hermetic.Test.Listening.peer_sup(listener)
      assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end)
      assert eventually(fn -> length(Process.list()) <= before + 5 end)
    end

    test "a newer connection under the same id with another shape replaces the older, and takes its shape" do
      at = address()
      test = self()

      {listener, _} =
        listen(
          address: at,
          contract: Plus,
          router: PlusServer,
          authenticate: fn _ -> {:ok, "same-id", %{test: test}} end
        )

      old = dial(address: at, contract: Base, router: BaseClient)
      assert eventually(fn -> up?(old) end)
      old_ref = Hermetic.watch(old)
      assert_receive {:hermetic, ^old_ref, :up}

      new = dial(address: at, contract: Plus, router: PlusClient)
      assert eventually(fn -> up?(new) end)
      assert_receive {:hermetic, ^old_ref, :replaced}, 2_000

      assert eventually(fn ->
               match?([{"same-id", _}], Hermetic.peers(listener)) and
                 Hermetic.Test.Peers.info(server_for(listener)).shared == :all
             end)

      assert {:ok, 1} = Hermetic.broadcast(listener, {:announce, "to the new one"})
      assert_receive {:announce, ^new, "to the new one"}, 1_000
    end

    test "telemetry tells each connection's shared set" do
      at = address()
      handler = "shapes-#{inspect(make_ref())}"
      test = self()

      :telemetry.attach(
        handler,
        [:hermetic, :connection, :up],
        fn _, _, meta, _ -> send(test, {:up, meta.role, meta.shared}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {_, _} = listen(address: at, contract: Plus, router: PlusServer)
      _ = dial(address: at, contract: Changed, router: ChangedClient)
      assert_receive {:up, :client, [:data, :tell]}, 2_000
      assert_receive {:up, :server, [:data, :tell]}, 2_000
    end

    test "broadcast of a message no peer shares goes to none, and doesn't block or crash" do
      at = address()
      {listener, _} = listen(address: at, contract: Plus, router: PlusServer)
      for _ <- 1..5, do: dial(address: at, contract: Base, router: BaseClient)
      assert eventually(fn -> length(Hermetic.peers(listener)) == 5 end)
      assert eventually(fn -> Enum.all?(Hermetic.peers(listener), fn {_, s} -> up?(s) end) end)

      assert {:ok, 0} = Hermetic.broadcast(listener, {:announce, "nobody"})
      assert {:ok, 5} = Hermetic.broadcast(listener, {:tell, "everyone"})
      assert Process.alive?(listener)
    end
  end

  # ---- shapes of contract ----

  describe "contracts that share little" do
    test "a from: :either cast is shared and goes both ways between different shapes" do
      at = address()
      {listener, _} = listen(address: at, contract: Plus, router: PlusServer)
      client = dial(address: at, contract: Changed, router: ChangedClient)
      assert eventually(fn -> up?(client) end)
      server = server_for(listener)

      assert :ok = Hermetic.cast(client, {:data, "up"})
      assert_receive {:data, ^server, "up"}, 1_000
      assert :ok = Hermetic.cast(server, {:data, "down"})
      assert_receive {:data, ^client, "down"}, 1_000
    end

    test "the only shared message is the server's: the client can only listen" do
      at = address()
      {listener, _} = listen(address: at, contract: Base, router: BaseServer)
      client = dial(address: at, contract: ServerSide, router: ServerSideClient)
      assert eventually(fn -> up?(client) end)
      assert Hermetic.Test.Peers.info(client).shared == [:tell]

      assert {:error, :not_shared} = Hermetic.call(client, :ask)
      assert {:error, :not_shared} = Hermetic.cast(client, {:data, "x"})
      server = server_for(listener)
      assert {:error, :not_shared} = Hermetic.cast(server, {:data, "x"})
      assert :ok = Hermetic.cast(server, {:tell, "hi"})
      assert_receive {:tell, ^client, "hi"}, 1_000
    end

    test "over a Unix socket, with differing shapes" do
      path = Path.join(private_dir(), "s.sock")
      {_, _} = listen(transport: :local, path: path, contract: Plus, router: PlusServer)
      client = dial(transport: :local, path: path, contract: Base, router: BaseClient)
      assert eventually(fn -> up?(client) end)
      assert Hermetic.Test.Peers.info(client).shared == [:ask, :data, :tell]
      assert {:ok, :ok} = Hermetic.call(client, :ask)
    end

    test "with a secret, differing shapes still agree" do
      at = address()
      secret = :crypto.strong_rand_bytes(32)
      {_, _} = listen(address: at, contract: Plus, router: PlusServer, secret: secret)
      client = dial(address: at, contract: Changed, router: ChangedClient, secret: secret)
      assert eventually(fn -> up?(client) end)
      assert Hermetic.Test.Peers.info(client).shared == [:data, :tell]
    end

    test "two contracts with no messages: the same connects, a different hello is refused" do
      at = address()
      {_, _} = listen(address: at, contract: Shapes.Empty, router: nil)
      same = dial(address: at, contract: Shapes.Empty, router: nil)
      assert eventually(fn -> up?(same) end)
      assert Hermetic.Test.Peers.info(same).shared == :all

      other = dial(address: at, contract: Shapes.EmptyHello, router: nil)
      Process.sleep(300)
      refute up?(other)
    end

    test "the same shape under two module names is two contracts; name: makes it one" do
      refute Shapes.SameA.__hermetic__(:fingerprint) == Shapes.SameB.__hermetic__(:fingerprint)

      assert {:error, :wrong_contract} =
               Contract.shared(Shapes.SameA, Shapes.SameB.__hermetic__(:shape))

      assert Shapes.NamedA.__hermetic__(:fingerprint) == Shapes.NamedB.__hermetic__(:fingerprint)
      assert {:ok, _} = Contract.shared(Shapes.NamedA, Shapes.NamedB.__hermetic__(:shape))

      assert {:error, :contract_mismatch} =
               Contract.shared(Shapes.NamedA, Shapes.NamedOtherPins.__hermetic__(:shape))

      at = address()
      {_, _} = listen(address: at, contract: Shapes.NamedA, router: nil)
      c = dial(address: at, contract: Shapes.NamedB, router: nil)
      assert eventually(fn -> up?(c) end)
      assert Hermetic.Test.Peers.info(c).shared == :all
    end

    test "nested pins that differ refuse the connection" do
      at = address()
      {_, _} = listen(address: at, contract: Shapes.NamedA, router: nil)
      c = dial(address: at, contract: Shapes.NamedOtherPins, router: nil)
      Process.sleep(300)
      refute up?(c)
    end
  end

  # ---- properties ----

  # A message definition, as a shape holds it, from a small pool so two
  # contracts often agree on some.
  defp definition do
    StreamData.member_of([
      %{kind: {"cast"}, from: {"client"}, fields: [], replies: nil},
      %{kind: {"cast"}, from: {"server"}, fields: [], replies: nil},
      %{kind: {"cast"}, from: {"either"}, fields: [{{"t"}, {{"string"}, []}}], replies: nil},
      %{kind: {"call"}, from: {"client"}, fields: [], replies: %{{"ok"} => []}},
      %{kind: {"call"}, from: {"client"}, fields: [], replies: %{{"ok"} => [], {"no"} => []}}
    ])
  end

  # Shapes over names that are existing atoms, as compiled contracts give.
  defp shape do
    names = ~w(ask tell data announce ask2)

    gen all(
          keep <- StreamData.list_of(StreamData.boolean(), length: length(names)),
          picked = for({n, true} <- Enum.zip(names, keep), do: n),
          defs <- StreamData.list_of(definition(), length: length(picked)),
          pins <- StreamData.member_of([[], [{{"unit"}, {"cents"}}]])
        ) do
      %{
        "name" => "prop",
        "pins" => pins,
        "hello" => %{{"client"} => nil, {"server"} => nil},
        "messages" => Map.new(Enum.zip(picked, defs))
      }
    end
  end

  # `shared/2` takes a module for its first side; one that gives a shape.
  defp as_module(shape) do
    mod = :"Elixir.Hermetic.Test.Shapes.Prop#{System.unique_integer([:positive])}"

    Module.create(
      mod,
      quote do
        def __hermetic__(:shape), do: unquote(Macro.escape(shape))
      end,
      Macro.Env.location(__ENV__)
    )

    mod
  end

  property "shared/2 is symmetric, and agrees with diff/2" do
    check all(a <- shape(), b <- shape(), max_runs: 200) do
      ab = Contract.shared(as_module(a), b)
      ba = Contract.shared(as_module(b), a)
      assert ab == ba

      diff = Contract.diff(a, b)
      rdiff = Contract.diff(b, a)
      assert diff.shared == rdiff.shared
      assert diff.only_left == rdiff.only_right
      assert Enum.sort(diff.changed) == Enum.sort(rdiff.changed)

      case ab do
        {:ok, set} ->
          assert diff.same?
          assert Enum.sort(Enum.map(set, &Atom.to_string/1)) == diff.shared

        {:error, :contract_mismatch} ->
          assert not diff.same? or diff.shared == []
      end
    end
  end

  property "a contract shares everything with itself, and fingerprints are its shape's" do
    check all(a <- shape(), max_runs: 100) do
      if map_size(a["messages"]) > 0 do
        {:ok, set} = Contract.shared(as_module(a), a)
        assert MapSet.size(set) == map_size(a["messages"])
      end

      assert Contract.fingerprint(a) == Contract.fingerprint(Map.new(a))
    end
  end

  # ======================================================================
  # RED: each test below fails against 22845e0 and shows a bug.
  # ======================================================================

  describe "once red, now fixed" do
    # RED. A grown contract whose shape is over max_hello (64 KB) can never
    # reach a peer with a different fingerprint. The shape travels in the
    # client's proof and the server's :ready, both read while frames are
    # still capped at max_hello, so the frame is refused as too big. Two
    # peers of the SAME 300-message contract connect (no shape is sent);
    # add ONE message to either side and the client is refused forever,
    # retrying with backoff, with only a debug log. The usual deployment of
    # "add a message" breaks the whole fleet for any big contract.
    test "a large contract grown by one message still connects" do
      # Fixed: a shape is a digest per message, so this fits in max_hello.
      size = byte_size(:erlang.term_to_binary({%{}, Shapes.BigPlus.__hermetic__(:shape)}))
      assert size < 48_000

      at = address()
      {_, _} = listen(address: at, contract: Shapes.Big, router: nil)

      same = dial(address: at, contract: Shapes.Big, router: nil)
      assert eventually(fn -> up?(same) end)

      grown = dial(address: at, contract: Shapes.BigPlus, router: nil)
      assert eventually(fn -> up?(grown) end), "a one-message change never connects"
    end

    # Not red: shows the cause of the one above. With max_hello raised on
    # both sides, the same two contracts connect.
    test "the large contract connects once max_hello is raised (the cause of the red above)" do
      at = address()
      {_, _} = listen(address: at, contract: Shapes.Big, router: nil, max_hello_bytes: 1_000_000)

      grown =
        dial(address: at, contract: Shapes.BigPlus, router: nil, max_hello_bytes: 1_000_000)

      assert eventually(fn -> up?(grown) end)
      assert length(Hermetic.Test.Peers.info(grown).shared) == 300
    end

    # RED. Contract.diff/2 ignores the hello, so the check docs/evolving.md
    # recommends ("Holding yourself to it": same?, changed == [],
    # only_left == []) passes for a change that refuses every old peer.
    # Here the new contract requires a client hello field; diff says
    # nothing changed; old clients are refused :bad_hello on every dial.
    test "diff/2 tells of a hello change that refuses old peers" do
      diff = Contract.diff(Base, HelloRequired)

      at = address()
      {_, _} = listen(address: at, contract: HelloRequired, router: nil)
      old = dial(address: at, contract: Base, router: BaseClient)
      connects = eventually(fn -> up?(old) end, 25)
      refute connects, "precondition: the old client is refused"

      # What evolving.md's guard test checks. It must not pass here.
      refute diff.same? and diff.changed == [] and diff.only_left == [] and
               diff.only_right == [],
             "diff/2 says nothing changed, but every old client is refused: #{inspect(diff)}"
    end

    # RED. Shapes write an atom as a one-tuple of its text ({"cents"}), and
    # pins may hold tuples, so the pin :cents and the pin {"cents"} are the
    # same shape and fingerprint. S8: different pins refuse each other;
    # these two are taken as one contract and share everything.
    test "different pins are different contracts" do
      refute Shapes.PinAtom.__hermetic__(:fingerprint) ==
               Shapes.PinTuple.__hermetic__(:fingerprint)

      assert {:error, :contract_mismatch} =
               Contract.shared(Shapes.PinAtom, Shapes.PinTuple.__hermetic__(:shape))
    end

    # RED (low). A type's options are kept in the order written, so the
    # same field written {:integer, min: 0, max: 9} on one side and
    # {:integer, max: 9, min: 0} on the other is "changed": the message is
    # silently not shared, and calls to it are :not_shared, after what
    # reads as a no-op edit.
    test "options written in another order are the same message" do
      assert {:ok, shared} = Contract.shared(Shapes.OrderA, Shapes.OrderB.__hermetic__(:shape))
      assert :q in shared
    end

    # RED (low). Before any connection, and after one ends, info/1 says
    # shared: :all: "everything is shared" with nobody. After a drop it
    # keeps the last connection's set while down, until the next one is
    # up. Code that reads info(peer).shared to pick a message (the
    # fallback docs/evolving.md describes) acts on a stale or optimistic
    # answer.
    test "info/1 doesn't claim a shared set while down" do
      # Never connected.
      lonely = dial(address: address(), contract: Base, router: BaseClient)
      {:ok, never} = Hermetic.info(lonely)
      assert never.status == :down

      # Connected to a narrower server, which then went away.
      at = address()
      {_, l} = listen(address: at, contract: Base, router: BaseServer)
      client = dial(address: at, contract: Plus, router: PlusClient)
      assert eventually(fn -> up?(client) end)
      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :up}
      :ok = stop_supervised(l)
      assert_receive {:hermetic, ^client_ref, :down}, 2_000
      {:ok, dropped} = Hermetic.info(client)
      assert dropped.status == :down

      assert {never.shared, dropped.shared} == {nil, nil},
             "while down, shared: #{inspect(never.shared)} (never connected) and " <>
               "#{inspect(dropped.shared)} (after a drop)"
    end

    # RED (low; the check was never there, but contract: is now one
    # module, so it could be). A router compiled for another contract is
    # accepted. Here a Plus server is given Base's router: :ask2 is
    # shared and passes the contract, then has no route and the call
    # fails :raised.
    test "a router compiled for another contract is refused at start" do
      opts = [contract: Plus, router: PlusClient, transport: :memory, address: address()]
      assert {:ok, ok} = GenServer.start(Hermetic.Peer, opts)
      GenServer.stop(ok)

      result = GenServer.start(Hermetic.Peer, Keyword.put(opts, :router, BaseClient))
      with {:ok, pid} <- result, do: GenServer.stop(pid)

      assert {:error, {%ArgumentError{}, _}} = result,
             "a Base router was accepted for a Plus peer"
    end
  end
end
