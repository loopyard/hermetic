defmodule Hermetic do
  @moduledoc """
  Call, cast and monitor between Elixir applications that do not trust
  each other.

  This is not distributed Erlang, and does not use it: the two are never
  connected as nodes (no cookie, no EPMD, `Node.list/0` stays empty), so
  neither can call, spawn or see anything on the other. They share one
  TCP or TLS socket that carries only what a contract describes.

  Two Elixir applications agree on a contract (`Hermetic.Contract`): the
  messages each may send, their fields and types, and the replies to each
  call. One listens, the other dials. After that it feels like Erlang:
  `call/3` with a timeout, `cast/2`, `monitor/1`. Anything not in the
  contract is refused before your code sees it, and neither side can make
  the other do anything it did not declare.

      # both sides
      defmodule Relay.Protocol do
        use Hermetic.Contract
        hello [region: {:string, max: 32}], from: :client
        call :grant, [host: :string], from: :client, reply: [granted: [until: :integer], refused: []]
        cast :revoke, [host: :string], from: :server
      end

      # the side that listens
      defmodule Mothership.Router do
        use Hermetic.Router, contract: Relay.Protocol, role: :server
        call :grant, Grants, :issue
      end

      Hermetic.listen(contract: Relay.Protocol, router: Mothership.Router, port: 4100,
        transport: :ssl, socket: [certfile: "cert.pem", keyfile: "key.pem"],
        secret: secret, authenticate: fn hello -> {:ok, hello.region} end)

      # the side that dials
      {:ok, mothership} = Hermetic.connect(contract: Relay.Protocol, router: Relay.Router,
        host: "mothership.example", port: 4100, transport: :ssl,
        socket: [cacertfile: "ca.pem"], secret: secret, hello: %{region: "sjc"})

      {:ok, {:granted, until}} = Hermetic.call(mothership, {:grant, "a.example"})

  The network does what networks do. A call answers `{:ok, reply}`,
  `{:error, reason}` (refused, busy, raised, a reply the contract does not
  allow), `{:error, :timeout}`, `{:error, :interrupted}` or
  `{:error, :disconnected}`; a client reconnects by itself, and `monitor/1`
  says when it is up or down.

  ## What an error tells you

  A connection can end between a message leaving and its answer coming
  back, and nothing can then say whether the other side acted on it. So an
  error says which of three things is true:

    * **It never left.** `:disconnected` (the peer was down when asked),
      `:not_shared`, `{:invalid, _}`. Nothing was sent; asking again is safe.
    * **It was answered.** `:refused`, `:busy` and `:no_route` (the other
      side did not run it), `:raised`, `:bad_reply` and `:failed` (it ran,
      and failed).
    * **It may have happened.** `:timeout` and `:interrupted` (the
      connection, or the peer, ended while the call was waiting). The other
      side may have run it, or may yet. Ask again only if doing it twice is
      harmless, or ask the other side what it did.
  """

  alias Hermetic.{Listener, Peer}

  # How long a cast waits for a busy peer to get to it.
  @cast_ms 5_000

  # How many peers a broadcast tells at a time.
  @broadcast_at_once 64

  @typedoc "A peer: one end of one connection."
  @type peer :: pid()
  @typedoc "A listener, which accepts peers."
  @type listener :: pid()
  @typedoc "A message or reply: its name, or a tuple of its name and fields in contract order."
  @type message :: atom() | tuple()
  @typedoc """
  Why a call or cast did not happen. It never left: `:disconnected`,
  `:not_shared`, `{:invalid, _}`, and `:busy` when this side says it (a
  full window, call table or send queue). It was answered, and did not
  run: `:refused`, `:busy`, `:no_route`. It was answered, and may have
  run part way: `:raised`, `:bad_reply`, `:failed`. It may have
  happened: `:timeout` (here, or the other side's `call_timeout:`),
  `:interrupted`.
  """
  @type reason ::
          :timeout
          | :interrupted
          | :disconnected
          | :refused
          | :busy
          | :raised
          | :bad_reply
          | :failed
          | :no_route
          | :not_shared
          | {:invalid, term()}
  @typedoc "What `info/1` gives."
  @type info ::
          %{
            status: :up | :down | :replaced,
            role: Hermetic.Contract.role(),
            link: Hermetic.Transport.kind(),
            id: term(),
            contract: module(),
            shared: :all | [atom()] | nil,
            hello: map() | nil,
            pending: non_neg_integer(),
            running: non_neg_integer(),
            unacknowledged: non_neg_integer(),
            send_queue: non_neg_integer(),
            quiet_ms: integer()
          }
          | %{status: :down | :unresponsive}

  @doc """
  Dial a server and stay connected. Gives the peer to talk to.

  Options:

    * `contract:` the contract this side speaks. When the other side's
      differs, the two speak what both describe alike, and a message the
      other side doesn't share is `{:error, :not_shared}`, never sent
      (see `Hermetic.Contract`)
    * `transport:` `:ssl` (the default) between machines, which needs
      `secret:`, `identity:`, or a certificate authority to check the
      server's certificate against (see `Hermetic.Transport.TLS`);
      `:local` between programs on one machine, with `path:` the socket
      file; `:memory` between peers in one BEAM, with `address:` any term;
      `:tcp` on loopback, or elsewhere with `unencrypted:
      :network_encrypts` (a network that encrypts already), and with a
      `secret:`, since any user on the machine can open a port on
      loopback. See `Hermetic.Transport`.
    * `anyone: true` to talk to whoever answers: without it, a client
      that has no way to know the server (no `secret:`, no `identity:`,
      no certificate it checks) is refused at start. Say it only when
      that is what you mean (a public server, a test)
    * `host:`, `port:`, `socket:` (options for the transport, such as TLS
      verification; TLS is 1.3 only), `ip:` the local address to dial from
    * `router:` for the messages the server sends
    * `hello:` what the server sees, as the contract describes it
      (`%{}`, the default, if it describes none)
    * `secret:` a shared secret (32 random bytes or more) both sides prove they
      hold, or a list of them, the current one first; with it, a server
      that cannot prove it is never sent this side's hello or shape. As
      `:ssl` takes a password, it may be given as a function of no
      arguments or `{module, function, arguments}` that gives it (or the
      list), such as `{System, :fetch_env!, ["RELAY_SECRET"]}`: called in
      the process that proves with it, as that process starts, so a child
      spec and a supervisor's state hold only the function. Given as the
      value itself, it is in the child spec, where `:sys.get_status/1`
      and a supervisor's report can print it. Prefer the function
    * `identity:` this side's certificate and key, as
      `Hermetic.Authority.issue/4` gives them (see
      `Hermetic.Transport.TLS`); a function or `{m, f, a}` as for
      `secret:`, and for the same reason
    * `authenticate:` `fn server_hello -> :ok | {:error, reason} end`,
      to make sure this is the server meant: it sees the server's hello
      once the server has proven the secret, and before this side sends
      its own. Anything but `:ok` (or raising, or taking longer than
      `authenticate_timeout:`, 5 s) closes the connection with nothing
      more said, and the dial counts as failed: the client dials again
      after its backoff. Everyone with the secret can prove it, so
      without this any server holding it can answer (see
      docs/security.md)
    * `assigns:` anything, kept on this side and given to handlers routed
      with `peer: true` (`peer.assigns`)
    * `heartbeat:` (15 s), `dead_after:` (45 s, and longer than
      `heartbeat:`), `backoff: {min_ms, max_ms}`
    * `send_timeout:` how long a write may wait on a peer that is not
      reading before the connection is closed (`dead_after:`). Writes
      are made by a process of the connection's own (its writer), so
      the peer goes on reading and answering meanwhile
    * `max_send_queue:` (8 MB) how many bytes may wait for the writer;
      past it, a call or cast is `{:error, :busy}` and nothing is queued.
      Replies, acknowledgements and heartbeats are queued anyway; past
      twice it, the connection is closed as `:overloaded`
    * `max_calls:`, `max_casts:`, `max_frame:`, and `max_hello:` (frames
      before the handshake is done, 64 KB)
    * `max_cast_bytes:` (16 MB, at most 2^60) how many bytes of casts, as
      they come on the wire, this side holds waiting to be handled. Both
      it and `max_casts:` are told the other side in the handshake, and
      each side's casts keep to the smaller of the two sides' (`cast/2`
      is `:busy`); a peer that sends more is closed as `:overloaded`
    * `call_timeout:` (60 s) how long a handler of the other side's call
      may run here; it is stopped then, or when the caller's own time is
      up if sooner (a call carries it), or when the caller cancels (it
      timed out or exited). Its caller is told `{:error, :timeout}` if it
      may still be waiting
    * `cast_timeout:` (60 s) how long a cast handler may run here; past
      it the connection is closed as `:stuck`, and the other side is
      given back the casts it has not had acknowledged
    * `shutdown_grace:` (5 s) how long calls being answered on this side
      may take to finish when the peer is stopped in order (their answers
      are sent); then they are killed. A connection that drops kills them
      at once
    * `max_waiting:` (10,000) how many calls, and how many `sync/2`s, may
      wait for answers at once; past it, `{:error, :busy}`
    * `connect_timeout:` (5 s) how long a dial and each step of the
      handshake may take
    * `hibernate_after:` (15 s) how long a peer is idle before it
      hibernates, letting go of what it no longer needs (a big frame it
      handled, say); `:infinity` for never
    * `name:` to register the peer under, as for a `GenServer`

  Every option is checked at start: one that isn't one of these (a
  misspelling, say) is an `ArgumentError` naming it, and so is a limit
  that isn't a positive integer. A link of your own lists any options of
  its own (`c:Hermetic.Transport.options/0`).
  """
  @spec connect(keyword()) :: GenServer.on_start()
  def connect(opts), do: Peer.start_link(opts)

  @doc """
  Listen for clients.

  Options: `contract:`, `router:`, `port:` (0 for any), `ip:` (where to
  listen; never in `socket:`), `hello:`,
  `secret:` (see `connect/1`), `authenticate:`, `authenticate_timeout:`,
  `anyone: true` (this listener serves anyone who connects: without it,
  one with no way to know its clients, no `secret:`, no `identity:` and
  no client certificates it checks, is refused at start),
  `max_peers:`, `backlog:`
  (connections the kernel queues before they are accepted, 1,024),
  `max_handshakes:` (100, and never more than `max_peers:`) how many
  connections may be in their handshake at once, having proven nothing
  yet or not yet claimed their id (one past it is closed as it is
  accepted), `handshake_timeout:` (10 s) how long each has, TLS, hello,
  proof, `authenticate:` and the client's `:here` all told, before it is
  closed, and the timing and limit options of `connect/1`.

  The listener is a supervisor (see `Hermetic.Listener`): stopping it
  returns once its peers, and everything they started, have stopped.

  `authenticate:` is `fn hello -> {:ok, id} | {:ok, id, assigns} |
  {:error, reason} end`, called once the hello passed the contract and
  the client proved the secret. It runs in a process of its own: if it
  raises, or takes longer than `authenticate_timeout:` (5 s), the client
  is refused `:not_allowed`, and one that is too slow is killed and
  logged. The id names the peer, and a newer connection under the same id
  replaces the older. The assigns are given to handlers routed with
  `peer: true`.

  An `authenticate:` that takes two, here or in `connect/1`, is also
  given who the link says the other end is: `fn hello, identity`, with
  `identity.certificate` the certificate it presented over TLS (DER, and
  already checked by TLS against your authority when you ask for one with
  `socket: [verify: :verify_peer, fail_if_no_peer_cert: true]`), or nil.
  An id taken from the certificate is one a client cannot claim by saying
  so, which a shared secret alone can't give you.
  """
  @spec listen(keyword()) :: GenServer.on_start()
  def listen(opts), do: Listener.start_link(opts)

  @doc """
  Ask, and wait up to `timeout` for the answer. Never exits: a peer that
  is not running answers `{:error, :disconnected}`.

  `timeout` counts from now, not from when the peer gets to it: a call
  still waiting its turn when its time is up is never sent. What is left
  of it goes with the call, and the other side stops the handler when it
  runs out; a caller that times out or exits first tells the other side
  to stop it at once. `{:error, :busy}` says it was not sent: the other
  side runs `max_calls:` already, or this side waits on `max_waiting:`
  calls, or holds `max_send_queue:` bytes not yet written.
  """
  @spec call(peer(), message(), timeout()) :: {:ok, message()} | {:error, reason()}
  def call(peer, message, timeout \\ 5_000)

  def call(peer, message, :infinity),
    do: safely(fn -> GenServer.call(peer, {:call, message, :infinity}, :infinity) end)

  def call(peer, message, timeout) when is_integer(timeout) and timeout >= 0 do
    by = now() + timeout
    safely(fn -> GenServer.call(peer, {:call, message, by}, timeout + 1_000) end)
  end

  def call(_peer, _message, _timeout), do: {:error, {:invalid, :timeout}}

  @doc """
  Tell, without an answer. `:ok` once it is on its way; checked against
  the contract first. A cast to a peer that is down is not kept for later:
  it answers `{:error, :disconnected}`, and what it said must reach the
  other side some other way (the next time it asks, say).

  `:ok` says it was queued for the connection's writer, not yet that the
  other side handled it. What tells you is what follows (`Hermetic.Casts`):

    * The other side acknowledges each cast once its handler has run.
      `sync/2` waits for that.
    * If the connection ends first, every cast sent on it and not
      acknowledged is given back, oldest first, to whoever watches the
      peer (`monitor/1`): `{:hermetic, pid, {:unacknowledged, casts}}`,
      just before `:down`. The other side may have handled any of them
      (the acknowledgement can be what was lost), so say them again only
      if twice is harmless, or ask what it has. Nothing is resent for you.
    * `{:error, :busy}` says a whole window of casts is waiting to be
      handled there, by count or by bytes (the smaller of the two sides'
      `max_casts:` and `max_cast_bytes:`), or that `max_send_queue:`
      bytes wait to be written. It was not sent; try again when it has
      caught up.
    * `{:error, {:invalid, :too_big}}` says it is bigger, on the wire,
      than the whole byte window: it can never be sent.

  `{:error, :timeout}` says the peer was too busy to take it within 5
  seconds, and it won't be sent later. A cast taken and then not written
  (the connection ended first) is among those given back.
  """
  @spec cast(peer(), message()) :: :ok | {:error, reason()}
  def cast(peer, message) do
    # The peer takes it only before `by`, and this waits a second past
    # that, as call/3 does: one taken just before `by` and answered a
    # moment later is :ok here, never :timeout and then handed back.
    by = now() + @cast_ms
    safely(fn -> GenServer.call(peer, {:cast, message, by}, @cast_ms + 1_000) end)
  end

  @doc """
  Wait until the other side has handled every cast this peer has sent so
  far: `:ok`. If the connection ends first, `{:error, :interrupted}`
  (and those casts are given back, see `cast/2`); if the peer is down,
  `{:error, :disconnected}`; past `timeout`, `{:error, :timeout}`; with
  `max_waiting:` callers waiting already, `{:error, :busy}`.

      :ok = Hermetic.cast(hq, {:sale, till, cents})
      :ok = Hermetic.sync(hq)     # headquarters has it

  As with `call/3`, the peer forgets a caller whose time is up.
  """
  @spec sync(peer(), timeout()) ::
          :ok | {:error, :interrupted | :disconnected | :timeout | :busy}
  def sync(peer, timeout \\ 5_000)

  def sync(peer, :infinity),
    do: safely(fn -> GenServer.call(peer, {:sync, :infinity}, :infinity) end)

  def sync(peer, timeout) when is_integer(timeout) and timeout >= 0 do
    by = now() + timeout
    safely(fn -> GenServer.call(peer, {:sync, by}, timeout + 1_000) end)
  end

  @doc """
  Cast `message` to every peer connected to `listener`. Gives how many it
  went to. Peers are told side by side, so one too busy to take it (see
  `cast/2`) holds up no other. Two broadcasts from one process reach each
  peer in the order they were made. A listener that is not running (or
  is stopping) answers `{:error, :disconnected}`, as a peer does.
  """
  @spec broadcast(listener(), message()) :: {:ok, non_neg_integer()} | {:error, :disconnected}
  def broadcast(listener, message) do
    with :ok <- Listener.running(listener) do
      sent =
        listener
        |> peers()
        |> Task.async_stream(fn {_id, peer} -> cast(peer, message) end,
          max_concurrency: @broadcast_at_once,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.count(&(&1 == {:ok, :ok}))

      {:ok, sent}
    end
  end

  @doc """
  Stop a peer or a listener, in order, and return once it has stopped:
  a peer's calls being answered get `shutdown_grace:` to finish (their
  answers are sent), and a listener stops its peers so first. `:ok`, and
  `:ok` too for one that is not running. Never exits.

  A client stopped this way does not dial again. One started under your
  supervisor is better stopped through it.
  """
  @spec stop(peer() | listener() | GenServer.name()) :: :ok
  def stop(peer_or_listener) do
    GenServer.stop(peer_or_listener, :normal, :infinity)
  catch
    :exit, _ -> :ok
  end

  @doc """
  Be told whether `peer` is connected, now and whenever that changes:
  `{:hermetic, pid, :up | :down | :replaced}`. The first message comes at
  once, with how it is now, so there is one place to handle it. `:replaced`
  means another connection took its identity; it then stops reconnecting.
  A peer that is not running sends `:down` once.

  When a connection ends with casts sent on it and not acknowledged, they
  come first: `{:hermetic, pid, {:unacknowledged, casts}}`, then the
  change (see `cast/2`).
  """
  @spec monitor(peer()) :: :ok
  def monitor(peer) do
    case safely(fn -> GenServer.call(peer, {:monitor, self()}) end) do
      :ok ->
        :ok

      # Not running, or it ended as this asked: it is down, and stays so.
      {:error, reason} when reason in [:disconnected, :interrupted] ->
        send(self(), {:hermetic, peer, :down})
        :ok

      # Busy: the request is still in its mailbox, and when it gets to it
      # it sends how it is then.
      {:error, :timeout} ->
        :ok
    end
  end

  @doc """
  What a peer knows of itself: status, id, its contract and `shared:`
  (`:all`, or the messages both sides share; nil while not connected), their hello, calls waiting, and `link:`, what carries it (`:memory`, `:local`, `:tcp`,
  `:ssl`), so an application can show which peers share its BEAM, its
  machine, or neither. A peer that is not running is `%{status: :down}`; one too busy
  to answer within 5 seconds is `%{status: :unresponsive}`.
  """
  @spec info(peer()) :: info()
  def info(peer) do
    case safely(fn -> GenServer.call(peer, :info) end) do
      {:error, reason} when reason in [:disconnected, :interrupted] -> %{status: :down}
      {:error, :timeout} -> %{status: :unresponsive}
      info -> info
    end
  end

  @doc """
  A listener's connected peers: `[{id, pid}]`. None for a listener that
  is not running, or too busy to answer within 5 seconds; never exits.

  A peer is here once its client has said it is on the connection, which
  is the first thing a client does when it comes up: a moment after the
  client's own `:up`, not before it. So a client that has just come up
  may not be in this list yet; its first call or cast is handled only
  once it is.
  """
  @spec peers(listener()) :: [{term(), peer()}]
  defdelegate peers(listener), to: Listener

  @doc """
  The peer connected to a listener under `id`, or nil (as for a listener
  that is not running); never exits.
  """
  @spec whereis(listener(), term()) :: peer() | nil
  defdelegate whereis(listener, id), to: Listener

  @doc """
  Where a listener is: its port; for `:local` its path, for `:memory` its
  address. nil for a listener that is not running; never exits.
  """
  @spec port(listener()) :: Hermetic.Transport.where() | nil
  defdelegate port(listener), to: Listener

  # A peer that isn't there was never asked. One that ended while this
  # waited may have sent it first.
  defp safely(fun) do
    fun.()
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :timeout}
    :exit, {:noproc, {GenServer, :call, _}} -> {:error, :disconnected}
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :interrupted}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
