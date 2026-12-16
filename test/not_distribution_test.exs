defmodule Hermetic.NotDistributionTest do
  @moduledoc """
  Hermetic is not distributed Erlang and never starts it: two peers
  talk, and neither BEAM becomes a node or learns of another.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.Greeter

  test "peers talk without either side becoming a node, or connecting to one" do
    refute Node.alive?()
    assert Node.list() == []

    {:ok, listener} =
      Hermetic.listen(
        protocol: "greeting",
        handler: Greeter,
        transport: :tcp,
        anyone: true,
        port: 0,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      )

    {:ok, peer} =
      Hermetic.connect(
        protocol: "greeting",
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: Hermetic.address(listener),
        hello: %{id: "runner"}
      )

    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}, 2_000
    assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)

    # Still no node: no name, no cookie in use, no EPMD asked, no one known.
    refute Node.alive?()
    assert node() == :nonode@nohost
    assert Node.list() == []
    assert Process.whereis(:net_kernel) == nil

    # What the caller holds is a process here, standing for the connection.
    assert node(peer) == node()
  end

  test "nothing of the other side's processes crosses: a pid is no message, and no reply" do
    for term <- [self(), make_ref(), fn -> :ok end, hd(Port.list())] do
      assert Hermetic.Codec.message(term) == {:error, :not_plain}
      assert Hermetic.Codec.message({:charge, term}) == {:error, :not_plain}
      assert Hermetic.Codec.message(%{held: [term]}) == {:error, :not_plain}
    end

    # A tuple that names a function is only a tuple: nothing here runs it.
    assert {:ok, :erpc} = Hermetic.Codec.message({:erpc, :call, [node(), System, :halt, []]})
  end
end
