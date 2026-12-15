defmodule Hermetic.ListenerTreeTest do
  @moduledoc """
  A listener is an ordinary supervisor (#36): its acceptor and its peers'
  supervisor are started again when they crash, and who is connected is
  read from a `Registry`, not asked of any of its processes.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeting, GreetingRouter, Listening}

  @moduletag :capture_log

  defp listen do
    authenticate = fn hello -> {:ok, hello.id, %{tier: :paid}} end

    start_supervised!(
      {Hermetic.Listener,
       transport: :memory,
       address: {:tree, make_ref()},
       contract: Greeting,
       router: GreetingRouter,
       hello: %{site: "here"},
       authenticate: authenticate},
      id: make_ref()
    )
  end

  defp dial(l, id) do
    c =
      start_supervised!(
        {Hermetic.Peer,
         transport: :memory,
         address: Hermetic.address(l),
         contract: Greeting,
         hello: %{id: id},
         backoff_ms: {5, 20}},
        id: make_ref()
      )

    ref = Hermetic.watch(c)
    assert_receive {:hermetic, ^ref, :up}, 5_000
    {c, ref}
  end

  test "peers, whereis and address answer while the registrar is too busy to" do
    l = listen()
    at = Hermetic.address(l)
    dial(l, "a")
    [{"a", server}] = Listening.peers(l)

    registrar = Listening.registrar(l)
    :ok = :sys.suspend(registrar)

    assert Hermetic.address(l) == at
    assert Hermetic.peers(l) == [{"a", server}]
    assert Hermetic.whereis(l, "a") == server
    assert Hermetic.whereis(l, "b") == nil

    :ok = :sys.resume(registrar)
  end

  test "a peer can be named {:via, Hermetic.Listener, {listener, id}}" do
    l = listen()
    dial(l, "a")
    [{"a", server}] = Listening.peers(l)

    assert GenServer.whereis({:via, Hermetic.Listener, {l, "a"}}) == server
    assert GenServer.whereis({:via, Hermetic.Listener, {l, "b"}}) == nil
    assert {:ok, %{status: :up}} = Hermetic.info({:via, Hermetic.Listener, {l, "a"}})
  end

  test "a crashed acceptor is started again, and the listener goes on" do
    l = listen()
    dial(l, "a")
    acceptor = Listening.acceptor(l)
    ref = Process.monitor(acceptor)
    Process.exit(acceptor, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    dial(l, "b")
    assert Process.alive?(l)
    assert Listening.acceptor(l) not in [nil, acceptor]
    assert [{"a", _}, {"b", _}] = Enum.sort(Listening.peers(l, 2))
  end

  test "a crashed peers' supervisor is started again, and its peers forgotten" do
    l = listen()
    {_c, ref} = dial(l, "a")
    [{"a", server}] = Listening.peers(l)
    peers = Listening.peer_sup(l)

    Process.exit(peers, :kill)
    assert_receive {:hermetic, ^ref, :down}, 5_000

    # The client dials again, and is taken by the new one.
    assert_receive {:hermetic, ^ref, :up}, 5_000
    assert until(fn -> match?([{"a", p}] when p != server, Hermetic.peers(l)) end)
    assert Listening.peer_sup(l) not in [nil, peers]
    assert Process.alive?(l)
  end

  defp until(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && until(fun, tries - 1)
    end
  end

  test "once a listener has stopped, it says it is not running" do
    l = listen()
    dial(l, "a")
    [{"a", _}] = Listening.peers(l)
    :ok = Hermetic.stop(l)

    assert Hermetic.address(l) == nil
    assert Hermetic.peers(l) == []
    assert Hermetic.whereis(l, "a") == nil
    assert Hermetic.broadcast(l, :anything) == {:error, :disconnected}
  end
end
