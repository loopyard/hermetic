defmodule Hermetic.ListenerRestartTest do
  @moduledoc """
  A listener killed outright, or stopped, can be started again at its
  address at once, every time: what is left of the old one is waited for,
  not mistaken for someone else holding the address.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.Whole.Contract

  @tag timeout: 120_000
  test "killed or stopped and started again at once, a thousand times over" do
    Process.flag(:trap_exit, true)
    at = {:listener_restart, make_ref()}

    listen = fn ->
      Hermetic.listen(
        transport: :memory,
        address: at,
        anyone: true,
        contract: Contract,
        authenticate: fn hello -> {:ok, hello.id, %{}} end
      )
    end

    {:ok, first} = listen.()

    # A client that keeps dialing, so the old listener has dials queued.
    {:ok, client} =
      Hermetic.connect(
        transport: :memory,
        address: at,
        anyone: true,
        contract: Contract,
        hello: %{id: "a"},
        backoff_ms: {5, 20}
      )

    last =
      Enum.reduce(1..1_000, first, fn i, listener ->
        if rem(i, 3) == 0 do
          :ok = Hermetic.stop(listener)
        else
          ref = Process.monitor(listener)
          Process.exit(listener, :kill)
          assert_receive {:DOWN, ^ref, :process, _, _}, 30_000
        end

        assert {:ok, next} = listen.(), "at restart #{i}"
        next
      end)

    Hermetic.stop(client)
    Hermetic.stop(last)
  end

  test "an address a live listener holds is still refused at once" do
    Process.flag(:trap_exit, true)
    at = {:listener_restart, make_ref()}
    opts = [transport: :memory, address: at, anyone: true, contract: Contract]
    {:ok, listener} = Hermetic.listen(opts)

    {took, result} = :timer.tc(fn -> Hermetic.listen(opts) end)
    assert {:error, _} = result
    assert took < 1_000_000
    Hermetic.stop(listener)
  end
end
