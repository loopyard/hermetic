defmodule Hermetic.MemoryTest do
  @moduledoc """
  Two peers in one BEAM, over a socket made of processes. Nothing keeps
  them apart but trust in the BEAM they share; everything above the
  socket (handshake, codec, contract, router) runs as it would on a
  network, so this is also how the layers above are tested without one.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Transport
  alias Hermetic.Test.{Greeting, GreetingRouter}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @secret :crypto.strong_rand_bytes(32)

  defp address, do: {:test, make_ref()}

  defp listen(opts) do
    defaults = [
      transport: :memory,
      contract: Greeting,
      router: GreetingRouter,
      hello: %{site: "here"},
      authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
    ]

    start_supervised({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
      id: make_ref()
    )
  end

  defp dial(opts) do
    defaults = [transport: :memory, contract: Greeting, hello: %{id: "runner"}]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  describe "peers in one BEAM" do
    test "talk through the whole stack, and say what carries them" do
      at = address()
      {:ok, listener} = listen(address: at)
      assert Hermetic.address(listener) == at

      peer = dial(address: at)
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)

      assert {:ok, %{link: :memory, role: :client}} = Hermetic.info(peer)
      [{"runner", server}] = Hermetic.Test.Listening.peers(listener)
      assert {:ok, %{link: :memory, role: :server, id: "runner"}} = Hermetic.info(server)
    end

    test "still prove a secret when there is one" do
      at = address()
      {:ok, _} = listen(address: at, secret: @secret)
      right = dial(address: at, secret: @secret)
      wrong = dial(address: at, secret: :crypto.strong_rand_bytes(32))
      assert eventually(fn -> Hermetic.Test.Peers.info(right).status == :up end)
      refute Hermetic.Test.Peers.info(wrong).status == :up
    end

    test "notice the other side going, and come back" do
      at = address()
      {:ok, listener} = listen(address: at)
      peer = dial(address: at)
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}

      [{_, server}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(server, :kill)
      assert_receive {:hermetic, ^peer_ref, :down}, 1_000
      assert_receive {:hermetic, ^peer_ref, :up}, 1_000
    end

    test "dialing an address nobody listens at stays down" do
      peer = dial(address: address())
      Process.sleep(100)
      assert Hermetic.Test.Peers.info(peer).status == :down
    end

    test "are not held to the plaintext rule: nothing leaves the BEAM" do
      assert :ok = Transport.private!(:memory, nil, [], :client)
      assert :ok = Transport.private!(:memory, nil, [], :server)
    end
  end

  describe "the socket" do
    setup do
      at = address()
      {:ok, l} = Transport.listen(:memory, 0, address: at, max_frame_bytes: 100)
      me = self()

      spawn_link(fn ->
        {:ok, s} = Transport.accept(l, 1_000)
        :ok = Transport.give(s, me)
        send(me, {:accepted, s})
      end)

      {:ok, c} = Transport.connect(:memory, nil, nil, [address: at, max_frame_bytes: 100], 1_000)
      assert_receive {:accepted, s}
      %{listen: l, client: c, server: s, at: at}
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
      owner = spawn(fn -> Process.sleep(:infinity) end)
      :ok = Transport.give(s, owner)
      Process.exit(owner, :kill)
      assert eventually(fn -> not Process.alive?(s.socket) end)
      assert {:error, :closed} = Transport.recv(c, 1_000)
    end

    test "only its owner may give it away", %{server: s} do
      task = Task.async(fn -> Transport.give(s, self()) end)
      assert {:error, :not_owner} = Task.await(task)
    end

    test "an address is taken once; a closed listener frees it", %{listen: l, at: at} do
      assert {:error, :eaddrinuse} = Transport.listen(:memory, 0, address: at)
      Transport.close(l)
      assert eventually(fn -> match?({:ok, _}, Transport.listen(:memory, 0, address: at)) end)
    end
  end
end
