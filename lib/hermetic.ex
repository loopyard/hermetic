defmodule Hermetic do
  @moduledoc """
  Erlang's messaging, for nodes that do not trust each other.

  Two Elixir applications agree on a contract (`Hermetic.Contract`): the
  messages each may send, their fields and types, and the replies to each
  call. One listens, the other dials. After that it feels like Erlang:
  `call/3` with a timeout, `cast/2`, `monitor/1`. Anything not in the
  contract is refused before your code sees it, and neither side can make
  the other do anything it did not declare.

      # both sides
      defmodule Relay.Protocol do
        use Hermetic.Contract, name: :relay, version: 1
        call :grant, [host: :string], from: :client, reply: [granted: [until: :integer], refused: []]
        cast :revoke, [host: :string], from: :server
      end

      # the side that listens
      defmodule Mothership.Router do
        use Hermetic.Router, contract: Relay.Protocol, role: :server
        call :grant, Grants, :issue
      end

      Hermetic.listen(contracts: [Relay.Protocol], router: Mothership.Router, port: 4100,
        authenticate: fn hello -> Tokens.check(hello) end)

      # the side that dials
      {:ok, mothership} = Hermetic.connect(contracts: [Relay.Protocol], router: Relay.Router,
        host: "mothership.example", port: 4100, hello: %{token: "...", region: "sjc"})

      {:ok, {:granted, until}} = Hermetic.call(mothership, {:grant, "a.example"})

  The network does what networks do. A call answers `{:ok, reply}`,
  `{:error, reason}` (refused, busy, raised, a reply the contract does not
  allow), `{:error, :timeout}` or `{:error, :disconnected}`; a client
  reconnects by itself, and `monitor/1` says when it is up or down.
  """

  alias Hermetic.{Listener, Peer}

  @typedoc "A peer: one end of one connection."
  @type peer :: pid()
  @typedoc "A listener, which accepts peers."
  @type listener :: pid()
  @typedoc "A message or reply: its name, or a tuple of its name and fields in contract order."
  @type message :: atom() | tuple()
  @typedoc "Why a call or cast did not happen."
  @type reason ::
          :timeout
          | :disconnected
          | :refused
          | :busy
          | :raised
          | :bad_reply
          | :no_route
          | {:invalid, term()}
          | atom()

  @doc """
  Dial a server and stay connected. Gives the peer to talk to.

  Options:

    * `contracts:` the versions this side speaks
    * `host:`, `port:`, `transport:` (`:tcp` or `:ssl`), `socket:` (options
      for it, such as TLS verification), `ip:` to bind
    * `router:` for the messages the server sends
    * `hello:` plain data the server sees (describe it in the contract)
    * `secret:` a shared secret (16 bytes or more) both sides prove they
      hold; with it, a server that cannot prove it is never talked to
    * `assigns:` anything, kept on this side and given to handlers routed
      with `peer: true` (`peer.assigns`)
    * `heartbeat:`, `dead_after:`, `backoff: {min_ms, max_ms}`,
      `max_calls:`, `max_casts:`, `max_frame:`
  """
  @spec connect(keyword()) :: GenServer.on_start()
  def connect(opts), do: Peer.start_link(opts)

  @doc """
  Listen for clients.

  Options: `contracts:`, `router:`, `port:` (0 for any), `ip:`, `hello:`,
  `secret:` (see `connect/1`), `authenticate:`, `max_peers:`, and the
  timing and limit options of `connect/1`.

  `authenticate:` is `fn hello -> {:ok, id} | {:ok, id, assigns} |
  {:error, reason} end`, called once the hello passed the contract and
  the client proved the secret. The id names the peer, and a newer
  connection under the same id replaces the older. The assigns are given
  to handlers routed with `peer: true`.
  """
  @spec listen(keyword()) :: GenServer.on_start()
  def listen(opts), do: Listener.start_link(opts)

  @doc """
  Ask, and wait up to `timeout` for the answer. Never exits: a peer that
  is not running answers `{:error, :disconnected}`.
  """
  @spec call(peer(), message(), timeout()) :: {:ok, message()} | {:error, reason()}
  def call(peer, message, timeout \\ 5_000),
    do: safely(fn -> GenServer.call(peer, {:call, message, timeout}, timeout + 1_000) end)

  @doc """
  Tell, without an answer. `:ok` once it is on its way; checked against
  the contract first. A cast to a peer that is down is not kept for later:
  it answers `{:error, :disconnected}`, and what it said must reach the
  other side some other way (the next time it asks, say).
  """
  @spec cast(peer(), message()) :: :ok | {:error, reason()}
  def cast(peer, message), do: safely(fn -> GenServer.call(peer, {:cast, message}) end)

  @doc """
  Cast `message` to every peer connected to `listener`. Gives how many it
  went to.
  """
  @spec broadcast(listener(), message()) :: {:ok, non_neg_integer()}
  def broadcast(listener, message) do
    {:ok, Enum.count(peers(listener), fn {_id, peer} -> cast(peer, message) == :ok end)}
  end

  @doc """
  Be told whether `peer` is connected, now and whenever that changes:
  `{:hermetic, pid, :up | :down | :replaced}`. The first message comes at
  once, with how it is now, so there is one place to handle it. `:replaced`
  means another connection took its identity; it then stops reconnecting.
  A peer that is not running sends `:down` once.
  """
  @spec monitor(peer()) :: :ok
  def monitor(peer) do
    with {:error, :disconnected} <- safely(fn -> GenServer.call(peer, {:monitor, self()}) end) do
      send(self(), {:hermetic, peer, :down})
      :ok
    end
  end

  @doc "What a peer knows of itself: status, id, version, their hello, calls waiting."
  @spec info(peer()) :: map()
  def info(peer) do
    with {:error, :disconnected} <- safely(fn -> GenServer.call(peer, :info) end),
         do: %{status: :down}
  end

  @doc "A listener's connected peers: `[{id, pid}]`."
  defdelegate peers(listener), to: Listener

  @doc "The peer connected to a listener under `id`, or nil."
  defdelegate whereis(listener, id), to: Listener

  @doc "The port a listener is on."
  defdelegate port(listener), to: Listener

  defp safely(fun) do
    fun.()
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :timeout}
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :disconnected}
  end
end
