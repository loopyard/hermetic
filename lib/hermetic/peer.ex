defmodule Hermetic.Peer do
  @moduledoc """
  One end of one connection: the process you `call`, `cast` and `monitor`.

  A client peer dials, says hello, and when the connection drops dials
  again, waiting longer each time with some randomness, for as long as it
  runs. A server peer is started by `Hermetic.Listener` for each
  connection it accepts, and ends when the connection does.

  ## On the wire

  The handshake, its frames and its proofs are `Hermetic.Handshake`'s.
  Once it is done:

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

  A server's handshake (TLS, hello, proof, `authenticate:`) is held to
  `handshake_timeout:` (10 s) in all, counted from when the connection
  was accepted; past it the connection is closed.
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

  alias Hermetic.{Calls, Casts, Codec, Handshake, Outbox, Router, Running, Transport}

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
      max_cast_bytes: Keyword.get(opts, :max_cast_bytes, @cast_bytes),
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

    # Never more slots for handshakes than for peers: each is a peer.
    %{limits | max_handshakes: min(limits.max_handshakes, Keyword.get(opts, :max_peers, 1_000))}
  end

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

    state = %{
      limits: limits,
      # A server's handshake, in a process of its own, and the deadline
      # it must be done by.
      handshaker: nil,
      deadline: nil,
      # The size of the frame being taken, as it came: a cast's bytes, for
      # its window (Hermetic.Casts).
      frame_bytes: 0,
      # Replaced, and waiting for the client to close (replaced/1).
      lingering: false,
      role: role,
      name: contract.__hermetic__(:name),
      contract: contract,
      shared: nil,
      # What this connection's handshake covered, for the one frame after
      # it that is proven: :replaced.
      transcript: nil,
      # Messages refused on this connection (see refused/3), and handlers
      # of this side's that failed on it (see complain/2).
      refusals: 0,
      failures: 0,
      # Which secret this connection was proven with: its place in
      # `secret:` (a list may hold several), never the secret itself.
      secret: nil,
      router: Keyword.get(opts, :router),
      hello: hello,
      their_hello: nil,
      id: nil,
      assigns: Keyword.get(opts, :assigns, %{}),
      transport: nil,
      status: :down,
      # The calls this side waits on (Hermetic.Calls): who asked each is
      # the monitor on its caller, and what is kept is {from, entry, timer,
      # started}.
      calls: Calls.new(Keyword.get(opts, :max_waiting, 10_000)),
      # The other side's calls this side is answering (Hermetic.Running):
      # what is kept for each is {deadline timer, message name, whether
      # its caller is told when the deadline passes}.
      running: Running.new(Keyword.get(opts, :max_calls, 100)),
      # The cast being handled, while one is: {seq, timer ref}, its time
      # limit running (`cast_timeout:`).
      cast_clock: nil,
      watchers: %{},
      inbox: nil,
      # The connection's writer, and what was handed to it and not yet
      # written (Hermetic.Outbox).
      writer: nil,
      outbox: nil,
      # Casts on this connection, each way (Hermetic.Casts), and who waits
      # for theirs to be acknowledged (sync/2).
      sending: nil,
      receiving: nil,
      # Callers waiting in sync/2, by the monitor on each: {from, seq,
      # timer}. Each is dropped when it is answered, when its time is up,
      # or when it goes; no more than `max_waiting:` wait at once.
      syncs: %{},
      last_heard: now(),
      # When this connection came up, and how many dials have failed since
      # the backoff last started again (Hermetic.Backoff).
      up_at: nil,
      attempt: 0,
      connector: nil,
      reaper: nil,
      reaper_ref: nil,
      # Which run of this client a connection is from, so a listener can
      # turn away one it has replaced if it ever comes back.
      instance: :crypto.strong_rand_bytes(16),
      opts: opts
    }

    if role == :client do
      kind = Transport.kind(opts)

      case kind do
        :memory -> Transport.option!(opts, :address)
        :local -> Transport.option!(opts, :path)
        _ -> Transport.option!(opts, :host) && Transport.option!(opts, :port)
      end

      Hermetic.Transport.private!(kind, opts[:host], opts, :client)
    end

    Process.flag(:trap_exit, true)
    # Watched: without it, nothing stops this peer's processes if it is
    # killed, so a peer whose reaper is gone stops too.
    reaper = reaper(self())
    state = %{state | reaper: reaper, reaper_ref: Process.monitor(reaper)}
    schedule_heartbeat(state)

    case state.role do
      :client -> {:ok, state, {:continue, :connect}}
      :server -> {:ok, state, {:continue, :welcome}}
    end
  end

  # ---- the handshake (Hermetic.Handshake) ----

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  # A big frame was handled: what it held goes now, not at some later
  # collection (a peer that is then idle may not have one for a long time).
  def handle_continue(:collect, state) do
    :erlang.garbage_collect()
    {:noreply, state}
  end

  # A server peer waits for its socket, and has until the deadline to be
  # up. Its handshake runs in a process of its own (handshake/2), so this
  # one hears its supervisor, and the deadline, however slow the client.
  def handle_continue(:welcome, state) do
    ref = make_ref()
    Process.send_after(self(), {:handshake_timeout, ref}, state.limits.handshake_timeout)
    {:noreply, %{state | deadline: ref}}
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

  defp retry(state) do
    {min, max} = Keyword.get(state.opts, :backoff, {100, 30_000})
    wait = Hermetic.Backoff.wait(state.attempt, min, max, :rand.uniform())
    Process.send_after(self(), :connect, wait)
    %{state | attempt: state.attempt + 1}
  end

  # The server's side, given the socket: TLS, then the handshake, in a
  # process of its own that hands the socket back when it is done. The
  # handshake sends no refusal itself: it says which, and that process
  # sends it and closes; this tells :telemetry, and ends.
  defp handshake_server(state, t) do
    me = self()
    opts = state.opts
    contract = state.contract
    hello = state.hello
    reaper = state.reaper

    {pid, _ref} =
      helper(state, :helper, fn t ->
        Process.flag(:trap_exit, true)
        send(me, {:handshaken, self(), shake(me, t, opts, contract, hello, reaper)})
      end)

    case Transport.give(t, pid) do
      :ok ->
        go(pid, t)
        {:noreply, %{state | handshaker: pid}}

      {:error, _} ->
        Transport.close(t)
        Process.exit(pid, :kill)
        {:stop, :normal, state}
    end
  end

  defp shake(peer, t, opts, contract, hello, reaper) do
    with {:ok, t} <- Transport.handshake(t, @hello_ms),
         :ok <- Transport.handshaking(t, opts) do
      callbacks = %{
        authenticate: &authenticate(bound(opts, self()), t, &1),
        register: &register(opts, peer, &1, reaper, &2)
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

  defp exit_soon(state) do
    send(self(), :stop)
    state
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

  # The listener can be stopping while this handshake finishes; then
  # there is nothing to register with, and the client is turned away.
  defp register(opts, peer, id, reaper, instance) do
    case Keyword.get(opts, :listener) do
      nil ->
        :ok

      listener ->
        try do
          GenServer.call(listener, {:register, id, peer, reaper, instance})
        catch
          :exit, _ -> {:error, :closing}
        end
    end
  end

  defp up(state) do
    with :ok <- Transport.handshaken(state.transport, state.opts),
         :ok <- Transport.next(state.transport) do
      went_up(state)
    else
      {:error, reason} -> down(state, reason)
    end
  end

  defp went_up(state) do
    me = self()
    router = state.router
    t = state.transport
    # Reaped with the handlers: a replaced connection's casts stop too.
    {inbox, _ref} = helper(state, :inbox, fn :go -> inbox(router, me) end)
    go(inbox, :go)
    # Not reaped on :reap: it still has to get :replaced out.
    {writer, _ref} = helper(state, :writer, fn :go -> writer(t, me, 0) end)
    go(writer, :go)

    state = %{
      state
      | status: :up,
        up_at: now(),
        last_heard: now(),
        inbox: inbox,
        writer: writer,
        outbox: Outbox.new(Keyword.get(state.opts, :max_send_queue, @send_queue)),
        receiving: Casts.receiver(own_window(state), state.limits.max_cast_bytes),
        refusals: 0,
        failures: 0
    }

    tell(state, :up)
    Hermetic.Telemetry.connection(state, :up, nil)
    state
  end

  defp down(state, reason, after_down \\ :exit) do
    if state.transport, do: Transport.close(state.transport)
    if state.inbox, do: Process.exit(state.inbox, :kill)
    # A connection replaced lingers with its writer, which gets :replaced
    # out; any other end stops it with whatever it still held.
    writer = if after_down == :linger, do: state.writer
    if state.writer && !writer, do: Process.exit(state.writer, :kill)
    stop_handlers(state)

    # Sent, and never answered: the other side may have run them.
    {waiting, calls} = Calls.ended(state.calls)

    for {_ref, mref, {from, entry, timer, started}} <- waiting do
      cancel(timer)
      Process.demonitor(mref, [:flush])
      GenServer.reply(from, {:error, :interrupted})
      Hermetic.Telemetry.call(state, entry.name, started, {:error, :interrupted})
    end

    # A client told it was replaced stops: another process holds its
    # identity now, and fighting it back would only swap them forever.
    status = if state.role == :client and reason == :replaced, do: :replaced, else: :down

    if state.status == :up do
      Logger.debug("hermetic: #{state.name}: connection ended: #{inspect(reason)}")
      hand_back(state)
      tell(state, status)
      Hermetic.Telemetry.connection(state, status, reason)
    end

    # Calls still being answered were asked on that connection; their
    # answers have nowhere to go, so their handlers are stopped. Left
    # running, a client could reconnect and start max_calls more, again
    # and again. Forgetting them also means an answer that slips out is
    # dropped, not sent on the next connection, where its ref could match
    # a different call.
    stop_clock(state)

    state = %{
      state
      | status: status,
        up_at: nil,
        transport: nil,
        calls: calls,
        running: Running.new(state.running.limit),
        cast_clock: nil,
        inbox: nil,
        writer: writer,
        outbox: if(writer, do: state.outbox),
        sending: nil,
        receiving: nil,
        syncs: %{},
        shared: nil
    }

    case {state.role, status} do
      {:client, :replaced} -> state
      {:client, :down} -> retry(state)
      {:server, _} when after_down == :linger -> state
      {:server, _} -> exit_soon(state)
    end
  end

  # ---- the API, from this side ----

  @impl true
  def handle_call({:monitor, pid}, _from, state) do
    watchers =
      if is_map_key(state.watchers, pid),
        do: state.watchers,
        else: Map.put(state.watchers, pid, Process.monitor(pid))

    send(pid, {:hermetic, self(), state.status})
    {:reply, :ok, %{state | watchers: watchers}}
  end

  def handle_call(:info, _from, state) do
    info = %{
      status: state.status,
      role: state.role,
      link: Transport.kind(state.opts),
      id: state.id,
      contract: state.contract,
      shared: shared_names(state.shared),
      hello: state.their_hello,
      pending: Calls.size(state.calls),
      running: Running.size(state.running),
      # Casts sent on this connection that the other side has not yet
      # said it handled.
      unacknowledged: if(state.sending, do: state.sending.next - state.sending.acked, else: 0),
      # Bytes handed to the writer and not yet written.
      send_queue: if(state.outbox, do: Outbox.pending(state.outbox), else: 0),
      quiet_ms: now() - state.last_heard
    }

    {:reply, info, state}
  end

  def handle_call(_request, _from, %{status: status} = state) when status != :up,
    do: {:reply, {:error, :disconnected}, state}

  # `by` is when the caller stops waiting. A request that waited in this
  # mailbox past it (behind a write to a peer that had stopped reading) is
  # not sent: its caller has been told :timeout and gone, and the other
  # side would run a call no one is waiting on.
  def handle_call({:call, message, by}, from, state) do
    left = if by == :infinity, do: :infinity, else: by - now()

    case outgoing(state, :call, message) do
      {:ok, _entry} when left != :infinity and left < 0 ->
        {:reply, {:error, :timeout}, state}

      {:ok, entry} ->
        # It carries what is left of its caller's time (nil: forever), so
        # the other side stops its handler when no one waits any more.
        with {:ok, ref} <- Calls.next(state.calls),
             frame = Codec.encode({:call, ref, message, if(left != :infinity, do: left)}),
             true <- Outbox.room?(state.outbox, byte_size(frame)) do
          state = push(state, frame)

          timer =
            if left != :infinity, do: Process.send_after(self(), {:call_timeout, ref}, left)

          # A caller that goes before its answer comes (one waiting
          # forever, say) is forgotten then, not when the connection ends.
          {caller, _tag} = from
          mref = Process.monitor(caller)
          kept = {from, entry, timer, now()}
          {:noreply, %{state | calls: Calls.asked(state.calls, ref, mref, kept)}}
        else
          # `max_waiting:` calls wait for answers already, or the writer
          # holds `max_send_queue:` bytes not yet written: not sent.
          _busy -> {:reply, {:error, :busy}, state}
        end

      {:error, :not_shared} ->
        {:reply, {:error, :not_shared}, state}

      {:error, reason} ->
        {:reply, {:error, {:invalid, reason}}, state}
    end
  end

  # Wait until every cast sent so far has been acknowledged, until `by`.
  # A caller is kept no longer than it waits: answered :timeout at `by`
  # (as a call is), and forgotten if it goes first.
  def handle_call({:sync, by}, {caller, _tag} = from, state) do
    seq = state.sending.next
    left = if by == :infinity, do: :infinity, else: by - now()

    cond do
      Casts.settled?(state.sending, seq) ->
        {:reply, :ok, state}

      left != :infinity and left <= 0 ->
        {:reply, {:error, :timeout}, state}

      map_size(state.syncs) >= Keyword.get(state.opts, :max_waiting, 10_000) ->
        {:reply, {:error, :busy}, state}

      true ->
        mref = Process.monitor(caller)
        timer = if left != :infinity, do: Process.send_after(self(), {:sync_timeout, mref}, left)
        {:noreply, %{state | syncs: Map.put(state.syncs, mref, {from, seq, timer})}}
    end
  end

  def handle_call({:cast, message, by}, _from, state) do
    late = by < now()

    case outgoing(state, :cast, message) do
      {:ok, _} when late ->
        {:reply, {:error, :timeout}, state}

      # Encoded first: what counts against the window is its size on the
      # wire, the bytes the other side will count as they come. Numbered
      # as Casts.next/2 would number it.
      {:ok, _} ->
        frame = Codec.encode({:cast, state.sending.next + 1, message})
        size = byte_size(frame)

        with {:ok, seq} <- Casts.next(state.sending, size),
             true <- Outbox.room?(state.outbox, size) do
          state = push(state, frame)
          {:reply, :ok, %{state | sending: Casts.sent(state.sending, seq, message, size)}}
        else
          # A whole window sent and not yet handled, in casts or in bytes,
          # or the writer holds `max_send_queue:` bytes not yet written:
          # nothing more is sent until the other side catches up.
          {:error, :busy} -> {:reply, {:error, :busy}, state}
          false -> {:reply, {:error, :busy}, state}
          # Bigger than the whole byte window: it could never be sent.
          {:error, :too_big} -> {:reply, {:error, {:invalid, :too_big}}, state}
        end

      {:error, :not_shared} ->
        {:reply, {:error, :not_shared}, state}

      {:error, reason} ->
        {:reply, {:error, {:invalid, reason}}, state}
    end
  end

  # What this side may send: the contract allows it, and the other side
  # shares it. A message it doesn't is `:not_shared`, and is never sent.
  defp outgoing(state, kind, message) do
    with {:ok, entry} <- Codec.message(state.contract, kind, state.role, message) do
      if shared?(state, entry.name), do: {:ok, entry}, else: {:error, :not_shared}
    end
  end

  defp incoming(state, kind, message) do
    with {:ok, entry} <- Codec.message(state.contract, kind, other(state), message) do
      if shared?(state, entry.name), do: {:ok, entry}, else: {:error, :not_shared}
    end
  end

  defp shared?(%{shared: :all}, _name), do: true
  defp shared?(%{shared: shared}, name), do: MapSet.member?(shared, name)

  defp shared_names(nil), do: nil
  defp shared_names(:all), do: :all
  defp shared_names(shared), do: shared |> MapSet.to_list() |> Enum.sort()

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
  # processes along), before this returns. Stopped in order, calls being
  # answered get shutdown_grace to finish, and their answers go.
  @impl true
  def terminate(reason, state) do
    for pid <- [state.connector, state.handshaker], pid != nil, do: Process.exit(pid, :kill)

    # Stopped in order, the answers of calls that finish go, and the
    # writer gets what it holds out (:replaced, for one that lingers),
    # within a bound.
    state = if orderly?(reason), do: state |> drain() |> flush(@flush_ms), else: state

    if state.status == :up do
      hand_back(state)
      tell(state, :down)
      Hermetic.Telemetry.connection(state, :down, reason)
    end

    if state.inbox, do: Process.exit(state.inbox, :kill)
    stop_handlers(state)
    if state.transport, do: Transport.close(state.transport)
    if state.writer, do: Process.exit(state.writer, :kill)

    handlers = for {pid, _} <- Running.handlers(state.running), do: pid
    gone([state.connector, state.handshaker, state.inbox, state.writer | handlers])
    # Nothing left for it to reap.
    Process.exit(state.reaper, :kill)
    gone([state.reaper])
    :ok
  end

  defp orderly?(reason), do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)

  # Calls being answered, given until `shutdown_grace` from now to finish.
  defp drain(state) do
    if Running.size(state.running) == 0,
      do: state,
      else: drain(state, now() + state.limits.shutdown_grace)
  end

  defp drain(%{running: %{handlers: handlers}} = state, by) when map_size(handlers) > 0 do
    receive do
      {:answer, task, frame, complaint} when is_map_key(handlers, task) ->
        {{_ref, kept}, running} = Running.finish(state.running, task)
        stop_deadline(kept)
        state = if state.status == :up, do: send_frame(state, frame), else: state
        drain(complain(%{state | running: running}, complaint), by)

      {:DOWN, _mref, :process, pid, _reason} when is_map_key(handlers, pid) ->
        {{ref, kept}, running} = Running.finish(state.running, pid)
        stop_deadline(kept)
        state = if state.status == :up, do: send_frame(state, {:fail, ref, :raised}), else: state
        drain(%{state | running: running}, by)
    after
      max(by - now(), 0) -> state
    end
  end

  defp drain(state, _by), do: state

  # Waits, up to `timeout`, until the writer has written everything handed
  # to it so far: it takes its messages in order.
  defp flush(%{writer: nil} = state, _timeout), do: state

  defp flush(%{writer: writer} = state, timeout) do
    ref = make_ref()
    send(writer, {:flush, ref})

    receive do
      {:flushed, ^writer, ^ref} -> state
      {:hermetic_send_failed, _t, _reason} -> state
    after
      timeout -> state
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

  defp stop_handlers(state) do
    for {pid, {_ref, kept}} <- Running.handlers(state.running) do
      stop_deadline(kept)
      Process.exit(pid, :kill)
    end
  end

  # ---- what arrives ----

  @impl true
  def handle_info(:connect, %{status: :down, role: :client, connector: nil} = state),
    do: {:noreply, connect(state)}

  def handle_info({:connected, pid, t, done}, %{connector: pid} = state) do
    state = %{state | connector: nil}

    {:noreply,
     up(%{
       state
       | transport: t,
         shared: done.shared,
         transcript: done.transcript,
         secret: done.secret,
         their_hello: done.their_hello,
         sending: sender(state, done.window)
     })}
  end

  # Turned away as a connection already replaced: stop, as if told so.
  def handle_info({:not_connected, pid, {:refused, :replaced}}, %{connector: pid} = state) do
    state = down(%{state | connector: nil}, :replaced)
    # down/2 tells only of a connection that was up; this one never came
    # up, but the client stops for good, and its watchers must hear it.
    tell(state, :replaced)
    Hermetic.Telemetry.connection(state, :replaced, :replaced)
    {:noreply, state}
  end

  def handle_info({:not_connected, pid, reason}, %{connector: pid} = state) do
    Logger.debug("hermetic: #{state.name}: could not connect: #{inspect(reason)}")
    {:noreply, retry(%{state | connector: nil})}
  end

  # From a connector this peer no longer waits for.
  def handle_info({:connected, _pid, t, _done}, state) do
    Transport.close(t)
    {:noreply, state}
  end

  def handle_info(:connect, state), do: {:noreply, state}

  def handle_info(:stop, state), do: {:stop, :normal, state}

  # The socket, from the acceptor: the handshake starts.
  def handle_info(
        {:hermetic_go, t},
        %{role: :server, handshaker: nil, transport: nil, deadline: deadline} = state
      )
      when deadline != nil,
      do: handshake_server(state, t)

  def handle_info({:handshaken, pid, result}, %{handshaker: pid} = state) do
    state = %{state | handshaker: nil, deadline: nil}

    case result do
      {:ok, t, done} ->
        {:noreply,
         up(%{
           state
           | transport: t,
             shared: done.shared,
             transcript: done.transcript,
             secret: done.secret,
             their_hello: done.their_hello,
             sending: sender(state, done.window),
             id: done.id,
             assigns: done.assigns
         })}

      {:refused, reason} ->
        Hermetic.Telemetry.refused(state, :hello, reason)
        {:stop, :normal, state}

      {:error, _} ->
        {:stop, :normal, state}
    end
  end

  # Not up by the deadline: the connection is closed, with whatever was
  # running its handshake (the socket is that process's: it closes too).
  def handle_info({:handshake_timeout, ref}, %{deadline: ref} = state) do
    Logger.debug("hermetic: #{state.name}: a handshake took longer than handshake_timeout")
    {:stop, :normal, state}
  end

  def handle_info({:handshake_timeout, _ref}, state), do: {:noreply, state}

  def handle_info(:replaced, state), do: {:noreply, replaced(state)}

  def handle_info({:call_timeout, ref}, state) do
    case Calls.answered(state.calls, ref) do
      {{mref, {from, entry, _timer, started}}, calls} ->
        Process.demonitor(mref, [:flush])
        GenServer.reply(from, {:error, :timeout})
        Hermetic.Telemetry.call(state, entry.name, started, {:error, :timeout})
        # No one waits for it now: its handler on the other side stops.
        {:noreply, cancel_call(%{state | calls: calls}, ref)}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info(:heartbeat, state) do
    schedule_heartbeat(state)

    cond do
      state.status != :up ->
        {:noreply, state}

      now() - state.last_heard > Keyword.get(state.opts, :dead_after, 45_000) ->
        {:noreply, down(state, :silent)}

      true ->
        state = beat(state, :ping)
        # Up for a whole heartbeat: the backoff starts again from the
        # bottom (Hermetic.Backoff.reset?/3). Counted from when it came
        # up, not from this timer, which runs from when the peer started.
        heartbeat = Keyword.get(state.opts, :heartbeat, 15_000)

        if Hermetic.Backoff.reset?(state.up_at, now(), heartbeat),
          do: {:noreply, %{state | attempt: 0}},
          else: {:noreply, state}
    end
  end

  # A caller of sync/2 whose time is up: told so, and forgotten.
  def handle_info({:sync_timeout, mref}, state) do
    case Map.pop(state.syncs, mref) do
      {nil, _} ->
        {:noreply, state}

      {{from, _seq, _timer}, syncs} ->
        Process.demonitor(mref, [:flush])
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | syncs: syncs}}
    end
  end

  # The inbox has handled a cast: say so when it is due (Hermetic.Casts).
  def handle_info({:handled, inbox, seq, complaint}, %{inbox: inbox, status: :up} = state) do
    receiving = Casts.handled(state.receiving, seq)
    state = complain(state, complaint)
    # The next cast, if it came already, starts now.
    stop_clock(state)

    state =
      if receiving.received > seq,
        do: start_clock(state, seq + 1),
        else: %{state | cast_clock: nil}

    case Casts.due(receiving) do
      {:ack, n, receiving} ->
        {:noreply, send_frame(%{state | receiving: receiving}, {:ack, n})}

      nil ->
        {:noreply, %{state | receiving: receiving}}
    end
  end

  def handle_info({:handled, _inbox, _seq, _complaint}, state), do: {:noreply, state}

  def handle_info({:answer, task, frame, complaint}, state) do
    case Running.finish(state.running, task) do
      # Cancelled, or past its deadline: no one is told.
      {nil, _} ->
        {:noreply, state}

      {{_ref, kept}, running} ->
        stop_deadline(kept)
        state = %{state | running: running}
        state = if state.status == :up, do: send_frame(state, frame), else: state
        {:noreply, complain(state, complaint)}
    end
  end

  # A handler's time is up: the caller's, or `call_timeout:`. It is
  # stopped and its slot freed. Its caller is told `:timeout` only if it
  # may still be waiting (the deadline was this side's, not the caller's):
  # to it, as to any caller, :timeout says the call may have run.
  def handle_info({:handler_timeout, pid}, state) do
    case Running.expire(state.running, pid) do
      {nil, _} ->
        {:noreply, state}

      {{ref, {_timer, name, tell?}}, running} ->
        Process.exit(pid, :kill)
        Hermetic.Telemetry.timeout(state, :call, name)

        Logger.debug(
          "hermetic: #{state.name}: a handler of #{name} ran past its deadline, and was stopped"
        )

        state = %{state | running: running}

        if tell? and state.status == :up,
          do: {:noreply, send_frame(state, {:fail, ref, :timeout})},
          else: {:noreply, state}
    end
  end

  # The cast being handled has run past `cast_timeout:`: the connection
  # ends, so a handler that is stuck is seen, not silently holding every
  # cast after it. Its sender is given back what it didn't hear handled.
  def handle_info({:cast_timeout, ref}, %{cast_clock: {_seq, ref, _timer}, status: :up} = state) do
    name =
      case Process.info(state.inbox, :dictionary) do
        {:dictionary, dictionary} -> Keyword.get(dictionary, :hermetic_cast)
        nil -> nil
      end

    Hermetic.Telemetry.timeout(state, :cast, name)

    Logger.warning(
      "hermetic: #{state.name}: a cast handler (#{inspect(name)}) ran longer than cast_timeout " <>
        "(#{cast_timeout(state)} ms); the connection is closed as :stuck"
    )

    {:noreply, down(%{state | cast_clock: nil}, :stuck)}
  end

  def handle_info({:cast_timeout, _ref}, state), do: {:noreply, state}

  # A write that failed (timed out, or the socket closed under it) ends the
  # connection it was on, and only that one.
  def handle_info({:hermetic_send_failed, t, reason}, %{transport: t} = state),
    do: {:noreply, down(state, {:send, reason})}

  def handle_info({:hermetic_send_failed, _t, _reason}, state), do: {:noreply, state}

  # The writer has got `bytes` more out.
  def handle_info({:written, writer, bytes}, %{writer: writer, outbox: outbox} = state)
      when outbox != nil,
      do: {:noreply, %{state | outbox: Outbox.written(outbox, bytes)}}

  def handle_info({:written, _writer, _bytes}, state), do: {:noreply, state}
  def handle_info({:flushed, _writer, _ref}, state), do: {:noreply, state}

  # What this side must send (answers, acknowledgements, heartbeats) has
  # piled up past twice `max_send_queue:`: the other side asks and does
  # not read the answers.
  def handle_info({:hermetic_outbox_over, t}, %{transport: t, status: :up} = state) do
    Logger.warning(
      "hermetic: #{state.name}: more than twice max_send_queue " <>
        "(#{state.outbox.limit}) waiting to be written; the other side is not reading"
    )

    {:noreply, down(state, :overloaded)}
  end

  def handle_info({:hermetic_outbox_over, _t}, state), do: {:noreply, state}

  # A connector says how it went before it ends, and that is taken first.
  # One still waited for when it ends said nothing, however it ended: dial
  # again, or this client would wait for it forever.
  def handle_info({:DOWN, _mref, :process, pid, reason}, %{connector: pid} = state) do
    Logger.debug("hermetic: #{state.name}: could not connect: #{inspect(reason)}")
    {:noreply, retry(%{state | connector: nil})}
  end

  # A handshake that ended without saying how it went: the connection is
  # over before it began.
  def handle_info({:DOWN, _mref, :process, pid, _reason}, %{handshaker: pid} = state),
    do: {:stop, :normal, %{state | handshaker: nil}}

  # The reaper is what stops this peer's processes if it is killed: one
  # that went (killed by hand, say) leaves them unguarded, so this stops.
  def handle_info({:DOWN, mref, :process, _pid, reason}, %{reaper_ref: mref} = state),
    do: {:stop, {:reaper_down, reason}, state}

  def handle_info({:DOWN, mref, :process, pid, _reason}, state) do
    cond do
      Map.get(state.watchers, pid) == mref ->
        {:noreply, %{state | watchers: Map.delete(state.watchers, pid)}}

      is_map_key(state.syncs, mref) ->
        {{_from, _seq, timer}, syncs} = Map.pop(state.syncs, mref)
        cancel(timer)
        {:noreply, %{state | syncs: syncs}}

      match?({[_ | _], _}, Calls.gone(state.calls, mref)) ->
        {:noreply, forget_caller(state, mref)}

      true ->
        handler_down(state, pid)
    end
  end

  # The inbox, stopped by the reaper because another connection took this
  # one's identity: the listener has told this peer so too, but that may
  # come after. Either way it is said first, under proof.
  def handle_info({:EXIT, pid, {:shutdown, :replaced}}, %{inbox: pid} = state) when pid != nil,
    do: {:noreply, replaced(state)}

  # The inbox handles this connection's casts; without it, the connection
  # can't go on. `down/2` forgets the inbox before killing it, so this is
  # only ever an inbox that ended on its own.
  def handle_info({:EXIT, pid, reason}, %{inbox: pid} = state) when pid != nil,
    do: {:noreply, down(state, {:inbox, reason})}

  # The writer ends only after saying its write failed, which ended the
  # connection already; one that ends otherwise takes the connection too.
  def handle_info({:EXIT, pid, reason}, %{writer: pid, status: :up} = state) when pid != nil,
    do: {:noreply, down(state, {:writer, reason})}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # Replaced, and waiting for the client to read so and close: what it
  # sends meanwhile is dropped unread.
  def handle_info(message, %{lingering: true, transport: t} = state) when t != nil do
    case Transport.classify(t, message) do
      {:data, _} ->
        case Transport.next(t) do
          :ok -> {:noreply, state}
          {:error, _} -> {:stop, :normal, state}
        end

      :other ->
        {:noreply, state}

      _closed ->
        {:stop, :normal, state}
    end
  end

  def handle_info(message, %{transport: t} = state) when t != nil do
    case Transport.classify(t, message) do
      {:data, data} ->
        state = %{state | last_heard: now(), frame_bytes: byte_size(data)}

        case Codec.decode(data) do
          {:ok, envelope} ->
            case arrived(envelope, state) do
              {:ok, state} ->
                # The socket can be gone by now: a send that timed out
                # while handling this frame closed it.
                case Transport.next(t) do
                  :ok when byte_size(data) > @big_frame ->
                    {:noreply, state, {:continue, :collect}}

                  :ok ->
                    {:noreply, state}

                  {:error, reason} ->
                    {:noreply, down(state, reason)}
                end

              {:close, reason, state} ->
                {:noreply, down(state, reason)}
            end

          {:error, reason} ->
            {:noreply, down(state, reason)}
        end

      :closed ->
        {:noreply, down(state, :closed)}

      {:error, reason} ->
        {:noreply, down(state, reason)}

      :other ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A heartbeat says how many casts its sender has sent and how far it
  # has handled ours: a cast lost on the way shows as a gap even when it
  # was the last one sent, and an acknowledgement lost is said again.
  defp arrived({beat, sent, handled}, state) when beat in [:ping, :pong] do
    with :ok <- Casts.check(state.receiving, sent),
         {:ok, state} <- acknowledged(state, handled) do
      {:ok, if(beat == :ping, do: beat(state, :pong), else: state)}
    else
      {:error, reason} -> {:close, reason, state}
    end
  end

  defp arrived({:ack, n}, state) do
    case acknowledged(state, n) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:close, reason, state}
    end
  end

  # Believed only under the server's proof over this connection's
  # handshake: it stops this client for good. Said bare, by whoever can
  # write to a plain TCP connection, it ends the connection and no more,
  # and the client dials again.
  defp arrived({:replaced, mac}, %{role: :client} = state) do
    if Handshake.replaced?(secret(state), state.transcript, mac),
      do: {:close, :replaced, state},
      else: {:close, :not_an_envelope, state}
  end

  # A call carries what is left of its caller's time, `left` (nil: its
  # caller waits forever); its handler runs no longer than that, nor than
  # `call_timeout:`. A number said before is never run again
  # (Hermetic.Running): a real peer's only grow.
  defp arrived({:call, ref, message, left}, state)
       when is_integer(ref) and (left == nil or (is_integer(left) and left >= 0)) do
    case Running.seen(state.running, ref) do
      {:ok, running} ->
        state = %{state | running: running}

        case incoming(state, :call, message) do
          {:ok, entry} when state.router != nil ->
            if Running.full?(state.running),
              do: {:ok, send_frame(state, {:fail, ref, :busy})},
              else: {:ok, run(state, ref, entry, message, left)}

          {:ok, _entry} ->
            {:ok, send_frame(state, {:fail, ref, :no_route})}

          {:error, reason} ->
            {:ok, refused(send_frame(state, {:fail, ref, :refused}), :call, reason)}
        end

      {:error, :again} ->
        {:ok, refused(send_frame(state, {:fail, ref, :refused}), :call, :said_again)}
    end
  end

  # Its caller has stopped waiting (timed out, or gone): its handler is
  # stopped and its slot freed. One not running (never, or not now) is
  # nothing to do.
  defp arrived({:cancel, ref}, state) when is_integer(ref) do
    case Running.cancel(state.running, ref) do
      {nil, _} ->
        {:ok, state}

      {{pid, kept}, running} ->
        stop_deadline(kept)
        Process.exit(pid, :kill)
        {:ok, %{state | running: running}}
    end
  end

  # Casts come numbered, and are taken only in order and within the
  # window this side gave, in casts and in bytes as the frames came
  # (Hermetic.Casts): the count alone, at `max_frame:` each, would let a
  # peer park a gigabyte here. One this side won't handle (refused by the
  # contract, or with no router) still takes its number, its bytes and
  # its turn in the inbox, so what is acknowledged stays in order.
  defp arrived({:cast, seq, message}, state) do
    case Casts.arrived(state.receiving, seq, state.frame_bytes) do
      {:ok, receiving} ->
        state = %{state | receiving: receiving}
        # The inbox has nothing before it: it is handled from now.
        state = if receiving.handled + 1 == seq, do: start_clock(state, seq), else: state

        case incoming(state, :cast, message) do
          {:ok, _entry} when state.router != nil ->
            {name, args} = split(message)
            send(state.inbox, {:cast, seq, name, args, peer(state)})
            {:ok, state}

          {:ok, _entry} ->
            send(state.inbox, {:skip, seq})
            {:ok, state}

          {:error, reason} ->
            send(state.inbox, {:skip, seq})
            {:ok, refused(state, :cast, reason)}
        end

      {:error, :overloaded} ->
        Logger.warning(
          "hermetic: #{state.name}: casts are arriving past the window it was given " <>
            "(max_casts #{own_window(state)}, max_cast_bytes #{state.limits.max_cast_bytes})"
        )

        {:close, :overloaded, state}

      {:error, :gap} ->
        Logger.warning("hermetic: #{state.name}: a cast is missing before number #{inspect(seq)}")
        {:close, :gap, state}
    end
  end

  defp arrived({kind, ref, reply}, state) when kind in [:reply, :fail] and is_integer(ref) do
    case Calls.answered(state.calls, ref) do
      {{mref, {from, entry, timer, started}}, calls} ->
        cancel(timer)
        Process.demonitor(mref, [:flush])

        answer =
          case kind do
            :reply ->
              case Codec.reply(entry, reply) do
                :ok -> {:ok, reply}
                {:error, _} -> {:error, :bad_reply}
              end

            # Only the reasons Hermetic gives: the other side can't make a
            # call look like it timed out or never left.
            # :timeout: its handler ran past the other side's call_timeout
            # and was stopped. As for a call that timed out here, it may
            # have run.
            :fail when reply in [:refused, :busy, :no_route, :raised, :bad_reply, :timeout] ->
              {:error, reply}

            :fail ->
              {:error, :failed}
          end

        GenServer.reply(from, answer)
        Hermetic.Telemetry.call(state, entry.name, started, answer)
        {:ok, %{state | calls: calls}}

      {nil, _} ->
        # Answered after it timed out here.
        {:ok, state}
    end
  end

  defp arrived(_envelope, state), do: {:close, :not_an_envelope, state}

  # Answer one call in a process of its own (helper/3); it sends the frame
  # back here.
  defp answer(state, ref, entry, message) do
    me = self()
    router = state.router
    peer = peer(state)
    {name, args} = split(message)

    # What went wrong, if anything, goes back with the answer, and the
    # peer logs it (complain/2): the other side decides how often a
    # handler fails, so only the first on a connection is logged.
    {pid, _mref} =
      helper(state, :handler, fn :go ->
        {frame, complaint} =
          try do
            reply = Router.dispatch(router, name, args, peer)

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

  # This peer was replaced by a newer connection under its id: the client
  # is told so, under proof, and the connection ends.
  #
  # The socket is not closed at once. Closed with the client's heartbeat
  # still unread here, TCP can reset the connection and the client lose
  # the frame; and a client that writes before it reads it finds the
  # socket closed, and takes that for a drop. So this side lingers,
  # reading and dropping whatever comes, until the client closes (as it
  # does on reading the frame) or @linger_ms pass.
  defp replaced(%{status: :up, role: :server} = state) do
    Logger.debug(
      "hermetic: #{state.name}: replaced by a newer connection from #{inspect(state.id)}"
    )

    state = send_frame(state, Handshake.replaced_frame(secret(state), state.transcript))
    t = state.transport
    state = down(%{state | transport: nil}, :replaced, :linger)
    Process.send_after(self(), :stop, @linger_ms)
    %{state | transport: t, lingering: true}
  end

  # Told again (by the listener and by its reaper's work, in either
  # order) while it lingers: it is already saying so.
  defp replaced(%{lingering: true} = state), do: state
  defp replaced(state), do: down(state, :replaced)

  # The caller of a call has gone: it waits for nothing, so the call is
  # forgotten. An answer that comes later is dropped, as one after a
  # timeout is.
  defp forget_caller(state, mref) do
    {theirs, calls} = Calls.gone(state.calls, mref)

    Enum.reduce(theirs, %{state | calls: calls}, fn {ref, {_from, _entry, timer, _started}},
                                                    state ->
      cancel(timer)
      cancel_call(state, ref)
    end)
  end

  # A handler that ended without answering (killed by a linked exit, say)
  # still owes its caller an answer: say it failed, now, rather than let
  # the caller wait out its timeout.
  defp handler_down(state, pid) do
    case Running.finish(state.running, pid) do
      {nil, _} ->
        {:noreply, state}

      {{ref, kept}, running} ->
        # Its answer, if it gave one, came before this, and took it out
        # of running; so it gave none, however it ended. (One stopped for
        # its deadline, or cancelled, was taken out then.)
        stop_deadline(kept)
        state = %{state | running: running}
        state = if state.status == :up, do: send_frame(state, {:fail, ref, :raised}), else: state
        {:noreply, state}
    end
  end

  # A handler of the other side's call, started with its deadline.
  defp run(state, ref, entry, message, left) do
    pid = answer(state, ref, entry, message)
    limit = Keyword.get(state.opts, :call_timeout, @call_ms)
    deadline = if left == nil, do: limit, else: min(left, limit)
    timer = Process.send_after(self(), {:handler_timeout, pid}, deadline)
    # Its caller is told at the deadline only if it is this side's: at
    # its own, it has stopped waiting.
    tell? = left == nil or limit < left
    %{state | running: Running.start(state.running, ref, pid, {timer, entry.name, tell?})}
  end

  defp stop_deadline({timer, _name, _tell?}), do: cancel(timer)

  # A call this side made that no one waits for now: the other side is
  # told, and stops its handler.
  defp cancel_call(%{status: :up} = state, ref), do: send_frame(state, {:cancel, ref})
  defp cancel_call(state, _ref), do: state

  defp cast_timeout(state), do: Keyword.get(state.opts, :cast_timeout, @cast_ms)

  defp start_clock(state, seq) do
    ref = make_ref()
    timer = Process.send_after(self(), {:cast_timeout, ref}, cast_timeout(state))
    %{state | cast_clock: {seq, ref, timer}}
  end

  defp stop_clock(%{cast_clock: {_seq, _ref, timer}}), do: cancel(timer)
  defp stop_clock(_state), do: :ok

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

      {:cast, seq, name, args, peer} ->
        # Which cast it is in, for the peer to say if it runs too long.
        Process.put(:hermetic_cast, name)

        complaint =
          try do
            Router.dispatch(router, name, args, peer)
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

  # A handler of this side's failed: the first time on a connection it is
  # logged in full, and every time it is a telemetry event. The other side
  # decides how often that is, as with refused/3.
  defp complain(state, nil), do: state

  defp complain(state, {what, name, why, detail}) do
    if state.failures == 0 do
      text =
        case why do
          :bad_reply ->
            "#{name} gave a reply the contract does not allow: #{inspect(detail)}"

          :raised ->
            {kind, reason, stack} = detail
            "#{name} raised: " <> Exception.format(kind, reason, stack)
        end

      Logger.error(
        "hermetic: #{inspect(state.router)}: #{text}" <>
          "\n(any more failures on this connection are telemetry events, not logged)"
      )
    end

    Hermetic.Telemetry.failed(state, what, name, why)
    %{state | failures: state.failures + 1}
  end

  # The other side has handled our casts up to `n`: they are let go, and
  # whoever waited on them (sync/2) is told.
  defp acknowledged(state, n) do
    with {:ok, sending} <- Casts.acked(state.sending, n) do
      {done, waiting} = Map.split_with(state.syncs, fn {_mref, {_from, seq, _}} -> seq <= n end)
      answer_syncs(done, :ok)
      {:ok, %{state | sending: sending, syncs: waiting}}
    end
  end

  defp answer_syncs(syncs, answer) do
    for {mref, {from, _seq, timer}} <- syncs do
      cancel(timer)
      Process.demonitor(mref, [:flush])
      GenServer.reply(from, answer)
    end
  end

  defp beat(state, kind) do
    {handled, receiving} = Casts.heartbeat(state.receiving)
    send_frame(%{state | receiving: receiving}, {kind, state.sending.next, handled})
  end

  # The connection is ending. Every cast sent on it and not acknowledged
  # is given to whoever watches, oldest first: the other side may have
  # handled any of them, and it is for the application to say them again
  # or not. Those waiting on them are told too.
  defp hand_back(%{sending: nil}), do: :ok

  defp hand_back(state) do
    answer_syncs(state.syncs, {:error, :interrupted})

    case Casts.unacknowledged(state.sending) do
      [] ->
        :ok

      casts ->
        tell(state, {:unacknowledged, casts})
        Hermetic.Telemetry.unacknowledged(state, length(casts))
    end
  end

  # ---- helpers ----

  defp own_window(state), do: Keyword.get(state.opts, :max_casts, @window)

  # This side's casts keep within what the other side said it holds, and
  # within this side's own limits, whatever the other side said.
  defp sender(state, {count, bytes}),
    do: Casts.sender(min(count, own_window(state)), min(bytes, state.limits.max_cast_bytes))

  defp split(name) when is_atom(name), do: {name, []}
  defp split(tuple), do: {elem(tuple, 0), tuple |> Tuple.to_list() |> tl()}

  defp peer(state),
    do: %{id: state.id, hello: state.their_hello, assigns: state.assigns, pid: self()}

  # The secret this connection was proven with, by its place in `secret:`.
  defp secret(state), do: Enum.at(Handshake.secrets(state.opts), state.secret || 0)

  # A message the contract doesn't allow. The other side decides how many
  # of these there are, so only the first on a connection is logged; each
  # one is a telemetry event.
  defp refused(state, what, reason) do
    if state.refusals == 0,
      do:
        Logger.warning(
          "hermetic: #{state.name}: refused a #{what}: #{inspect(reason)} " <>
            "(any more on this connection are telemetry events, not logged)"
        )

    Hermetic.Telemetry.refused(state, what, reason)
    %{state | refusals: state.refusals + 1}
  end

  defp other(%{role: :client}), do: :server
  defp other(%{role: :server}), do: :client

  defp send_frame(state, envelope), do: push(state, Codec.encode(envelope))

  # Handed to the writer, in the order made: what is on the wire is in the
  # order the peer made it (casts are numbered, and a heartbeat counts
  # them). Queued whatever the limit: a call or cast asks room?/2 first;
  # what must go anyway, past twice the limit, ends the connection.
  defp push(%{writer: writer, outbox: outbox} = state, bytes) when writer != nil do
    send(writer, {:write, bytes})
    outbox = Outbox.queued(outbox, byte_size(bytes))
    if Outbox.over?(outbox), do: send(self(), {:hermetic_outbox_over, state.transport})
    %{state | outbox: outbox}
  end

  defp push(state, _bytes), do: state

  defp cancel(nil), do: :ok
  defp cancel(timer), do: Process.cancel_timer(timer)

  defp tell(state, status) do
    for {pid, _} <- state.watchers, do: send(pid, {:hermetic, self(), status})
  end

  defp schedule_heartbeat(state),
    do: Process.send_after(self(), :heartbeat, Keyword.get(state.opts, :heartbeat, 15_000))

  defp now, do: System.monotonic_time(:millisecond)
end
