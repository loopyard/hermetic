defmodule Hermetic.NotDistributionTest do
  @moduledoc """
  Hermetic is not distributed Erlang and never starts it: two peers
  talk, and neither BEAM becomes a node or learns of another. Nothing
  that stands for a process (a pid, a reference, a function, a port) can
  be sent, so nothing of one side's processes reaches the other. No
  module calls `:global` or anything else of distributed Erlang's.
  """
  # Reads node-wide state (Node.alive?/0, :net_kernel) that a test running
  # beside it would share.
  use ExUnit.Case, async: false

  import Hermetic.Test.Helpers

  alias Hermetic.Test.Greeter

  @secret "not-distribution-0123456789-abcdefghijklmnopqrstuvwxyz"

  # Given to a client as {module, function, arguments}.
  def secret, do: @secret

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

    wait_up(peer, 2_000)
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

  describe ":global, which is distributed Erlang's" do
    test "is called by no module of Hermetic's" do
      {:ok, modules} = :application.get_key(:hermetic, :modules)
      lib = Path.expand("../lib", __DIR__) <> "/"

      calls =
        for module <- modules,
            String.starts_with?(List.to_string(module.module_info(:compile)[:source]), lib),
            {^module, beam, _file} = :code.get_object_code(module),
            {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports]),
            {m, f, a} <- imports,
            m in [:global, :global_group, :net_kernel, :erpc, :rpc],
            do: {module, {m, f, a}}

      assert calls == []
    end

    test "holds nothing after listeners and clients on every link have run" do
      dir = private_dir()

      for where <- [
            [transport: :local, path: Path.join(dir, "s.sock")],
            [transport: :memory, address: {__MODULE__, make_ref()}],
            [transport: :tcp, port: 0]
          ] do
        {:ok, listener} =
          Hermetic.listen(
            [secret: fn -> @secret end] ++
              where ++
              [
                protocol: "greeting",
                handler: Greeter,
                hello: %{site: "here"},
                authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
              ]
          )

        where =
          if where[:transport] == :tcp,
            do: [transport: :tcp, host: "127.0.0.1", port: Hermetic.address(listener)],
            else: where

        {:ok, client} =
          Hermetic.connect(
            [protocol: "greeting", hello: %{id: "shop"}, secret: {__MODULE__, :secret, []}] ++
              where
          )

        wait_up(client, 3_000)
        Hermetic.stop(client)
        Hermetic.stop(listener)
      end

      assert :global.registered_names() == []
      assert Node.list() == []
      refute Node.alive?()
    end
  end
end
