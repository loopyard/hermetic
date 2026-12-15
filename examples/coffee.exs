# A coffee shop and its headquarters, in one script.
#
#     elixir examples/coffee.exs
#
# The shop's back-office computer charges gift cards at headquarters,
# which keeps the balances. Headquarters changes a price, and every shop
# hears at once. Then headquarters restarts, and the shop carries on.
# Each side is plain Elixir; Hermetic is the only thing between them.

Mix.install([{:hermetic, path: Path.expand("..", __DIR__)}])

defmodule Coffee.Protocol do
  # Both sides hold this, unchanged. In real life it lives in a package
  # both depend on, so there is only ever one copy.
  use Hermetic.Contract

  # Which shop is calling. Checked before headquarters looks at it.
  hello [shop: {:string, max: 32}], from: :client

  call :charge, [card: {:string, max: 19}, cents: {:integer, min: 1, max: 50_000}],
    from: :client,
    reply: [
      approved: [balance: :integer],
      declined: [reason: {:one_of, [:no_such_card, :not_enough]}]
    ]

  cast :price, [item: {:string, max: 32}, cents: {:integer, min: 0, max: 10_000}],
    from: :server
end

defmodule Coffee.GiftCards do
  use Agent

  def start_link(_),
    do: Agent.start_link(fn -> %{"6012 0000 0000 0042" => 2_000} end, name: __MODULE__)

  # Answers a call. `peer` because the route says `peer: true`.
  def charge(card, cents, peer) do
    IO.puts("  headquarters: #{peer.id} charges #{money(cents)} to #{card}")

    Agent.get_and_update(__MODULE__, fn cards ->
      case cards[card] do
        nil -> {{:declined, :no_such_card}, cards}
        balance when balance < cents -> {{:declined, :not_enough}, cards}
        balance -> {{:approved, balance - cents}, %{cards | card => balance - cents}}
      end
    end)
  end

  def money(cents) do
    "$#{div(cents, 100)}.#{cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end
end

defmodule Coffee.Headquarters do
  use Hermetic.Router, contract: Coffee.Protocol, role: :server
  call :charge, Coffee.GiftCards, :charge, peer: true
end

defmodule Coffee.Menu do
  # Answers a cast from headquarters. The shop's own assigns say whom to tell.
  def price(item, cents, peer), do: send(peer.assigns.till, {:price, item, cents})
end

defmodule Coffee.Shop do
  use Hermetic.Router, contract: Coffee.Protocol, role: :client
  cast :price, Coffee.Menu, :price, peer: true
end

# Where the secret comes from. Each side names where to read it; it is
# read in the connection's own process, so it never sits in a child spec.
System.put_env("COFFEE_SECRET", Base.encode64(:crypto.strong_rand_bytes(32)))

# Headquarters' supervision tree: the gift cards, and the listener.
{:ok, headquarters} =
  Supervisor.start_link(
    [
      Coffee.GiftCards,
      {Hermetic.Listener,
       name: Coffee.Shops,
       contract: Coffee.Protocol,
       router: Coffee.Headquarters,
       port: 4100,
       ip: "127.0.0.1",
       secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
       authenticate: fn hello -> {:ok, hello.shop} end}
    ],
    strategy: :one_for_one
  )

# The shop's: one client, under the name its code calls.
{:ok, _shop} =
  Supervisor.start_link(
    [
      {Hermetic.Client,
       name: Coffee.HQ,
       contract: Coffee.Protocol,
       router: Coffee.Shop,
       host: "127.0.0.1",
       port: 4100,
       secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
       hello: %{shop: "Main Street"},
       assigns: %{till: self()}}
    ],
    strategy: :one_for_one
  )

# Watched by name: told when it is up or down, and still told if the
# shop's supervisor ever starts the client again.
hq = Hermetic.watch(Coffee.HQ)
receive do: ({:hermetic, ^hq, :up} -> IO.puts("shop: connected to headquarters"))

card = "6012 0000 0000 0042"
IO.puts("shop: a latte, $4.50: #{inspect(Hermetic.call(Coffee.HQ, {:charge, card, 450}))}")
IO.puts("shop: a bag of beans, $18: #{inspect(Hermetic.call(Coffee.HQ, {:charge, card, 1_800}))}")
IO.puts("shop: a card nobody issued: #{inspect(Hermetic.call(Coffee.HQ, {:charge, "1234", 450}))}")

IO.puts("headquarters: lattes are $5.25 from now on")
{:ok, 1} = Hermetic.broadcast(Coffee.Shops, {:price, "latte", 525})

receive do
  {:price, item, cents} ->
    IO.puts("shop: told #{item} is now #{Coffee.GiftCards.money(cents)}, at once")
end

IO.puts("headquarters: restarting")
:ok = Supervisor.terminate_child(headquarters, Hermetic.Listener)
receive do: ({:hermetic, ^hq, :down} -> IO.puts("shop: headquarters is gone"))
IO.puts("shop: a charge meanwhile: #{inspect(Hermetic.call(Coffee.HQ, {:charge, card, 525}))} (take cash)")

{:ok, _} = Supervisor.restart_child(headquarters, Hermetic.Listener)
receive do: ({:hermetic, ^hq, :up} -> IO.puts("shop: headquarters is back, by itself"))
IO.puts("shop: a latte, $5.25: #{inspect(Hermetic.call(Coffee.HQ, {:charge, card, 525}))}")
