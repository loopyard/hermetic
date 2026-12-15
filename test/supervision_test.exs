defmodule Hermetic.SupervisionTest do
  @moduledoc """
  Supervision is the front door: `{Hermetic.Listener, opts}` and
  `{Hermetic.Client, opts}` in an application's children, each found by
  its `name:`, an atom or `{:via, ...}`.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeting, GreetingRouter}

  @secret String.duplicate("s", 32)

  defp eventually(fun, tries \\ 300) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp listener(opts),
    do:
      opts ++
        [
          contract: Greeting,
          router: GreetingRouter,
          transport: :memory,
          secret: {__MODULE__, :secret, []},
          hello: %{site: "hq"},
          authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
        ]

  defp client(opts),
    do:
      opts ++
        [
          contract: Greeting,
          transport: :memory,
          secret: {__MODULE__, :secret, []},
          hello: %{id: "shop"}
        ]

  def secret, do: @secret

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
             {Hermetic.Listener, listener(name: listener_name, address: at)},
             {Hermetic.Client, client(name: client_name, address: at)}
           ],
           [strategy: :rest_for_one]
         ]}
    })
  end

  test "both ends start under a supervisor, each found by an atom name" do
    sup = tree(:supervision_hq, :supervision_shop)

    assert [{Hermetic.Client, client, :worker, _}, {Hermetic.Listener, listener, :supervisor, _}] =
             Supervisor.which_children(sup)

    assert Process.whereis(:supervision_hq) == listener
    assert Process.whereis(:supervision_shop) == client
    assert eventually(fn -> Hermetic.Test.Peers.info(:supervision_shop).status == :up end)
    assert {:ok, {:you, "shop", :paid}} = Hermetic.call(:supervision_shop, :me)
    assert eventually(fn -> match?([{"shop", _}], Hermetic.peers(:supervision_hq)) end)
  end

  test "and by {:via, Registry, ...}" do
    registry = :"supervision_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: registry})
    hq = {:via, Registry, {registry, :hq}}
    shop = {:via, Registry, {registry, :shop}}
    _sup = tree(hq, shop)

    assert [{listener, _}] = Registry.lookup(registry, :hq)
    assert [{client, _}] = Registry.lookup(registry, :shop)
    assert eventually(fn -> Hermetic.Test.Peers.info(shop).status == :up end)
    assert {:ok, {:you, "shop", :paid}} = Hermetic.call(shop, :me)
    assert Hermetic.address(hq) == Hermetic.address(listener)
    assert eventually(fn -> match?([{"shop", _}], Hermetic.peers(hq)) end)
    assert :ok = Hermetic.sync(shop)
    assert Hermetic.Test.Peers.info(client).status == :up
  end

  test "a client killed is started again by its supervisor, and connects again" do
    sup = tree(:supervision_hq2, :supervision_shop2)
    assert eventually(fn -> Hermetic.Test.Peers.info(:supervision_shop2).status == :up end)
    first = Process.whereis(:supervision_shop2)
    Process.exit(first, :kill)

    assert eventually(fn ->
             pid = Process.whereis(:supervision_shop2)
             is_pid(pid) and pid != first and Hermetic.Test.Peers.info(pid).status == :up
           end)

    assert Process.alive?(sup)
  end

  test "the child specs: ids, restart, and a bad option refused as the spec is built" do
    spec = Hermetic.Client.child_spec(client(address: :x))

    assert %{id: Hermetic.Client, restart: :transient, start: {Hermetic.Client, :start_link, [_]}} =
             spec

    assert Hermetic.Client.child_spec(client(address: :x, id: :mine)).id == :mine

    spec = Hermetic.Listener.child_spec(listener(address: :x))
    assert %{id: Hermetic.Listener, type: :supervisor} = spec

    assert_raise ArgumentError, ~r/secert:.*secret:/, fn ->
      Supervisor.child_spec({Hermetic.Client, client(address: :x, secert: @secret)}, [])
    end

    assert_raise ArgumentError, ~r/backoff_ms: is not an option of a listener/, fn ->
      Supervisor.child_spec({Hermetic.Listener, listener(address: :x, backoff_ms: {1, 2})}, [])
    end
  end
end
