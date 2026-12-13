# A license server and an edge node, in one script.
#
#     elixir examples/licenses.exs
#
# The edge asks whether a customer may use it, the server answers from
# what it knows, takes a license away while the edge is connected, and
# the edge carries on through the server restarting. Each side is plain
# Elixir; Hermetic is the only thing between them.

Mix.install([{:hermetic, path: Path.expand("..", __DIR__)}])

defmodule Licenses.Protocol do
  # Both sides hold this, unchanged. In real life it lives in a package
  # both depend on, so there is only ever one copy.
  use Hermetic.Contract, name: :licenses, version: 1

  hello [node: {:string, max: 32}, region: {:optional, {:string, max: 16}}], from: :client

  call :check, [customer: {:string, max: 64}],
    from: :client,
    reply: [licensed: [until: :integer], unlicensed: []]

  cast :revoke, [customer: {:string, max: 64}], from: :server
end

defmodule Licenses.Server do
  use Agent

  def start_link(_), do: Agent.start_link(fn -> %{"acme" => 1_900_000_000} end, name: __MODULE__)
  def revoke(customer), do: Agent.update(__MODULE__, &Map.delete(&1, customer))

  # Answers a call. `peer` because the route says `peer: true`.
  def check(customer, peer) do
    IO.puts("  server: #{peer.id} in #{peer.hello[:region]} asks about #{customer}")

    case Agent.get(__MODULE__, & &1[customer]) do
      nil -> :unlicensed
      until -> {:licensed, until}
    end
  end
end

defmodule Licenses.ServerRouter do
  use Hermetic.Router, contract: Licenses.Protocol, role: :server
  call :check, Licenses.Server, :check, peer: true
end

defmodule Licenses.Edge do
  # Answers a cast from the server. The edge's own assigns say whom to tell.
  def revoke(customer, peer), do: send(peer.assigns.cache, {:revoked, customer})
end

defmodule Licenses.EdgeRouter do
  use Hermetic.Router, contract: Licenses.Protocol, role: :client
  cast :revoke, Licenses.Edge, :revoke, peer: true
end

secret = :crypto.strong_rand_bytes(32)

listen = fn ->
  {:ok, listener} =
    Hermetic.listen(
      contracts: [Licenses.Protocol],
      router: Licenses.ServerRouter,
      port: 4100,
      ip: "127.0.0.1",
      secret: secret,
      authenticate: fn hello -> {:ok, hello.node} end
    )

  listener
end

{:ok, _} = Licenses.Server.start_link([])
listener = listen.()

{:ok, edge} =
  Hermetic.connect(
    contracts: [Licenses.Protocol],
    router: Licenses.EdgeRouter,
    host: "127.0.0.1",
    port: 4100,
    secret: secret,
    hello: %{node: "edge-1", region: "sjc"},
    assigns: %{cache: self()}
  )

:ok = Hermetic.monitor(edge)
receive do: ({:hermetic, ^edge, :up} -> IO.puts("edge: connected"))

IO.puts("edge: acme? #{inspect(Hermetic.call(edge, {:check, "acme"}))}")
IO.puts("edge: globex? #{inspect(Hermetic.call(edge, {:check, "globex"}))}")

IO.puts("server: taking acme's license away")
Licenses.Server.revoke("acme")
{:ok, 1} = Hermetic.broadcast(listener, {:revoke, "acme"})
receive do: ({:revoked, c} -> IO.puts("edge: told #{c} was revoked, at once"))

IO.puts("server: restarting")
GenServer.stop(listener)
receive do: ({:hermetic, ^edge, :down} -> IO.puts("edge: server gone"))
IO.puts("edge: a call meanwhile: #{inspect(Hermetic.call(edge, {:check, "acme"}))}")

_listener = listen.()
receive do: ({:hermetic, ^edge, :up} -> IO.puts("edge: back, by itself"))
IO.puts("edge: acme? #{inspect(Hermetic.call(edge, {:check, "acme"}))}")
