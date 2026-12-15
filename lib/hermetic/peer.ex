defmodule Hermetic.Peer do
  @moduledoc """
  One end of one connection: the process you `call`, `cast` and `monitor`.

  A client peer dials, says hello, and when the connection drops dials
  again, waiting longer each time with some randomness, for as long as it
  runs. A server peer is started by `Hermetic.Listener` for each
  connection it accepts, and ends when the connection does.

  ## What it decides, and what it does

  What a connection does when a frame arrives, a timer goes off, a caller
  asks, the link drops or a handler ends is decided by a pure function,
  `Hermetic.Peer.Core.handle/2`: the connection and an event in, the
  connection and a list of effects out. This process is the shell around
  it. It turns each message into an event, and does what the effects say,
  in order: hand a frame to the writer, answer a caller, start or cancel
  a timer, start or stop a handler, tell the watchers, close the link,
  dial, log. It also keeps what only a process can: the socket, the
  secret, and which timer, monitor and handler each of the core's names
  stands for.

  Dialing and the handshake are not in the core. They need the socket
  and the secret and may take as long as a dead network does, so each
  runs in a process of its own, and the core hears only how it went.

  ## On the wire

  The handshake, its frames and its proofs are `Hermetic.Handshake`'s.
  Once it is done:

      client -> server   :here  (the first frame, and only then: the
                         client has its :ready and is there. Until the
                         server reads it, it is arriving: it holds no
                         id, has replaced no one, is not among the
                         listener's peers, and takes no other frame)
      either way         {:call, ref, message, left}  (left: ms its caller
                         waits still, a non-negative integer, or nil)
                         {:cancel, ref}  (its caller stopped waiting)
                         {:reply, ref, reply} | {:fail, ref, reason}
                         {:cast, seq, message}
                         {:ack, seq}
                         {:ping | :pong, sent, handled}
      server -> client   {:replaced, proof} (another connection took this identity;
                         the client stops reconnecting; one that missed
                         this and dials again is refused :replaced, known
                         by `instance`, random for each run of a client:
                         {:refused, :replaced, proof}, believed only
                         under the server's proof)

  When the fingerprints differed, both sides speak only the messages the
  two shapes describe alike (`Hermetic.Contract.shared/2`).

  Every frame is checked (`Hermetic.Codec`). A frame that is not a term,
  or not an envelope, ends the connection: a peer that sends one is broken
  or hostile. A call the contract does not allow is answered
  `{:fail, ref, :refused}`; a cast it does not allow is dropped. Only the
  first refusal on a connection is logged, and only the first of this
  side's handlers to fail on it; the rest are `:telemetry` events
  (`Hermetic.Telemetry`): the other side decides how many there are.

  With a `secret:`, each side proves it holds it (see
  `Hermetic.Handshake`). The server proves itself first, and the client's
  hello goes only to a server that has. Over plain TCP, someone who can
  sit in the middle can relay a handshake and then speak on the
  connection: the proof says who was there when it opened, nothing after.
  See docs/security.md.

  Calls are answered each in its own process, at most `max_calls` (100)
  at once; past that `:busy`. Casts are handled one at a time, in order.
  Each side says in the handshake how many casts (`max_casts`, 1,000) and
  how many bytes of them as they come on the wire (`max_cast_bytes`,
  16 MB) it holds unhandled; a sender keeps within the smaller of that
  and its own two limits (`Hermetic.Casts`), and is told `:busy` at
  either, so an honest sender is never closed for sending too much. One
  that sends past them is closed as `:overloaded` rather than letting
  them pile up.

  A handler of the other side's call runs until its caller's time is up
  (`left`), `call_timeout:` (60 s) or a `{:cancel, ref}`, whichever
  comes first, and is then stopped (`Hermetic.Running`); only at this
  side's own limit is the caller told `{:fail, ref, :timeout}`. A cast
  handler that runs past `cast_timeout:` (60 s) ends the connection as
  `:stuck`.

  ## Its processes

  Besides itself a peer runs a call handler per call, an inbox for
  casts, a writer (once the connection is up: the peer never writes to
  the socket itself, see `Hermetic.Outbox`), a connector (a client, while
  it dials) or a handshake (a server, until it is up), and a reaper. None
  outlives the peer, however it ends:

    * Each is linked to the peer and known to the reaper before it runs
      anything of its own: it is spawned waiting for a go, which is sent
      only after the reaper has been told of it. Until then it doesn't
      trap exits, so a peer killed in between takes it by the link.
    * The reaper monitors the peer, and the peer the reaper: a peer whose
      reaper is gone stops. The reaper kills (`:kill`) everything it was
      told of when the peer goes, which covers a peer that is killed
      outright (no `terminate/2`), one that ends `:normal` (a link
      doesn't carry that), and a process that traps exits (the
      connector and the handshake do, user code might).
    * Messages from one process to another arrive in the order sent, so
      the reaper hears of each process before it hears the peer went.
    * `terminate/2` stops them itself, waits until they have gone, and
      then stops the reaper: when a stop returns, nothing is left.
    * An `authenticate:` runs in a process of its own
      (`Hermetic.Callback`), which is linked to the connector or the
      handshake that runs it, and goes with it.

  On an orderly stop (`:normal`, `:shutdown`, `{:shutdown, _}`) calls
  being answered are given `shutdown_grace:` (5 s) to finish, and their
  answers are sent; then whatever is left is killed. A connection that
  drops kills its handlers at once: their answers have nowhere to go.

  A server's handshake (TLS, hello, proof, `authenticate:`, and the
  client's `:here` after it) is held to `handshake_timeout:` (10 s) in
  all, counted from when the connection was accepted; past it the
  connection is closed.
  Each side pings every `heartbeat` (15 s); nothing heard for
  `dead_after` (45 s) and the connection is dead, noticed at the next
  heartbeat, so within `dead_after` plus one `heartbeat`. A client that
  loses its connection dials again after a wait (`Hermetic.Backoff`),
  which starts again from the shortest once a connection has stayed up a
  whole heartbeat. A peer idle for `hibernate_after:` (15 s) hibernates,
  and one that handled a frame over 64 KB collects its garbage at once,
  so neither holds a big frame it is done with. A watcher hears
  the peer stop, unless it is killed outright: then nothing runs to say
  so, and a watcher that must know also uses `Process.monitor/1`.
  """
  use GenServer
  require Logger

  alias Hermetic.{Codec, Handshake, Router, Running, Transport}
  alias Hermetic.Peer.Core

  # The window a side is taken to give when it says none.
  @window 1_000

  @connect_ms 5_000
  @hello_ms 5_000

  # How long calls being answered may take to finish on an orderly stop.
  @grace 5_000
  # Bytes of casts, as they came, held unhandled on one connection.
  @cast_bytes 16 * 1_048_576
  # Connections a listener holds that are not yet up, and how long each
  # may take to get there.
  @handshakes 100
  @handshake_ms 10_000
  # How long a server replaced under its id waits for the client to read
  # that it was, and close.
  @linger_ms 1_000
  # How long a peer is idle before it hibernates, and the size of a frame
  # after which it collects its garbage at once.
  @hibernate_ms 15_000
  @big_frame 65_536
  # Bytes a connection may hand its writer and not yet see written, before
  # a call or cast is told :busy (Hermetic.Outbox).
  @send_queue 8 * 1_048_576
  # How long a stop waits for the writer to get the last frames out.
  @flush_ms 500
  # How often a writer says how far it has got, in bytes, while it has
  # more to write (it always says so when it runs out).
  @report_bytes 65_536
  # How long a handler of this side's may run: a call's (as well as no
  # longer than its caller waits), and a cast's.
  @call_ms 60_000
  @cast_ms 60_000

  # ---- starting ----

  @doc false
  @spec start_link(Hermetic.Sealed.t() | keyword()) :: GenServer.on_start()
  def start_link(%Hermetic.Sealed{} = sealed), do: start_link(Hermetic.Sealed.open(sealed))

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]) ++ hibernate(opts))

  @doc false
  # A listener's options come sealed (encrypted under a key this BEAM
  # keeps, Hermetic.Sealed), so the secret in them doesn't sit in its
  # supervisor's child specs for anything to print.
  @spec start_server(Hermetic.Sealed.t()) :: GenServer.on_start()
  def start_server(%Hermetic.Sealed{} = sealed) do
    opts = Keyword.put(Hermetic.Sealed.open(sealed), :role, :server)
    GenServer.start_link(__MODULE__, opts, hibernate(opts))
  end

  # An idle peer sheds what it no longer holds (a big frame it handled,
  # say) after `hibernate_after:`. A bad value is refused by init/1.
  defp hibernate(opts) do
    case Keyword.get(opts, :hibernate_after, @hibernate_ms) do
      ms when (is_integer(ms) and ms > 0) or ms == :infinity -> [hibernate_after: ms]
      _ -> []
    end
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{
      id: Keyword.get(opts, :id, __MODULE__),
      # Sealed, so the secret isn't in the supervisor's child spec.
      start: {__MODULE__, :start_link, [Hermetic.Sealed.seal(opts)]},
      restart: :transient,
      # Its handlers' grace, and a little for itself.
      shutdown: shutdown(opts)
    }

  defp shutdown(opts) do
    case Keyword.get(opts, :shutdown_grace, @grace) do
      grace when is_integer(grace) and grace >= 0 -> grace + 1_000
      _ -> @grace + 1_000
    end
  end

  @doc false
  # The limits on what a connection holds and how long it takes, checked.
  # A listener checks them at start, as it does check!/1.
  @spec limits!(keyword()) :: %{
          shutdown_grace: non_neg_integer(),
          max_cast_bytes: pos_integer(),
          max_handshakes: pos_integer(),
          handshake_timeout: pos_integer()
        }
  def limits!(opts) do
    limits = %{
      shutdown_grace: Keyword.get(opts, :shutdown_grace, @grace),
      max_cast_bytes: Keyword.get(opts, :max_cast_bytes, at_least_a_frame(@cast_bytes, opts)),
      max_handshakes: Keyword.get(opts, :max_handshakes, @handshakes),
      handshake_timeout: Keyword.get(opts, :handshake_timeout, @handshake_ms)
    }

    for {key, value} <- limits do
      least = if key == :shutdown_grace, do: 0, else: 1

      unless is_integer(value) and value >= least,
        do:
          raise(
            ArgumentError,
            "#{key} must be an integer of at least #{least}, got #{inspect(value)}"
          )
    end

    # A frame that could never be queued would be :busy for ever.
    queue = send_queue(opts)
    frame = Hermetic.Transport.Options.max_frame(opts)

    if is_integer(queue) and is_integer(frame) and queue < frame,
      do:
        raise(
          ArgumentError,
          "max_send_queue (#{queue}) must be at least max_frame (#{frame}): " <>
            "a frame bigger than the queue could never be sent"
        )

    # Never more slots for handshakes than for peers: each is a peer.
    %{limits | max_handshakes: min(limits.max_handshakes, Keyword.get(opts, :max_peers, 1_000))}
  end

  # With a `max_frame:` bigger than the usual queue or cast window, the
  # default for each is one frame: or the biggest message allowed could
  # never be sent, and raising one limit would mean having to know of two
  # more. A limit that is said is kept as said.
  defp send_queue(opts),
    do: Keyword.get(opts, :max_send_queue, at_least_a_frame(@send_queue, opts))

  defp at_least_a_frame(default, opts),
    do: max(default, Hermetic.Transport.Options.max_frame(opts))

  @doc false
  # Everything about `opts` that can be wrong before a connection: a
  # listener checks its peers' options with this at start, so a mistake
  # is an error there, not a refusal of every client.
  @spec check!(keyword()) :: {module(), map(), Hermetic.Contract.role()}
  def check!(opts) do
    Hermetic.Options.check!(opts)
    contract = Transport.option!(opts, :contract)

    unless is_atom(contract) and Code.ensure_loaded?(contract) and
             function_exported?(contract, :__hermetic__, 1),
           do:
             raise(
               ArgumentError,
               "contract: must be a Hermetic.Contract, got #{inspect(contract)}"
             )

    hello = Keyword.get(opts, :hello, %{})
    role = Keyword.get(opts, :role, :client)

    unless role in [:client, :server],
      do: raise(ArgumentError, "role: must be :client or :server, got #{inspect(role)}")

    case Codec.hello(contract.__hermetic__(:hello)[role], hello) do
      :ok ->
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "hello #{inspect(hello)} doesn't fit #{inspect(contract)}'s hello from the " <>
                "#{role} (#{inspect(reason)}); a contract that describes none takes %{}"
    end

    limit = Hermetic.Callback.timeout(opts)

    unless limit == :infinity or (is_integer(limit) and limit > 0),
      do:
        raise(
          ArgumentError,
          "authenticate_timeout must be milliseconds or :infinity, got #{inspect(limit)}"
        )

    heartbeat = Keyword.get(opts, :heartbeat, 15_000)
    dead_after = Keyword.get(opts, :dead_after, 45_000)

    unless is_integer(heartbeat) and heartbeat > 0 and is_integer(dead_after) and
             dead_after > heartbeat,
           do:
             raise(
               ArgumentError,
               "heartbeat and dead_after must be milliseconds, dead_after the longer"
             )

    unless Handshake.secrets?(Keyword.get(opts, :secret)),
      do:
        raise(
          ArgumentError,
          "secret must be at least 32 random bytes, such as :crypto.strong_rand_bytes(32) " <>
            "(or a list of them, the current one first)"
        )

    router = Keyword.get(opts, :router)

    if router do
      unless router.__hermetic_role__() == role,
        do:
          raise(
            ArgumentError,
            "#{inspect(router)} is for the #{router.__hermetic_role__()}"
          )

      unless router.__hermetic_contract__() == contract,
        do:
          raise(
            ArgumentError,
            "#{inspect(router)} routes #{inspect(router.__hermetic_contract__())}, " <>
              "not #{inspect(contract)}"
          )
    end

    {contract, hello, role}
  end

  @impl true
  def init(opts) do
    {contract, hello, role} = check!(opts)
    limits = limits!(opts)

    if role == :client do
      kind = Transport.kind(opts)

      case kind do
        :memory -> Transport.option!(opts, :address)
        :local -> Transport.option!(opts, :path)
        _ -> Transport.option!(opts, :host) && Transport.option!(opts, :port)
      end

      Hermetic.Transport.private!(kind, opts[:host], opts, :client)
    end

    core =
      Core.new(%{
        role: role,
        name: contract.__hermetic__(:name),
        contract: contract,
        router: Keyword.get(opts, :router),
        assigns: Keyword.get(opts, :assigns, %{}),
        now: now(),
        # The dice for the wait before a redial (Hermetic.Backoff).
        rand: :rand.seed_s(:exsss),
        max_waiting: Keyword.get(opts, :max_waiting, 10_000),
        max_calls: Keyword.get(opts, :max_calls, 100),
        max_casts: Keyword.get(opts, :max_casts, @window),
        max_cast_bytes: limits.max_cast_bytes,
        max_send_queue: send_queue(opts),
        call_timeout: Keyword.get(opts, :call_timeout, @call_ms),
        cast_timeout: Keyword.get(opts, :cast_timeout, @cast_ms),
        heartbeat: Keyword.get(opts, :heartbeat, 15_000),
        dead_after: Keyword.get(opts, :dead_after, 45_000),
        backoff: Keyword.get(opts, :backoff, {100, 30_000}),
        shutdown_grace: limits.shutdown_grace,
        handshake_timeout: limits.handshake_timeout,
        linger: @linger_ms,
        flush: @flush_ms,
        big_frame: @big_frame
      })

    Process.flag(:trap_exit, true)
    # Watched: without it, nothing stops this peer's processes if it is
    # killed, so a peer whose reaper is gone stops too.
    reaper = reaper(self())

    # What the connection decides is `core` (Hermetic.Peer.Core); the rest
    # is what this process holds to do as it says: the socket, its
    # processes, and which timer, monitor and handler each of the core's
    # tags stands for.
    state = %{
      core: core,
      opts: opts,
      contract: contract,
      hello: hello,
      # What this connection's handshake covered, for the one frame after
      # it that is proven: :replaced. And which secret it was proven with:
      # its place in `secret:` (a list may hold several), never the secret
      # itself.
      transcript: nil,
      secret: nil,
      # A server's: which run of its client this connection is from, as
      # the handshake proved it, for the listener when it registers.
      arrival: nil,
      # A server's: its request to the listener to be registered, until
      # the listener has answered it.
      registering: nil,
      transport: nil,
      # A client's dial, and a server's handshake, each in a process of
      # its own.
      connector: nil,
      handshaker: nil,
      inbox: nil,
      # The connection's writer (Hermetic.Outbox counts what it holds).
      writer: nil,
      reaper: reaper,
      reaper_ref: Process.monitor(reaper),
      # Which run of this client a connection is from, so a listener can
      # turn away one it has replaced if it ever comes back.
      instance: :crypto.strong_rand_bytes(16),
      # The core's tags, and what each stands for here.
      timers: %{},
      monitors: %{},
      tags: %{},
      handlers: %{},
      pids: %{},
      # Events an effect gave rise to, taken once the effects are done;
      # and how the callback that is running is to return.
      next: [],
      stop: nil,
      collect: false
    }

    {:ok, state, {:continue, :start}}
  end

  # ---- the shell: an event in, its effects done ----

  defp step(state, event) do
    {core, effects} = Core.handle(state.core, event)
    state = Enum.reduce(effects, %{state | core: core}, &effect/2)

    case state.next do
      [] -> state
      events -> Enum.reduce(Enum.reverse(events), %{state | next: []}, &step(&2, &1))
    end
  end

  defp follow(state, event), do: %{state | next: [event | state.next]}

  defp done(%{stop: {reason}} = state), do: {:stop, reason, %{state | stop: nil}}

  # A big frame was handled: what it held goes now.
  defp done(%{collect: true} = state),
    do: {:noreply, %{state | collect: false}, {:continue, :collect}}

  defp done(state), do: {:noreply, state}

  # A timer of the core's went off: it is not held any more.
  defp fired(state, tag), do: %{state | timers: Map.delete(state.timers, tag)}

  # Handed to the writer, in the order made: the peer never writes to the
  # socket itself.
  defp effect({:send, _envelope, bytes}, %{writer: writer} = state) when writer != nil do
    send(writer, {:write, bytes})
    state
  end

  defp effect({:send, _envelope, _bytes}, state), do: state

  # Said to itself, so the connection ends after what is being handled.
  defp effect(:outbox_over, state) do
    send(self(), {:hermetic_outbox_over, state.transport})
    state
  end

  defp effect({:reply, from, answer}, state) do
    GenServer.reply(from, answer)
    state
  end

  defp effect({:start_timer, tag, ms}, state),
    do: %{state | timers: Map.put(state.timers, tag, Process.send_after(self(), tag, ms))}

  defp effect({:cancel_timer, tag}, state) do
    case Map.pop(state.timers, tag) do
      {nil, _} ->
        state

      {timer, timers} ->
        Process.cancel_timer(timer)
        %{state | timers: timers}
    end
  end

  defp effect({:monitor, tag, pid}, state) do
    mref = Process.monitor(pid)
    %{state | monitors: Map.put(state.monitors, mref, tag), tags: Map.put(state.tags, tag, mref)}
  end

  defp effect({:demonitor, tag}, state) do
    case Map.pop(state.tags, tag) do
      {nil, _} ->
        state

      {mref, tags} ->
        Process.demonitor(mref, [:flush])
        %{state | tags: tags, monitors: Map.delete(state.monitors, mref)}
    end
  end

  defp effect({:start_handler, handler, ref, entry, message}, state) do
    pid = answer(state, ref, entry, message)

    %{
      state
      | handlers: Map.put(state.handlers, pid, handler),
        pids: Map.put(state.pids, handler, pid)
    }
  end

  # It is forgotten when it has gone (its :DOWN).
  defp effect({:kill_handler, handler}, state) do
    case state.pids do
      %{^handler => pid} -> Process.exit(pid, :kill)
      _ -> :ok
    end

    state
  end

  defp effect({:inbox, {:cast, seq, message}}, state) do
    {name, args} = split(message)
    meta = Hermetic.Telemetry.handler_meta(state.core)
    send(state.inbox, {:cast, seq, name, args, peer(state), meta})
    state
  end

  defp effect({:inbox, {:skip, seq}}, state) do
    send(state.inbox, {:skip, seq})
    state
  end

  defp effect({:tell, pids, what}, state) do
    for pid <- pids, do: send(pid, {:hermetic, self(), what})
    state
  end

  defp effect(:dial, state), do: connect(state)
  defp effect({:handshake, t}, state), do: handshake_server(state, t)

  # The link is this peer's: told the handshake is over, and asked for
  # its first frame.
  defp effect(:arm, state) do
    with :ok <- Transport.handshaken(state.transport, state.opts),
         :ok <- Transport.next(state.transport) do
      follow(state, {:armed, now()})
    else
      {:error, reason} -> follow(state, {:link_down, reason})
    end
  end

  defp effect(:open, state) do
    me = self()
    router = state.core.router
    t = state.transport
    # Reaped with the handlers: a replaced connection's casts stop too.
    {inbox, _ref} = helper(state, :inbox, fn :go -> inbox(router, me) end)
    go(inbox, :go)
    # Not reaped on :reap: it still has to get :replaced out.
    {writer, _ref} = helper(state, :writer, fn :go -> writer(t, me, 0) end)
    go(writer, :go)
    %{state | inbox: inbox, writer: writer}
  end

  # The writer alone: for a connection that never came up, and has one
  # frame to say (:replaced).
  defp effect(:open_writer, state) do
    me = self()
    t = state.transport
    {writer, _ref} = helper(state, :writer, fn :go -> writer(t, me, 0) end)
    go(writer, :go)
    %{state | writer: writer}
  end

  # The client has said :here: the listener is asked for this
  # connection's id, and whoever held it is replaced.
  # It is asked and not waited on: the answer is a message
  # (handle_info/2), so a peer whose listener is busy, or going, still
  # hears everything else, its own stop included.
  defp effect(:register, state) do
    case Keyword.get(state.opts, :listener) do
      nil ->
        follow(state, {:registered, :ok, now()})

      listener ->
        request = {:register, state.core.id, self(), state.reaper, state.arrival}
        %{state | registering: :gen_server.send_request(listener, request)}
    end
  end

  # A dial this client no longer waits for. Its exit is flushed: the
  # core has already been told the dial is over.
  defp effect(:kill_connector, %{connector: nil} = state), do: state

  defp effect(:kill_connector, %{connector: pid} = state) do
    Process.exit(pid, :kill)
    %{state | connector: nil}
  end

  defp effect(:close, state) do
    if state.transport, do: Transport.close(state.transport)
    %{state | transport: nil}
  end

  defp effect(:kill_inbox, state) do
    if state.inbox, do: Process.exit(state.inbox, :kill)
    %{state | inbox: nil}
  end

  defp effect(:kill_writer, state) do
    if state.writer, do: Process.exit(state.writer, :kill)
    %{state | writer: nil}
  end

  # The socket can be gone by now: a send that timed out while the frame
  # was handled closed it.
  defp effect({:read_next, big?}, state) do
    case Transport.next(state.transport) do
      :ok -> %{state | collect: big?}
      {:error, reason} -> follow(state, {:link_down, reason})
    end
  end

  # The proof that this connection was replaced is made, and checked,
  # with the secret, which stays here (Hermetic.Handshake).
  defp effect({:verify_replaced, mac}, state) do
    proven? = Handshake.replaced?(secret(state), state.transcript, mac)
    follow(state, {:replaced_verified, proven?})
  end

  defp effect(:prove_replaced, state) do
    frame = Handshake.replaced_frame(secret(state), state.transcript)
    follow(state, {:replaced_proof, frame})
  end

  defp effect({:log, :debug, text}, state) do
    Logger.debug(text)
    state
  end

  defp effect({:log, :warning, text}, state) do
    Logger.warning(text)
    state
  end

  defp effect({:log, :error, text}, state) do
    Logger.error(text)
    state
  end

  defp effect({:telemetry, event, meta, args}, state) do
    apply(Hermetic.Telemetry, event, [meta | args])
    state
  end

  defp effect(:stop_soon, state) do
    send(self(), :stop)
    state
  end

  defp effect({:stop, reason}, state), do: %{state | stop: {reason}}

  # Calls being answered, given until `ms` from now to finish.
  defp effect({:drain, ms}, state), do: drain(state, now() + ms)

  # Waits, up to `ms`, until the writer has written everything handed to
  # it so far: it takes its messages in order.
  defp effect({:flush, _ms}, %{writer: nil} = state), do: state

  defp effect({:flush, ms}, %{writer: writer} = state) do
    ref = make_ref()
    send(writer, {:flush, ref})

    receive do
      {:flushed, ^writer, ^ref} -> state
      {:hermetic_send_failed, _t, _reason} -> state
    after
      ms -> state
    end
  end

  defp drain(state, by) do
    running =
      for {handler, _} <- Running.handlers(state.core.running),
          into: %{},
          do: {Map.fetch!(state.pids, handler), handler}

    if map_size(running) == 0 do
      follow(state, :drained)
    else
      receive do
        {:answer, pid, frame, complaint} when is_map_key(running, pid) ->
          state
          |> step({:answer, Map.fetch!(running, pid), frame, complaint})
          |> drain(by)

        {:DOWN, _mref, :process, pid, _reason} when is_map_key(running, pid) ->
          state
          |> step({:handler_down, Map.fetch!(running, pid)})
          |> drain(by)
      after
        max(by - now(), 0) -> follow(state, :drained)
      end
    end
  end

  # ---- the handshake (Hermetic.Handshake) ----
  #
  # Not in the core: dialing, TLS and the handshake's proofs need the
  # socket and the secret, and run in a process of their own, so this one
  # hears its supervisor, and the deadline, however slow the other side.
  # The core hears how it went.

  @impl true
  def handle_continue(:start, state), do: done(step(state, :start))

  # A big frame was handled: what it held goes now, not at some later
  # collection (a peer that is then idle may not have one for a long time).
  def handle_continue(:collect, state) do
    :erlang.garbage_collect()
    {:noreply, state}
  end

  # Dialing and the handshake happen in a process of their own, so this
  # peer answers `info`, `monitor` and `call` (with :disconnected) however
  # long a dead network takes to fail. The socket is handed over when the
  # handshake is done.
  defp connect(state) do
    me = self()
    opts = state.opts
    contract = state.contract
    hello = state.hello
    instance = state.instance

    {pid, _ref} =
      helper(state, :helper, fn :go ->
        # Its authenticate's process is linked to it (bound/2); the exit
        # of one that ends or is stopped is only a message here.
        Process.flag(:trap_exit, true)

        case handshake(bound(opts, self()), contract, hello, instance) do
          {:ok, t, done} ->
            # The peer may have stopped while this dialed; then the socket
            # has nowhere to go.
            case Transport.give(t, me) do
              :ok ->
                send(me, {:connected, self(), t, done})

              {:error, reason} ->
                Transport.close(t)
                send(me, {:not_connected, self(), {:handover, reason}})
            end

          {:error, reason} ->
            send(me, {:not_connected, self(), reason})
        end
      end)

    go(pid, :go)
    %{state | connector: pid}
  end

  # The client's side: dial, then the handshake, which closes the socket
  # whenever it fails.
  defp handshake(opts, contract, hello, instance) do
    kind = Transport.kind(opts)
    timeout = Keyword.get(opts, :connect_timeout, @connect_ms)
    host = Keyword.get(opts, :host)
    port = Keyword.get(opts, :port)

    with {:ok, t} <- Transport.connect(kind, host, port, opts, timeout),
         {:ok, done} <- Handshake.client(t, opts, contract, hello, instance),
         do: {:ok, t, done}
  end

  # `authenticate:` runs in a process of its own (Hermetic.Callback), which
  # nothing stops if the process that waits on it is killed. Linked to
  # that one, it goes with it.
  defp bound(opts, owner) do
    case Keyword.get(opts, :authenticate) do
      nil -> opts
      fun -> Keyword.put(opts, :authenticate, bound_fun(fun, owner))
    end
  end

  # Linking to one already gone sends this an exit it doesn't trap: it
  # ends there.
  defp bound_fun(fun, owner) when is_function(fun, 2) do
    fn hello, identity ->
      Process.link(owner)
      fun.(hello, identity)
    end
  end

  defp bound_fun(fun, owner) when is_function(fun, 1) do
    fn hello ->
      Process.link(owner)
      fun.(hello)
    end
  end

  defp bound_fun(other, _owner), do: other

  # The server's side, given the socket: TLS, then the handshake, in a
  # process of its own that hands the socket back when it is done. The
  # handshake sends no refusal itself: it says which, and that process
  # sends it and closes; the core tells :telemetry, and ends.
  defp handshake_server(state, t) do
    me = self()
    opts = state.opts
    contract = state.contract
    hello = state.hello

    {pid, _ref} =
      helper(state, :helper, fn t ->
        Process.flag(:trap_exit, true)
        send(me, {:handshaken, self(), shake(me, t, opts, contract, hello)})
      end)

    case Transport.give(t, pid) do
      :ok ->
        go(pid, t)
        %{state | handshaker: pid}

      {:error, _} ->
        Transport.close(t)
        Process.exit(pid, :kill)
        follow(state, :stop)
    end
  end

  defp shake(peer, t, opts, contract, hello) do
    with {:ok, t} <- Transport.handshake(t, @hello_ms),
         :ok <- Transport.handshaking(t, opts) do
      callbacks = %{
        authenticate: &authenticate(bound(opts, self()), t, &1),
        admit: &admit(opts, peer, &1, &2)
      }

      case Handshake.server(t, opts, contract, hello, callbacks) do
        {:ok, done} ->
          case Transport.give(t, peer) do
            :ok ->
              {:ok, t, done}

            {:error, reason} ->
              Transport.close(t)
              {:error, reason}
          end

        {:refuse, frame, reason} ->
          Transport.send(t, Codec.encode(frame))
          Transport.close(t)
          {:refused, reason}

        {:error, reason} ->
          Transport.close(t)
          {:error, reason}
      end
    else
      {:error, reason} ->
        Transport.close(t)
        {:error, reason}
    end
  end

  # Run with a time limit, in a process of its own: a slow authenticate
  # refuses the client, and is stopped, instead of holding this slot. One
  # that raises refuses the client too; it doesn't crash this.
  defp authenticate(opts, t, hello) do
    case Keyword.get(opts, :authenticate) do
      nil ->
        {:ok, {:ok, make_ref()}}

      fun ->
        fun
        |> Hermetic.Callback.identified(t, opts)
        |> Hermetic.Callback.run(hello, Hermetic.Callback.timeout(opts), "authenticate")
    end
    |> case do
      {:ok, {:ok, id}} -> {:ok, id, %{}}
      {:ok, {:ok, id, assigns}} -> {:ok, id, assigns}
      _ -> {:error, :not_allowed}
    end
  end

  # Asked before :ready: whether this run may come in under `id` (one
  # the listener has replaced may not). Nothing is registered by it. The
  # listener can be stopping while this handshake finishes; then the
  # client is turned away.
  defp admit(opts, peer, id, instance), do: ask(opts, {:check, id, peer, instance})

  defp ask(opts, request) do
    case Keyword.get(opts, :listener) do
      nil ->
        :ok

      listener ->
        try do
          GenServer.call(listener, request)
        catch
          :exit, _ -> {:error, :closing}
        end
    end
  end

  # ---- the API, from this side ----

  @impl true
  def handle_call({:monitor, pid}, from, state), do: done(step(state, {:watch, from, pid}))

  def handle_call(:info, _from, state) do
    info = Map.put(Core.info(state.core, now()), :link, Transport.kind(state.opts))
    {:reply, info, state}
  end

  # A call, a cast or a sync: the core answers it (`{:reply, from, _}`),
  # now or when its answer comes.
  def handle_call(request, from, state),
    do: done(step(state, {:request, from, request, now()}))

  # Crash reports and :sys.get_status show the state, the last message
  # and the reason; none of them the secret or the identity's key. The
  # secret never travels in a message of Hermetic's (a handshake says
  # which secret by its place in the list), and whatever else might carry
  # it (a reason that quotes the options, say) is scrubbed here too: any
  # `secret:` or `identity:` in it, and any of the secrets' bytes.
  @impl true
  def format_status(status) do
    hidden =
      case status do
        %{state: %{opts: opts}} when is_list(opts) -> hidden(opts)
        _ -> []
      end

    Map.new(status, fn
      {:state, %{} = state} -> {:state, %{scrub(state, hidden) | secret: :redacted}}
      {key, value} when key in [:message, :reason, :log, :queue] -> {key, scrub(value, hidden)}
      other -> other
    end)
  end

  @secret_keys [:secret, :identity]

  defp hidden(opts) do
    secrets =
      case Keyword.get(opts, :secret) do
        list when is_list(list) -> list
        secret -> [secret]
      end

    key =
      case Keyword.get(opts, :identity) do
        %{key: key} -> [key]
        _ -> []
      end

    for value <- secrets ++ key, is_binary(value), do: value
  end

  defp scrub(binary, hidden) when is_binary(binary),
    do: if(binary in hidden, do: :redacted, else: binary)

  defp scrub({key, _value}, _hidden) when key in @secret_keys, do: {key, :redacted}

  defp scrub(tuple, hidden) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub(&1, hidden)) |> List.to_tuple()

  defp scrub([head | tail], hidden), do: [scrub(head, hidden) | scrub(tail, hidden)]

  defp scrub(map, hidden) when is_map(map) and not is_struct(map, Hermetic.Sealed),
    do:
      :maps.map(
        fn
          key, _value when key in @secret_keys -> :redacted
          :__struct__, struct -> struct
          _key, value -> scrub(value, hidden)
        end,
        map
      )

  defp scrub(other, _hidden), do: other

  # However this peer ends, whoever watches it hears so, and every
  # process of its goes with it (a `:normal` exit doesn't take linked
  # processes along), before this returns. What is said and stopped, and
  # in which order, is the core's (`{:terminate, reason}`): stopped in
  # order, calls being answered get shutdown_grace to finish, and their
  # answers go.
  @impl true
  def terminate(reason, state) do
    for pid <- [state.connector, state.handshaker], pid != nil, do: Process.exit(pid, :kill)

    mine = [state.connector, state.handshaker, state.inbox, state.writer]
    state = step(state, {:terminate, reason})
    # Each of them killed, or ending on its own having answered.
    gone(mine ++ Map.keys(state.handlers))
    # What was asked and not yet taken never left: each is told so.
    unsent(state)
    # Nothing left for it to reap.
    Process.exit(state.reaper, :kill)
    gone([state.reaper])
    :ok
  end

  # Calls, casts and syncs still in the mailbox as this peer ends: the
  # core, stopped, answers each `{:error, :disconnected}`.
  defp unsent(state) do
    receive do
      {:"$gen_call", from, {kind, _, _} = request} when kind in [:call, :cast] ->
        unsent(step(state, {:request, from, request, now()}))

      {:"$gen_call", from, {:sync, _} = request} ->
        unsent(step(state, {:request, from, request, now()}))
    after
      0 -> :ok
    end
  end

  # Each of these killed already: wait until it has gone.
  defp gone(pids) do
    for pid <- pids, pid != nil do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    :ok
  end

  # ---- what arrives: each message is an event for the core ----

  # The listener's answer to :register, or word that it has gone, comes
  # among the rest.
  @impl true
  def handle_info(message, %{registering: request} = state) when request != nil do
    case :gen_server.check_response(message, request) do
      {:reply, result} -> registered(state, result)
      {:error, _gone} -> registered(state, {:error, :closing})
      :no_reply -> info(message, state)
    end
  end

  def handle_info(message, state), do: info(message, state)

  defp registered(state, result),
    do: done(step(%{state | registering: nil}, {:registered, result, now()}))

  defp info(:connect, state), do: state |> fired(:connect) |> step(:connect) |> done()

  defp info({:connected, pid, t, done}, %{connector: pid} = state) do
    state = %{
      state
      | connector: nil,
        transport: t,
        transcript: done.transcript,
        secret: done.secret
    }

    done(step(state, {:connected, done}))
  end

  defp info({:not_connected, pid, reason}, %{connector: pid} = state),
    do: done(step(%{state | connector: nil}, {:not_connected, reason}))

  # From a connector this peer no longer waits for.
  defp info({:connected, _pid, t, _done}, state) do
    Transport.close(t)
    {:noreply, state}
  end

  defp info(:stop, state), do: state |> fired(:stop) |> step(:stop) |> done()

  # The socket, from the acceptor.
  defp info({:hermetic_go, t}, state), do: done(step(state, {:accepted, t}))

  defp info({:handshaken, pid, result}, %{handshaker: pid} = state) do
    state = %{state | handshaker: nil}

    case result do
      {:ok, t, done} ->
        state = %{
          state
          | transport: t,
            transcript: done.transcript,
            secret: done.secret,
            arrival: done.instance
        }

        done(step(state, {:handshaken, {:ok, done}}))

      other ->
        done(step(state, {:handshaken, other}))
    end
  end

  defp info(:handshake_timeout, state),
    do: state |> fired(:handshake_timeout) |> step(:handshake_timeout) |> done()

  # From the listener: a newer connection has this one's identity.
  defp info(:replaced, state), do: done(step(state, :replaced))

  # From the listener: another connection under this one's id said :here
  # while this one was arriving.
  defp info(:overtaken, state), do: done(step(state, :overtaken))

  defp info(:heartbeat, state),
    do: state |> fired(:heartbeat) |> step({:heartbeat, now()}) |> done()

  defp info({timeout, _} = tag, state)
       when timeout in [:call_timeout, :sync_timeout, :handler_timeout],
       do: state |> fired(tag) |> step(tag) |> done()

  # Which cast it is in is the inbox's to say.
  defp info({:cast_timeout, clock} = tag, state) do
    name =
      case state.inbox && Process.info(state.inbox, :dictionary) do
        {:dictionary, dictionary} -> Keyword.get(dictionary, :hermetic_cast)
        _ -> nil
      end

    state |> fired(tag) |> step({:cast_timeout, clock, name}) |> done()
  end

  defp info({:handled, inbox, seq, complaint}, %{inbox: inbox} = state),
    do: done(step(state, {:handled, seq, complaint}))

  defp info({:handled, _inbox, _seq, _complaint}, state), do: {:noreply, state}

  defp info({:answer, pid, frame, complaint}, state) do
    case state.handlers do
      %{^pid => handler} -> done(step(state, {:answer, handler, frame, complaint}))
      _ -> {:noreply, state}
    end
  end

  defp info({:hermetic_send_failed, t, reason}, %{transport: t} = state),
    do: done(step(state, {:send_failed, reason}))

  defp info({:hermetic_send_failed, _t, _reason}, state), do: {:noreply, state}

  defp info({:written, writer, bytes}, %{writer: writer} = state),
    do: done(step(state, {:written, bytes}))

  defp info({:written, _writer, _bytes}, state), do: {:noreply, state}
  defp info({:flushed, _writer, _ref}, state), do: {:noreply, state}

  defp info({:hermetic_outbox_over, t}, %{transport: t} = state),
    do: done(step(state, :outbox_over))

  defp info({:hermetic_outbox_over, _t}, state), do: {:noreply, state}

  # A connector says how it went before it ends, and that is taken first.
  # One still waited for when it ends said nothing, however it ended: dial
  # again, or this client would wait for it forever.
  defp info({:DOWN, _mref, :process, pid, reason}, %{connector: pid} = state),
    do: done(step(%{state | connector: nil}, {:not_connected, reason}))

  defp info({:DOWN, _mref, :process, pid, _reason}, %{handshaker: pid} = state),
    do: done(step(%{state | handshaker: nil}, :handshaker_down))

  defp info({:DOWN, mref, :process, _pid, reason}, %{reaper_ref: mref} = state),
    do: done(step(state, {:reaper_down, reason}))

  # Someone the core asked to have watched (a watcher, or the caller of a
  # call or a sync), or a handler.
  defp info({:DOWN, mref, :process, pid, _reason}, state) do
    case state do
      %{monitors: %{^mref => tag}} ->
        state = %{
          state
          | monitors: Map.delete(state.monitors, mref),
            tags: Map.delete(state.tags, tag)
        }

        done(step(state, {:gone, tag}))

      %{handlers: %{^pid => handler}} ->
        state = %{
          state
          | handlers: Map.delete(state.handlers, pid),
            pids: Map.delete(state.pids, handler)
        }

        done(step(state, {:handler_down, handler}))

      _ ->
        {:noreply, state}
    end
  end

  # The inbox ended: `:kill_inbox` forgets the inbox before killing it, so
  # this is only ever one that ended on its own, or was stopped by the
  # reaper because another connection took this one's identity.
  defp info({:EXIT, pid, reason}, %{inbox: pid} = state) when pid != nil,
    do: done(step(state, {:inbox_exit, reason}))

  defp info({:EXIT, pid, reason}, %{writer: pid} = state) when pid != nil,
    do: done(step(state, {:writer_exit, reason}))

  defp info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # Anything else is the link's, if there is one: a frame, or its end.
  defp info(message, %{transport: t} = state) when t != nil do
    case Transport.classify(t, message) do
      {:data, data} -> done(step(state, {:data, data, now()}))
      :closed -> done(step(state, {:link_down, :closed}))
      {:error, reason} -> done(step(state, {:link_down, reason}))
      :other -> {:noreply, state}
    end
  end

  defp info(_message, state), do: {:noreply, state}

  # Answer one call in a process of its own (helper/3); it sends the frame
  # back here.
  defp answer(state, ref, entry, message) do
    me = self()
    router = state.core.router
    peer = peer(state)
    meta = Hermetic.Telemetry.handler_meta(state.core)
    {name, args} = split(message)

    # What went wrong, if anything, goes back with the answer, and the
    # core says what to log of it: the other side decides how often a
    # handler fails, so only the first on a connection is logged.
    {pid, _mref} =
      helper(state, :handler, fn :go ->
        {frame, complaint} =
          try do
            reply =
              Hermetic.Telemetry.handler(meta, :call, name, fn ->
                Router.dispatch(router, name, args, peer)
              end)

            case Codec.reply(entry, reply) do
              :ok -> {{:reply, ref, reply}, nil}
              {:error, reason} -> {{:fail, ref, :bad_reply}, {:call, name, :bad_reply, reason}}
            end
          catch
            kind, reason ->
              {{:fail, ref, :raised}, {:call, name, :raised, {kind, reason, __STACKTRACE__}}}
          end

        send(me, {:answer, self(), frame, complaint})
      end)

    go(pid, :go)
    pid
  end

  # A process of this peer's (a call's handler, the inbox, the connector,
  # the handshake): linked and monitored, and told of to the reaper before
  # it runs anything. It waits for go/2, sent only after that, and doesn't
  # trap exits while it waits: a peer killed in between takes it by the
  # link. See "Its processes" in the moduledoc.
  defp helper(state, kind, fun) do
    {pid, mref} =
      :erlang.spawn_opt(
        fn ->
          receive do
            {:hermetic_go, arg} -> fun.(arg)
          end
        end,
        [:link, :monitor]
      )

    send(state.reaper, {kind, pid})
    {pid, mref}
  end

  defp go(pid, arg), do: send(pid, {:hermetic_go, arg})

  # Kills this peer's processes when it goes, however it goes. Links do
  # that too, except for one that traps exits, and for a peer that ends
  # normally (or is killed: a link then says :killed, which one that traps
  # takes as a message); this is for those.
  #
  # It and the inbox wait in a loop of their own. Each turn of it is a
  # call by module name (`__MODULE__.reap/2`), so it runs the newest code
  # loaded, and when there is nothing to do it hibernates, which leaves it
  # holding no code at all: loading this module again, twice, purges the
  # old code without killing it (a process waiting in a `receive` in code
  # that is purged is killed with it).
  defp reaper(peer) do
    spawn(fn ->
      ref = Process.monitor(peer)
      __MODULE__.reap(ref, %{})
    end)
  end

  @doc false
  @spec reap(reference(), %{optional(pid()) => :handler | :inbox | :writer | :helper}) :: :ok
  def reap(ref, helpers) do
    receive do
      {kind, pid} when kind in [:handler, :inbox, :writer, :helper] ->
        Process.monitor(pid)
        __MODULE__.reap(ref, Map.put(helpers, pid, kind))

      # The connection was replaced: its handlers go now, even if the
      # peer is too busy (stuck in a send) to hear it was. Its inbox is
      # stopped saying why, so the peer, hearing it ended, says
      # `:replaced` to the client first (see handle_info/2).
      :reap ->
        for {pid, kind} <- helpers do
          case kind do
            :handler -> Process.exit(pid, :kill)
            :inbox -> Process.exit(pid, {:shutdown, :replaced})
            # It has :replaced still to write.
            :writer -> :ok
            :helper -> :ok
          end
        end

        __MODULE__.reap(ref, helpers)

      {:DOWN, ^ref, :process, _, _} ->
        Enum.each(Map.keys(helpers), &Process.exit(&1, :kill))

      {:DOWN, _, :process, pid, _} ->
        __MODULE__.reap(ref, Map.delete(helpers, pid))

      _other ->
        __MODULE__.reap(ref, helpers)
    after
      0 -> :erlang.hibernate(__MODULE__, :reap, [ref, helpers])
    end
  end

  # Casts, one at a time, in order. Like the reaper, it loops by module
  # name and hibernates when there is nothing to do, so it survives the
  # module being loaded again, and an idle one holds no cast it handled.
  # What went wrong in a handler goes back to the peer, which logs it
  # (complain/2).
  @doc false
  @spec inbox(module(), pid()) :: no_return()
  def inbox(router, owner) do
    receive do
      {:skip, seq} ->
        send(owner, {:handled, self(), seq, nil})

      {:cast, seq, name, args, peer, meta} ->
        # Which cast it is in, for the peer to say if it runs too long.
        Process.put(:hermetic_cast, name)

        complaint =
          try do
            Hermetic.Telemetry.handler(meta, :cast, name, fn ->
              Router.dispatch(router, name, args, peer)
            end)

            nil
          catch
            kind, reason -> {:cast, name, :raised, {kind, reason, __STACKTRACE__}}
          end

        # Handled, however it ended: the handler ran to its end.
        send(owner, {:handled, self(), seq, complaint})

      _other ->
        :ok
    after
      0 -> :erlang.hibernate(__MODULE__, :inbox, [router, owner])
    end

    __MODULE__.inbox(router, owner)
  end

  # The connection's writer: frames, in the order handed over, to the
  # socket, so the peer never waits on a write and keeps reading. It says
  # how far it has got (`{:written, self(), bytes}`) every @report_bytes
  # and whenever it runs out; a write that fails (the socket closed, or
  # `send_timeout:` passed, which closes it) is said as the peer's own
  # writes once were, and it ends. Like the inbox, it loops by module name
  # and hibernates when there is nothing to do.
  @doc false
  @spec writer(Transport.t(), pid(), non_neg_integer()) :: :ok
  def writer(t, owner, done) do
    receive do
      {:write, bytes} ->
        case Transport.send(t, bytes) do
          :ok ->
            done = done + byte_size(bytes)

            if done >= @report_bytes do
              send(owner, {:written, self(), done})
              __MODULE__.writer(t, owner, 0)
            else
              __MODULE__.writer(t, owner, done)
            end

          {:error, reason} ->
            send(owner, {:hermetic_send_failed, t, reason})
            :ok
        end

      {:flush, ref} ->
        if done > 0, do: send(owner, {:written, self(), done})
        send(owner, {:flushed, self(), ref})
        __MODULE__.writer(t, owner, 0)
    after
      0 ->
        if done > 0, do: send(owner, {:written, self(), done})
        :erlang.hibernate(__MODULE__, :writer, [t, owner, 0])
    end
  end

  # ---- helpers ----

  defp split(name) when is_atom(name), do: {name, []}
  defp split(tuple), do: {elem(tuple, 0), tuple |> Tuple.to_list() |> tl()}

  defp peer(%{core: core}),
    do: %{id: core.id, hello: core.their_hello, assigns: core.assigns, pid: self()}

  # The secret this connection was proven with, by its place in `secret:`.
  defp secret(state), do: Enum.at(Handshake.secrets(state.opts), state.secret || 0)

  defp now, do: System.monotonic_time(:millisecond)
end
