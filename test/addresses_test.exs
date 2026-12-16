defmodule Hermetic.AddressesTest do
  @moduledoc """
  The listener's limit on peers from one address
  (`max_peers_per_address:`), as data: direct cases, and a property over
  random runs.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Listener.Addresses

  # Pids that need no process: they are only kept and compared.
  defp pid(n), do: :erlang.list_to_pid(~c"<0.#{100_000 + n}.0>")

  @home {10, 0, 0, 1}
  @away {10, 0, 0, 2}

  test "an address is let in until it has `limit` peers; another address is not held up" do
    a = Addresses.new(2) |> Addresses.admitted(pid(1), @home) |> Addresses.admitted(pid(2), @home)
    assert Addresses.admit(a, @home) == {:error, :too_many_from_address}
    assert Addresses.admit(a, @away) == :ok
    # Not even by asking: one past the limit is never counted.
    assert Addresses.admitted(a, pid(3), @home) == a
  end

  test "a peer that goes makes room, and the address is forgotten with its last peer" do
    a = Addresses.new(1) |> Addresses.admitted(pid(1), @home)
    assert Addresses.gone(a, pid(9)) == a
    assert Addresses.gone(a, pid(1)) == Addresses.new(1)
  end

  test "a peer is counted once, and a link with no address is never counted" do
    a = Addresses.new(5) |> Addresses.admitted(pid(1), @home) |> Addresses.admitted(pid(1), @home)
    assert Addresses.count(a, @home) == 1
    assert Addresses.admit(Addresses.new(1), nil) == :ok
    assert Addresses.admitted(Addresses.new(1), pid(1), nil) == Addresses.new(1)
  end

  property "no address ever has more than `limit`, and the counts are the peers' own" do
    check all(
            limit <- integer(1..3),
            steps <-
              list_of(
                one_of([
                  tuple({constant(:come), integer(1..8), member_of([@home, @away, nil])}),
                  tuple({constant(:go), integer(1..8)})
                ]),
                max_length: 60
              )
          ) do
      final =
        Enum.reduce(steps, Addresses.new(limit), fn
          {:come, n, address}, a ->
            if Addresses.admit(a, address) == :ok,
              do: Addresses.admitted(a, pid(n), address),
              else: a

          {:go, n}, a ->
            Addresses.gone(a, pid(n))
        end)

      assert Enum.all?(final.counts, fn {_address, n} -> n in 1..limit end)
      assert final.counts == Enum.frequencies(Map.values(final.peers))
    end
  end
end
