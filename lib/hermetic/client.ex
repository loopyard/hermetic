defmodule Hermetic.Client do
  @moduledoc """
  The side that dials: one connection to a listener (`Hermetic.Listener`),
  kept up for as long as the client runs. Start it under your
  application's supervisor:

      children = [
        {Hermetic.Client,
         name: Shop.Headquarters,
         protocol: "coffee",
         versions: [1, 2],
         handler: Coffee.Shop,
         host: "hq.example",
         port: 4100,
         secret: {System, :fetch_env!, ["HQ_SECRET"]},
         hello: %{shop: "Main Street"}}
      ]

  The client is the process you `Hermetic.call/3`, `Hermetic.cast/3` and
  `Hermetic.watch/1`, by its pid or its `name:`. It dials in the
  background: `start_link/1` returns at once, before anything is
  connected, and a call while it is down answers `{:error,
  :disconnected}` without waiting. When the connection drops it dials
  again, waiting longer each time (`backoff_ms:`), for as long as it
  runs. `Hermetic.watch/1` says when it is up and when it is down, and
  a watch by `name:` goes on across the client's restarts.

  A client told `:replaced` (another connection took its id) dials no
  more: it keeps running, down, until it is restarted.

  ## Options

  #{Hermetic.Options.docs(:client)}
  """

  alias Hermetic.Peer

  @doc """
  Start a client linked to the caller. Gives `{:ok, pid}` before it has
  connected.

  The options are checked here, before anything is started: a mistake (a
  misspelled option, one only a listener takes, a limit that isn't a
  positive integer, a timeout of `:infinity`) raises `ArgumentError`
  naming it. A `secret:` or `identity:` given as a function is called,
  and what it gives checked, as the client starts: a bad one is `{:error,
  {%ArgumentError{}, _}}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: Peer.start_link(opts)

  @doc """
  The child spec `{Hermetic.Client, opts}` gives: `:transient`, `id:`
  (default `Hermetic.Client`), and a shutdown of `shutdown_grace_ms:`
  and a second, so calls being answered can finish. The options are
  checked as it is built, as `start_link/1` checks them; the spec holds
  them as given, so a `secret:` given as a function is a function there.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts), do: Peer.child_spec(opts, __MODULE__)
end
