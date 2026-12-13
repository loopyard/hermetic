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

  Options: `contracts:` (the versions this side speaks), `host:`, `port:`,
  `router:` (for messages the server sends), `hello:` (plain data the
  server sees, such as a token), `transport:` (`:tcp` or `:ssl`),
  `socket:` (options for it, such as TLS verification), `heartbeat:`,
  `dead_after:`, `backoff: {min_ms, max_ms}`, `max_calls:`, `max_frame:`.
  """
  @spec connect(keyword()) :: GenServer.on_start()
  def connect(opts), do: Peer.start_link(opts)

  @doc """
  Listen for clients.

  Options: `contracts:`, `router:`, `port:` (0 for any), `authenticate:`
  (`fn hello -> {:ok, id} | {:error, reason} end`; the id names the peer,
  and a newer connection under the same id replaces the older),
  `hello:`, `transport:`, `socket:`, `max_peers:`, and the timing options
  of `connect/1`.
  """
  @spec listen(keyword()) :: GenServer.on_start()
  def listen(opts), do: Listener.start_link(opts)

  @doc "Ask, and wait up to `timeout` for the answer."
  @spec call(peer(), message(), timeout()) :: {:ok, message()} | {:error, reason()}
  def call(peer, message, timeout \\ 5_000),
    do: GenServer.call(peer, {:call, message, timeout}, timeout + 1_000)

  @doc "Tell, without an answer. `:ok` once it is on its way; checked against the contract first."
  @spec cast(peer(), message()) :: :ok | {:error, reason()}
  def cast(peer, message), do: GenServer.call(peer, {:cast, message})

  @doc """
  Be told when `peer` connects or disconnects: `{:hermetic, peer, :up}`
  and `{:hermetic, peer, :down}`, or `{:hermetic, peer, :replaced}` when
  another connection took its identity (it then stops reconnecting).
  Gives its status now.
  """
  @spec monitor(peer()) :: :up | :down | :replaced
  def monitor(peer), do: GenServer.call(peer, {:monitor, self()})

  @doc "What a peer knows of itself: status, id, version, their hello, calls waiting."
  @spec info(peer()) :: map()
  def info(peer), do: GenServer.call(peer, :info)

  @doc "A listener's connected peers: `[{id, pid}]`."
  defdelegate peers(listener), to: Listener

  @doc "The peer connected to a listener under `id`, or nil."
  defdelegate whereis(listener, id), to: Listener

  @doc "The port a listener is on."
  defdelegate port(listener), to: Listener
end
