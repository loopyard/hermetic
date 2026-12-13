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
  use Hermetic.Contract, name: :coffee, version: 1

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

secret = :crypto.strong_rand_bytes(32)

open = fn ->
  {:ok, headquarters} =
    Hermetic.listen(
      contracts: [Coffee.Protocol],
      router: Coffee.Headquarters,
      port: 4100,
      ip: "127.0.0.1",
      secret: secret,
      authenticate: fn hello -> {:ok, hello.shop} end
    )

  headquarters
end

{:ok, _} = Coffee.GiftCards.start_link([])
headquarters = open.()

{:ok, hq} =
  Hermetic.connect(
    contracts: [Coffee.Protocol],
    router: Coffee.Shop,
    host: "127.0.0.1",
    port: 4100,
    secret: secret,
    hello: %{shop: "Main Street"},
    assigns: %{till: self()}
  )

:ok = Hermetic.monitor(hq)
receive do: ({:hermetic, ^hq, :up} -> IO.puts("shop: connected to headquarters"))

card = "6012 0000 0000 0042"
IO.puts("shop: a latte, $4.50: #{inspect(Hermetic.call(hq, {:charge, card, 450}))}")
IO.puts("shop: a bag of beans, $18: #{inspect(Hermetic.call(hq, {:charge, card, 1_800}))}")
IO.puts("shop: a card nobody issued: #{inspect(Hermetic.call(hq, {:charge, "1234", 450}))}")

IO.puts("headquarters: lattes are $5.25 from now on")
{:ok, 1} = Hermetic.broadcast(headquarters, {:price, "latte", 525})
receive do
  {:price, item, cents} ->
    IO.puts("shop: told #{item} is now #{Coffee.GiftCards.money(cents)}, at once")
end

IO.puts("headquarters: restarting")
GenServer.stop(headquarters)
receive do: ({:hermetic, ^hq, :down} -> IO.puts("shop: headquarters is gone"))
IO.puts("shop: a charge meanwhile: #{inspect(Hermetic.call(hq, {:charge, card, 525}))} (take cash)")

_headquarters = open.()
receive do: ({:hermetic, ^hq, :up} -> IO.puts("shop: headquarters is back, by itself"))
IO.puts("shop: a latte, $5.25: #{inspect(Hermetic.call(hq, {:charge, card, 525}))}")
