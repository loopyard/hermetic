defmodule Hermetic.NotDistributionTest do
  @moduledoc """
  Hermetic is not distributed Erlang and never starts it: two peers
  talk, and neither BEAM becomes a node or learns of another.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.{Greeting, GreetingRouter}

  test "peers talk without either side becoming a node, or connecting to one" do
    refute Node.alive?()
    assert Node.list() == []

    {:ok, listener} =
      Hermetic.listen(
        contract: Greeting,
        router: GreetingRouter,
        transport: :tcp,
        anyone: true,
        port: 0,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      )

    {:ok, peer} =
      Hermetic.connect(
        contract: Greeting,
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

  test "nothing of the other side's processes crosses: a pid is no field, and no reply" do
    for term <- [self(), make_ref(), fn -> :ok end, {:erpc, :call, [node(), System, :halt, []]}] do
      refute Hermetic.Codec.valid?({:plain, []}, term)
      refute Hermetic.Codec.valid?({:binary, []}, term)
      refute Hermetic.Codec.valid?({:list, {:integer, []}, []}, [term])
    end
  end
end
