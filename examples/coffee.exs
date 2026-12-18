# A coffee shop and its headquarters, in one script.
#
#     elixir examples/coffee.exs
#
# The shop's back-office computer charges gift cards at headquarters,
# which keeps the balances. Headquarters changes a price, and every shop
# hears at once. Then headquarters restarts, and the shop carries on.
# Each side is plain Elixir; Tether is the only thing between them.

Mix.install([{:tether, path: Path.expand("..", __DIR__)}])

defmodule Coffee.GiftCards do
  use Agent

  def start_link(_),
    do: Agent.start_link(fn -> %{"6012 0000 0000 0042" => 2_000} end, name: __MODULE__)

  def charge(card, cents, peer) do
    IO.puts("  headquarters: #{peer.id} requests a charge of #{money(cents)}")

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
  # What headquarters understands. The guards are the checks: a message
  # no clause matches is answered {:error, :not_understood}, and nothing
  # of headquarters' runs for it.
  @behaviour Tether.Handler

  @impl true
  def handle_call({:charge, card, cents}, peer)
      when is_binary(card) and byte_size(card) <= 19 and cents in 1..50_000 do
    Coffee.GiftCards.charge(card, cents, peer)
  end
end

defmodule Coffee.Shop do
  # What the shop understands from headquarters. Its own assigns say
  # whom to tell.
  @behaviour Tether.Handler

  @impl true
  def handle_cast({:price, item, cents}, peer) when is_binary(item) and cents in 0..10_000 do
    send(peer.assigns.till, {:price, item, cents})
  end
end

# Where the secret comes from. Each side names where to read it; it is
# read in the connection's own process, so it never sits in a child spec.
System.put_env("COFFEE_SECRET", Base.encode64(:crypto.strong_rand_bytes(32)))

# Headquarters' supervision tree: the gift cards, and the listener.
{:ok, headquarters} =
  Supervisor.start_link(
    [
      Coffee.GiftCards,
      {Tether.Listener,
       name: Coffee.Shops,
       protocol: "coffee",
       versions: [1],
       handler: Coffee.Headquarters,
       port: 4100,
       ip: "127.0.0.1",
       secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
       # Which shop is calling. The hello is plain data and nothing more
       # until this has looked at it.
       authenticate: fn
         %{shop: shop} when is_binary(shop) and byte_size(shop) <= 32 -> {:ok, shop}
         _ -> {:error, :unauthorized}
       end}
    ],
    strategy: :one_for_one
  )

# The shop's: one client, under the name its code calls.
{:ok, _shop} =
  Supervisor.start_link(
    [
      {Tether.Client,
       name: Coffee.HQ,
       protocol: "coffee",
       versions: [1],
       handler: Coffee.Shop,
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
hq = Tether.watch(Coffee.HQ)
# Consume the initial state too, so a startup :down cannot be mistaken
# for the disconnect during the restart below.
receive do
  {:tether, ^hq, :down} ->
    receive do: ({:tether, ^hq, :up} -> :ok)

  {:tether, ^hq, :up} ->
    :ok
end

IO.puts("shop: connected to headquarters")

card = "6012 0000 0000 0042"
IO.puts("shop: a latte, $4.50: #{inspect(Tether.call(Coffee.HQ, {:charge, card, 450}))}")
IO.puts("shop: a bag of beans, $18: #{inspect(Tether.call(Coffee.HQ, {:charge, card, 1_800}))}")
IO.puts("shop: a card nobody issued: #{inspect(Tether.call(Coffee.HQ, {:charge, "1234", 450}))}")
IO.puts("shop: a refund, which nobody wrote: #{inspect(Tether.call(Coffee.HQ, {:refund, card, 450}))}")

IO.puts("headquarters: lattes are $5.25 from now on")
{:ok, 1} = Tether.broadcast(Coffee.Shops, {:price, "latte", 525})

receive do
  {:price, item, cents} ->
    IO.puts("shop: told #{item} is now #{Coffee.GiftCards.money(cents)}, at once")
end

IO.puts("headquarters: restarting")
:ok = Supervisor.terminate_child(headquarters, Tether.Listener)
receive do: ({:tether, ^hq, :down} -> IO.puts("shop: headquarters is gone"))
case Tether.call(Coffee.HQ, {:charge, card, 525}) do
  {:error, reason} when reason in [:disconnected, :busy] ->
    IO.puts("shop: charge never sent (#{reason}), take cash")

  other ->
    IO.puts("shop: check the charge before taking another payment (#{inspect(other)})")
end

{:ok, _} = Supervisor.restart_child(headquarters, Tether.Listener)
receive do: ({:tether, ^hq, :up} -> IO.puts("shop: headquarters is back, by itself"))
IO.puts("shop: a latte, $5.25: #{inspect(Tether.call(Coffee.HQ, {:charge, card, 525}))}")
