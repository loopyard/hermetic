defmodule Hermetic.Peer do
  @moduledoc """
  One end of one connection: the process you `call`, `cast` and `monitor`.

  A client peer dials, says hello, and when the connection drops dials
  again, waiting longer each time with some randomness, for as long as it
  runs. A server peer is started by `Hermetic.Listener` for each
  connection it accepts, and ends when the connection does.

  ## On the wire

      client -> server   {:hello, 2, contract_name, fingerprint, nonce}
      server -> client   {:welcome, fingerprint, hello_bytes, nonce, proof} | {:refused, reason}
      client -> server   {:proof, proof, bytes of {hello, shape | nil, instance}}
      server -> client   {:ready, bytes of shape | nil, proof} | {:refused, reason}
      either way         {:call, ref, message}
                         {:reply, ref, reply} | {:fail, ref, reason}
                         {:cast, message}
                         :ping | :pong
      server -> client   {:replaced, proof} (another connection took this identity;
                         the client stops reconnecting; one that missed
                         this and dials again is refused :replaced, known
                         by `instance`, random for each run of a client:
                         {:refused, :replaced, proof}, believed only
                         under the server's proof)

  The `2` is the handshake's own revision. Each hello travels as the bytes
  of its term, so its proof can be checked before it is decoded. Until the
  handshake is done, frames are capped at `max_hello` (64 KB).

  When the fingerprints differ, each side sends its contract's shape (a
  digest of each message, `Hermetic.Contract.shape/4`), the client with
  its proof and the server with `:ready` and a proof of its own, each only
  to a side that has proven itself, and both speak only the messages the two shapes
  describe alike (`Hermetic.Contract.shared/2`).

  Every frame is checked (`Hermetic.Codec`). A frame that is not a term,
  or not an envelope, ends the connection: a peer that sends one is broken
  or hostile. A call the contract does not allow is answered
  `{:fail, ref, :refused}`; a cast it does not allow is dropped and logged.

  With a `secret:`, each side proves it holds it, with an HMAC over the
  handshake: the contract's name and both fingerprints, both nonces, the sender's hello, and over TLS the TLS session
  itself. The server proves itself first, and the client's hello goes
  only to a server that has. The secret never crosses the wire, a
  recorded handshake is no use later, and over TLS a proof made on one
  connection is no use on another. Over plain TCP, someone who can sit in
  the middle can relay a handshake and then speak on the connection: the
  proof says who was there when it opened, nothing after. See
  docs/security.md.

  Calls are answered each in its own process, at most `max_calls` (100)
  at once; past that `:busy`. Casts are handled one at a time, in order;
  more than `max_casts` (1,000) waiting and the connection is closed as
  `:overloaded` rather than letting them pile up.
  Each side pings every `heartbeat` (15 s); nothing heard for
  `dead_after` (45 s) and the connection is dead, noticed at the next
  heartbeat, so within `dead_after` plus one `heartbeat`. A watcher hears
  the peer stop, unless it is killed outright: then nothing runs to say
  so, and a watcher that must know also uses `Process.monitor/1`.
  """
  use GenServer
  require Logger

  alias Hermetic.{Codec, Frame, Router, Transport}

  @connect_ms 5_000
  @hello_ms 5_000

  # The handshake's own revision, first in the client's hello. A change to
  # the handshake gets a new number, and a peer that doesn't know it is
  # refused (`:handshake`) instead of misread.
  @revision 2
  @any 0xFFFFFFFF

  # ---- starting ----

  @doc false
  @spec start_link(Hermetic.Sealed.t() | keyword()) :: GenServer.on_start()
  def start_link(%Hermetic.Sealed{} = sealed), do: start_link(Hermetic.Sealed.open(sealed))
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc false
  # A listener's options come sealed in a function, so the secret in them
  # doesn't sit in its supervisor's child specs for anything to print.
  @spec start_server(Hermetic.Sealed.t()) :: GenServer.on_start()
  def start_server(%Hermetic.Sealed{} = sealed),
    do:
      GenServer.start_link(__MODULE__, Keyword.put(Hermetic.Sealed.open(sealed), :role, :server))

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{
      id: Keyword.get(opts, :id, __MODULE__),
      # Sealed, so the secret isn't in the supervisor's child spec.
      start: {__MODULE__, :start_link, [Hermetic.Sealed.seal(opts)]},
      restart: :transient
    }

  @doc false
  # Everything about `opts` that can be wrong before a connection: a
  # listener checks its peers' options with this at start, so a mistake
  # is an error there, not a refusal of every client.
  @spec check!(keyword()) :: {module(), map(), Hermetic.Contract.role()}
  def check!(opts) do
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

    heartbeat = Keyword.get(opts, :heartbeat, 15_000)
    dead_after = Keyword.get(opts, :dead_after, 45_000)

    unless is_integer(heartbeat) and heartbeat > 0 and is_integer(dead_after) and
             dead_after > heartbeat,
           do:
             raise(
               ArgumentError,
               "heartbeat and dead_after must be milliseconds, dead_after the longer"
             )

    secret = Keyword.get(opts, :secret)

    unless secret == nil or (is_binary(secret) and byte_size(secret) >= 32),
      do:
        raise(
          ArgumentError,
          "secret must be at least 32 random bytes, such as :crypto.strong_rand_bytes(32)"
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

    state = %{
      role: role,
      name: contract.__hermetic__(:name),
      contract: contract,
      shared: nil,
      # What this connection's handshake covered, for the one frame after
      # it that is proven: :replaced.
      transcript: nil,
      router: Keyword.get(opts, :router),
      hello: hello,
      their_hello: nil,
      id: nil,
      assigns: Keyword.get(opts, :assigns, %{}),
      transport: nil,
      status: :down,
      pending: %{},
      next_ref: 0,
      running: %{},
      watchers: %{},
      inbox: nil,
      last_heard: now(),
      attempt: 0,
      connector: nil,
      reaper: reaper(self()),
      # Which run of this client a connection is from, so a listener can
      # turn away one it has replaced if it ever comes back.
      instance: :crypto.strong_rand_bytes(16),
      opts: opts
    }

    if role == :client do
      kind = Keyword.get(opts, :transport, :tcp)

      case kind do
        :memory -> Transport.option!(opts, :address)
        :local -> Transport.option!(opts, :path)
        _ -> Transport.option!(opts, :host) && Transport.option!(opts, :port)
      end

      Hermetic.Transport.private!(kind, opts[:host], opts, :client)
    end

    Process.flag(:trap_exit, true)
    schedule_heartbeat(state)

    case state.role do
      :client -> {:ok, state, {:continue, :connect}}
      :server -> {:ok, state, {:continue, :welcome}}
    end
  end

  # ---- the handshake ----

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  def handle_continue(:welcome, state) do
    receive do
      {:hermetic_go, transport} ->
        with {:ok, transport} <- Transport.handshake(transport, @hello_ms),
             :ok <- Transport.handshaking(transport, state.opts) do
          {:noreply, welcome(%{state | transport: transport})}
        else
          {:error, _} ->
            Transport.close(transport)
            {:stop, :normal, state}
        end

      # Its supervisor stopping, before the socket came.
      {:EXIT, _from, reason} ->
        {:stop, reason, state}
    after
      @hello_ms -> {:stop, :normal, state}
    end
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
      spawn_monitor(fn ->
        case handshake(opts, contract, hello, instance) do
          {:ok, t, shared, their, transcript} ->
            # The peer may have stopped while this dialed; then the socket
            # has nowhere to go.
            case Transport.give(t, me) do
              :ok ->
                send(me, {:connected, self(), t, shared, their, transcript})

              {:error, reason} ->
                Transport.close(t)
                send(me, {:not_connected, self(), {:handover, reason}})
            end

          {:error, reason} ->
            send(me, {:not_connected, self(), reason})
        end
      end)

    %{state | connector: pid}
  end

  # The client's side of the handshake (see the moduledoc). Nothing the
  # server sends is decoded until the server has proven itself (its
  # welcome is read as bytes), and the client's hello is not sent until
  # then.
  defp handshake(opts, contract, hello, instance) do
    kind = Keyword.get(opts, :transport, :tcp)
    timeout = Keyword.get(opts, :connect_timeout, @connect_ms)
    host = Keyword.get(opts, :host)
    port = Keyword.get(opts, :port)
    secret = Keyword.get(opts, :secret)
    name = contract.__hermetic__(:name)
    print = contract.__hermetic__(:fingerprint)
    nonce = :crypto.strong_rand_bytes(32)

    with {:ok, t} <- Transport.connect(kind, host, port, opts, timeout),
         :ok <- Transport.handshaking(t, opts) |> close_on_error(t),
         :ok <- Transport.send(t, Codec.encode({:hello, @revision, name, print, nonce})),
         {:ok, frame} <- recv_or_close(t, timeout),
         {:ok, their_print, theirs, their_nonce, mac} <- welcomed(t, frame),
         transcript = transcript(t, name, print, their_print, nonce, their_nonce),
         :ok <- proven(secret, :server, transcript, theirs, mac) |> refuse_on_error(t),
         {:ok, their} <- open(contract, :server, theirs) |> refuse_on_error(t),
         same = their_print == print,
         mine =
           Codec.encode({hello, if(same, do: nil, else: contract.__hermetic__(:shape)), instance}),
         proof = {:proof, mac(secret, :client, transcript, mine), mine},
         :ok <- Transport.send(t, Codec.encode(proof)),
         {:ok, frame} <- recv_or_close(t, timeout),
         {:ok, answer} <- decode_or_close(t, frame) do
      case answer do
        {:ready, bytes, mac} when is_binary(bytes) ->
          with :ok <- proven(secret, :ready, transcript, bytes, mac),
               {:ok, shape} <- Codec.decode(bytes),
               {:ok, shared} <- ready(contract, same, shape) do
            {:ok, t, shared, their, transcript}
          else
            {:error, reason} -> refuse(t, reason)
          end

        # Being told it was replaced stops a client for good, so it is
        # believed only under the server's proof, made over this
        # handshake. Bare, anyone on the path could have said it (having
        # passed the real welcome along), and the client dials again.
        {:refused, :replaced, mac} ->
          case proven(secret, :refused, transcript, "replaced", mac) do
            :ok -> refuse(t, {:refused, :replaced})
            {:error, _} -> refuse(t, {:refused_before_proof, :replaced})
          end

        {:refused, :replaced} ->
          refuse(t, {:refused_before_proof, :replaced})

        {:refused, reason} when is_atom(reason) ->
          refuse(t, {:refused, reason})

        _ ->
          refuse(t, :not_ready)
      end
    end
  end

  defp ready(_contract, true, nil), do: {:ok, :all}

  defp ready(contract, false, shape) when shape != nil,
    do: Hermetic.Contract.shared(contract, shape)

  defp ready(_contract, _same, _shape), do: {:error, :not_ready}

  # Read as bytes: the server hasn't proven itself yet, so nothing of its
  # is decoded (see Hermetic.Frame).
  defp welcomed(t, frame) do
    welcome = [{:atom, :welcome}, {:binary, 0, 64}, {:binary, 0, @any}, {:binary, 32, 32}]

    with :error <- Frame.read(frame, welcome ++ [{:mac, 64}]),
         :error <- Frame.read(frame, [{:atom, :refused}, :atom]) do
      refuse(t, :not_a_welcome)
    else
      {:ok, {:welcome, print, hello, nonce, mac}} -> {:ok, print, hello, nonce, mac}
      # A real server refuses :replaced only after the client's proof, so
      # one before the welcome is from whoever answered the dial, proven
      # nothing, and is not taken as final: the client dials again.
      {:ok, {:refused, :replaced}} -> refuse(t, {:refused_before_proof, :replaced})
      {:ok, {:refused, reason}} -> refuse(t, {:refused, reason})
    end
  end

  # What both proofs cover: the contract's name, both fingerprints, both
  # nonces, and, over TLS, the TLS session itself. Each side's proof also
  # covers what it sends with it (its hello, and the client's shape). So a
  # proof can't be replayed into another handshake, a relay can't swap a
  # fingerprint, and over TLS a proof made on one connection is no use on
  # another.
  defp transcript(t, name, client_print, server_print, client_nonce, server_nonce) do
    Hermetic.Canonical.encode(
      {name, client_print, server_print, client_nonce, server_nonce, Transport.binding(t)}
    )
  end

  defp mac(nil, _side, _transcript, _hello), do: nil

  defp mac(secret, side, transcript, hello) do
    :crypto.mac(:hmac, :sha256, secret, [
      "hermetic ",
      Atom.to_string(side),
      0,
      <<byte_size(transcript)::32>>,
      transcript,
      hello
    ])
  end

  # Checked over the bytes as they came, before they are decoded: someone
  # without the secret can't make this side decode anything of theirs.
  defp proven(nil, _side, _transcript, _hello, _mac), do: :ok

  defp proven(secret, side, transcript, hello, mac) do
    if is_binary(mac) and byte_size(mac) == 32 and
         :crypto.hash_equals(mac, mac(secret, side, transcript, hello)),
       do: :ok,
       else: {:error, if(side == :client, do: :not_allowed, else: :server_not_proven)}
  end

  # The other side's hello: decoded, then checked against the contract.
  defp open(contract, from, bytes) do
    with {:ok, hello} <- Codec.decode(bytes),
         :ok <- Codec.hello(contract.__hermetic__(:hello)[from], hello),
         do: {:ok, hello}
  end

  defp recv_or_close(t, timeout), do: Transport.recv(t, timeout) |> close_on_error(t)
  defp decode_or_close(t, frame), do: Codec.decode(frame) |> close_on_error(t)

  defp close_on_error({:error, _} = error, t) do
    Transport.close(t)
    error
  end

  defp close_on_error(ok, _t), do: ok

  defp refuse_on_error({:error, reason}, t), do: refuse(t, reason)
  defp refuse_on_error(ok, _t), do: ok

  defp refuse(t, reason) do
    Transport.close(t)
    {:error, reason}
  end

  defp retry(state) do
    {min, max} = Keyword.get(state.opts, :backoff, {100, 30_000})
    wait = min(max, min * Integer.pow(2, min(state.attempt, 20)))
    wait = div(wait, 2) + :rand.uniform(max(div(wait, 2), 1))
    Process.send_after(self(), :connect, wait)
    %{state | attempt: state.attempt + 1}
  end

  # The server's side. The client's hello arrives only with its proof,
  # and is decoded only once the proof holds.
  defp welcome(state) do
    t = state.transport
    secret = Keyword.get(state.opts, :secret)

    result =
      with {:ok, frame} <- Transport.recv(t, @hello_ms),
           {:ok, name, their_print, nonce} <- first(frame, state.name),
           print = state.contract.__hermetic__(:fingerprint),
           mine = Codec.encode(state.hello),
           server_nonce = :crypto.strong_rand_bytes(32),
           transcript = transcript(t, name, their_print, print, nonce, server_nonce),
           welcome =
             {:welcome, print, mine, server_nonce, mac(secret, :server, transcript, mine)},
           :ok <- Transport.send(t, Codec.encode(welcome)),
           {:ok, frame} <- Transport.recv(t, @hello_ms),
           {:ok, {:proof, mac, theirs}} <- proof(frame),
           :ok <- proven(secret, :client, transcript, theirs, mac),
           {:ok, {their, shape, instance}} <- opened(theirs),
           {:ok, shared} <- shared(state.contract, their_print == print, shape),
           :ok <- Codec.hello(state.contract.__hermetic__(:hello)[:client], their),
           {:ok, id, assigns} <- authenticate(state.opts, their),
           :ok <-
             register(state.opts, id, state.reaper, instance)
             |> replaced_with_proof(secret, transcript),
           shape =
             Codec.encode(if(shared == :all, do: nil, else: state.contract.__hermetic__(:shape))),
           ready = {:ready, shape, mac(secret, :ready, transcript, shape)},
           :ok <- Transport.send(t, Codec.encode(ready)) do
        {:ok, shared, their, id, assigns, transcript}
      end

    case result do
      {:ok, shared, their, id, assigns, transcript} ->
        up(%{
          state
          | shared: shared,
            transcript: transcript,
            their_hello: their,
            id: id,
            assigns: assigns
        })

      {:error, {:replaced_with_proof, mac}} ->
        Transport.send(t, Codec.encode({:refused, :replaced, mac}))
        Hermetic.Telemetry.refused(state, :hello, :replaced)
        Transport.close(t)
        exit_soon(%{state | transport: nil})

      {:error, reason} when is_atom(reason) or is_tuple(reason) ->
        # Said as one atom: `{:bad_hello, :id}` goes as `:bad_hello`.
        reason = if is_tuple(reason), do: elem(reason, 0), else: reason
        Transport.send(t, Codec.encode({:refused, reason}))
        Hermetic.Telemetry.refused(state, :hello, reason)
        Transport.close(t)
        exit_soon(%{state | transport: nil})

      _ ->
        Transport.close(t)
        exit_soon(%{state | transport: nil})
    end
  end

  # A run turned away as replaced is told so under a proof over this
  # handshake: it will stop for good, and must know who said so.
  defp replaced_with_proof({:error, :replaced}, secret, transcript),
    do: {:error, {:replaced_with_proof, mac(secret, :refused, transcript, "replaced")}}

  defp replaced_with_proof(other, _secret, _transcript), do: other

  # The client's proof, read as bytes; anything else is as good as a
  # wrong proof.
  defp proof(frame) do
    case Frame.read(frame, [{:atom, :proof}, {:mac, 64}, {:binary, 0, @any}]) do
      {:ok, proof} -> {:ok, proof}
      :error -> {:error, :not_allowed}
    end
  end

  # The client's first frame, read as bytes (see Hermetic.Frame).
  defp first(<<131, 80, _::binary>>, _name), do: {:error, :compressed}

  defp first(frame, name) do
    hello = [{:atom, :hello}, :int, {:binary, 0, @any}, {:binary, 0, 64}, {:binary, 32, 32}]

    case Frame.read(frame, hello) do
      {:ok, first} ->
        hello(first, name)

      :error ->
        case Frame.head(frame, 5, [{:atom, :hello}, :int]) do
          {:ok, [:hello, revision]} when revision != @revision -> {:error, :handshake}
          _ -> {:error, :not_a_hello}
        end
    end
  end

  defp hello({:hello, @revision, name, print, nonce}, name)
       when is_binary(print) and byte_size(print) <= 64 and is_binary(nonce) and
              byte_size(nonce) == 32,
       do: {:ok, name, print, nonce}

  defp hello({:hello, @revision, name, _print, _nonce}, name), do: {:error, :not_a_hello}
  defp hello({:hello, @revision, _other, _print, _nonce}, _name), do: {:error, :wrong_contract}
  defp hello({:hello, _revision, _, _, _}, _name), do: {:error, :handshake}
  defp hello(_first, _name), do: {:error, :not_a_hello}

  defp exit_soon(state) do
    send(self(), :stop)
    state
  end

  # What a proven client sent with its proof: its hello and, when its
  # fingerprint differs from ours, its shape.
  defp opened(bytes) do
    case Codec.decode(bytes) do
      {:ok, {hello, shape}} ->
        {:ok, {hello, shape, nil}}

      {:ok, {hello, shape, instance}} when is_binary(instance) and byte_size(instance) <= 32 ->
        {:ok, {hello, shape, instance}}

      {:ok, _} ->
        {:error, :bad_hello}

      error ->
        error
    end
  end

  defp shared(_contract, true, nil), do: {:ok, :all}
  defp shared(_contract, true, _shape), do: {:error, :bad_hello}
  defp shared(_contract, false, nil), do: {:error, :contract_mismatch}
  defp shared(contract, false, shape), do: Hermetic.Contract.shared(contract, shape)

  defp authenticate(opts, hello) do
    case Keyword.get(opts, :authenticate) do
      nil -> {:ok, make_ref()}
      fun -> checked(fun, hello)
    end
    |> case do
      {:ok, id} -> {:ok, id, %{}}
      {:ok, id, assigns} -> {:ok, id, assigns}
      _ -> {:error, :not_allowed}
    end
  end

  # An authenticate that raises refuses the client; it doesn't crash this.
  defp checked(fun, hello) do
    fun.(hello)
  rescue
    error ->
      Logger.error(
        "hermetic: authenticate raised: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  catch
    kind, reason ->
      Logger.error("hermetic: authenticate failed: #{inspect({kind, reason})}")
      :error
  end

  # The listener can be stopping while this handshake finishes; then
  # there is nothing to register with, and the client is turned away.
  defp register(opts, id, reaper, instance) do
    case Keyword.get(opts, :listener) do
      nil ->
        :ok

      listener ->
        try do
          GenServer.call(listener, {:register, id, self(), reaper, instance})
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
    {:ok, inbox} = Task.start_link(fn -> inbox(state.router) end)
    # Reaped with the handlers: a replaced connection's casts stop too.
    send(state.reaper, {:handler, inbox})
    state = %{state | status: :up, last_heard: now(), inbox: inbox}
    tell(state, :up)
    Hermetic.Telemetry.connection(state, :up, nil)
    state
  end

  defp down(state, reason) do
    if state.transport, do: Transport.close(state.transport)
    if state.inbox, do: Process.exit(state.inbox, :kill)
    stop_handlers(state)

    # Sent, and never answered: the other side may have run them.
    for {_ref, {from, entry, timer, started}} <- state.pending do
      cancel(timer)
      GenServer.reply(from, {:error, :interrupted})
      Hermetic.Telemetry.call(state, entry.name, started, {:error, :interrupted})
    end

    # A client told it was replaced stops: another process holds its
    # identity now, and fighting it back would only swap them forever.
    status = if state.role == :client and reason == :replaced, do: :replaced, else: :down

    if state.status == :up do
      Logger.debug("hermetic: #{state.name}: connection ended: #{inspect(reason)}")
      tell(state, status)
      Hermetic.Telemetry.connection(state, status, reason)
    end

    # Calls still being answered were asked on that connection; their
    # answers have nowhere to go, so their handlers are stopped. Left
    # running, a client could reconnect and start max_calls more, again
    # and again. Forgetting them also means an answer that slips out is
    # dropped, not sent on the next connection, where its ref could match
    # a different call.
    state = %{
      state
      | status: status,
        transport: nil,
        pending: %{},
        running: %{},
        inbox: nil,
        shared: nil
    }

    case {state.role, status} do
      {:client, :replaced} -> state
      {:client, :down} -> retry(state)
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
      link: Keyword.get(state.opts, :transport, :tcp),
      id: state.id,
      contract: state.contract,
      shared: shared_names(state.shared),
      hello: state.their_hello,
      pending: map_size(state.pending),
      running: map_size(state.running),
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
        ref = state.next_ref
        send_frame(state, {:call, ref, message})

        timer =
          if left != :infinity, do: Process.send_after(self(), {:call_timeout, ref}, left)

        {:noreply,
         %{
           state
           | next_ref: ref + 1,
             pending: Map.put(state.pending, ref, {from, entry, timer, now()})
         }}

      {:error, :not_shared} ->
        {:reply, {:error, :not_shared}, state}

      {:error, reason} ->
        {:reply, {:error, {:invalid, reason}}, state}
    end
  end

  def handle_call({:cast, message, by}, _from, state) do
    late = by < now()

    case outgoing(state, :cast, message) do
      {:ok, _} when late ->
        {:reply, {:error, :timeout}, state}

      {:ok, _} ->
        case send_frame(state, {:cast, message}) do
          :ok -> {:reply, :ok, state}
          {:error, _} -> {:reply, {:error, :disconnected}, state}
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

  # Crash reports and :sys.get_status show the state; never the secret.
  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %{opts: opts} = state -> %{state | opts: Keyword.replace(opts, :secret, :redacted)}
      other -> other
    end)
  end

  # However this peer ends, whoever watches it hears so, and its inbox
  # goes with it (a `:normal` exit doesn't take linked processes along).
  @impl true
  def terminate(reason, state) do
    if state.status == :up do
      tell(state, :down)
      Hermetic.Telemetry.connection(state, :down, reason)
    end

    if state.inbox, do: Process.exit(state.inbox, :kill)
    stop_handlers(state)
    if state.transport, do: Transport.close(state.transport)
    :ok
  end

  defp stop_handlers(state), do: for({pid, _ref} <- state.running, do: Process.exit(pid, :kill))

  # ---- what arrives ----

  @impl true
  def handle_info(:connect, %{status: :down, role: :client, connector: nil} = state),
    do: {:noreply, connect(state)}

  def handle_info({:connected, pid, t, shared, their, transcript}, %{connector: pid} = state) do
    state = %{state | connector: nil}

    {:noreply,
     up(%{
       state
       | transport: t,
         shared: shared,
         transcript: transcript,
         their_hello: their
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
  def handle_info({:connected, _pid, t, _shared, _their, _transcript}, state) do
    Transport.close(t)
    {:noreply, state}
  end

  def handle_info(:connect, state), do: {:noreply, state}

  def handle_info(:stop, state), do: {:stop, :normal, state}

  def handle_info(:replaced, state) do
    Logger.debug(
      "hermetic: #{state.name}: replaced by a newer connection from #{inspect(state.id)}"
    )

    if state.status == :up,
      do: send_frame(state, {:replaced, mac(secret(state), :replaced, state.transcript, "")})

    {:noreply, down(state, :replaced)}
  end

  def handle_info({:call_timeout, ref}, state) do
    case Map.pop(state.pending, ref) do
      {{from, entry, _timer, started}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        Hermetic.Telemetry.call(state, entry.name, started, {:error, :timeout})
        {:noreply, %{state | pending: pending}}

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
        send_frame(state, :ping)
        # Up for a whole heartbeat: the backoff starts again from the
        # bottom. Not before, or a server that drops each connection as
        # soon as it is made would be dialed at the shortest wait forever.
        {:noreply, %{state | attempt: 0}}
    end
  end

  def handle_info({:answer, task, frame}, state) do
    if state.status == :up and is_map_key(state.running, task), do: send_frame(state, frame)
    {:noreply, %{state | running: Map.delete(state.running, task)}}
  end

  # A write that failed (timed out, or the socket closed under it) ends the
  # connection it was on, and only that one.
  def handle_info({:hermetic_send_failed, t, reason}, %{transport: t} = state),
    do: {:noreply, down(state, {:send, reason})}

  def handle_info({:hermetic_send_failed, _t, _reason}, state), do: {:noreply, state}

  # A connector says how it went before it ends, and that is taken first.
  # One still waited for when it ends said nothing, however it ended: dial
  # again, or this client would wait for it forever.
  def handle_info({:DOWN, _mref, :process, pid, reason}, %{connector: pid} = state) do
    Logger.debug("hermetic: #{state.name}: could not connect: #{inspect(reason)}")
    {:noreply, retry(%{state | connector: nil})}
  end

  def handle_info({:DOWN, mref, :process, pid, _reason}, state) do
    if Map.get(state.watchers, pid) == mref do
      {:noreply, %{state | watchers: Map.delete(state.watchers, pid)}}
    else
      # A handler that ended without answering (killed by a linked exit,
      # say) still owes its caller an answer: say it failed, now, rather
      # than let the caller wait out its timeout.
      case Map.pop(state.running, pid) do
        {nil, _} ->
          {:noreply, state}

        {ref, running} ->
          # Its answer, if it gave one, came before this, and took it out
          # of running; so it gave none, however it ended.
          if state.status == :up, do: send_frame(state, {:fail, ref, :raised})

          {:noreply, %{state | running: running}}
      end
    end
  end

  # The inbox handles this connection's casts; without it, the connection
  # can't go on. `down/2` forgets the inbox before killing it, so this is
  # only ever an inbox that ended on its own.
  def handle_info({:EXIT, pid, reason}, %{inbox: pid} = state) when pid != nil,
    do: {:noreply, down(state, {:inbox, reason})}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, %{transport: t} = state) when t != nil do
    case Transport.classify(t, message) do
      {:data, data} ->
        state = %{state | last_heard: now()}

        case Codec.decode(data) do
          {:ok, envelope} ->
            case arrived(envelope, state) do
              {:ok, state} ->
                # The socket can be gone by now: a send that timed out
                # while handling this frame closed it.
                case Transport.next(t) do
                  :ok -> {:noreply, state}
                  {:error, reason} -> {:noreply, down(state, reason)}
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

  defp arrived(:ping, state) do
    send_frame(state, :pong)
    {:ok, state}
  end

  defp arrived(:pong, state), do: {:ok, state}
  # Believed only under the server's proof over this connection's
  # handshake: it stops this client for good. Said bare, by whoever can
  # write to a plain TCP connection, it ends the connection and no more,
  # and the client dials again.
  defp arrived({:replaced, mac}, %{role: :client} = state) do
    case proven(secret(state), :replaced, state.transcript, "", mac) do
      :ok -> {:close, :replaced, state}
      {:error, _} -> {:close, :not_an_envelope, state}
    end
  end

  defp arrived({:call, ref, message}, state) when is_integer(ref) do
    max_calls = Keyword.get(state.opts, :max_calls, 100)

    case incoming(state, :call, message) do
      {:ok, entry} when state.router != nil and map_size(state.running) < max_calls ->
        {:ok, %{state | running: Map.put(state.running, answer(state, ref, entry, message), ref)}}

      {:ok, _entry} when state.router == nil ->
        send_frame(state, {:fail, ref, :no_route})
        {:ok, state}

      {:ok, _entry} ->
        send_frame(state, {:fail, ref, :busy})
        {:ok, state}

      {:error, reason} ->
        Logger.warning("hermetic: #{state.name}: refused a call: #{inspect(reason)}")
        Hermetic.Telemetry.refused(state, :call, reason)
        send_frame(state, {:fail, ref, :refused})
        {:ok, state}
    end
  end

  defp arrived({:cast, message}, state) do
    case incoming(state, :cast, message) do
      {:ok, _entry} when state.router != nil ->
        case Process.info(state.inbox, :message_queue_len) do
          nil ->
            {:close, {:inbox, :gone}, state}

          {:message_queue_len, waiting} ->
            if waiting >= Keyword.get(state.opts, :max_casts, 1_000) do
              Logger.warning("hermetic: #{state.name}: casts are arriving faster than handled")
              {:close, :overloaded, state}
            else
              {name, args} = split(message)
              send(state.inbox, {:cast, name, args, peer(state)})
              {:ok, state}
            end
        end

      {:ok, _entry} ->
        {:ok, state}

      {:error, reason} ->
        Logger.warning("hermetic: #{state.name}: dropped a cast: #{inspect(reason)}")
        Hermetic.Telemetry.refused(state, :cast, reason)
        {:ok, state}
    end
  end

  defp arrived({kind, ref, reply}, state) when kind in [:reply, :fail] and is_integer(ref) do
    case Map.pop(state.pending, ref) do
      {{from, entry, timer, started}, pending} ->
        cancel(timer)

        answer =
          case kind do
            :reply ->
              case Codec.reply(entry, reply) do
                :ok -> {:ok, reply}
                {:error, _} -> {:error, :bad_reply}
              end

            # Only the reasons Hermetic gives: the other side can't make a
            # call look like it timed out or never left.
            :fail when reply in [:refused, :busy, :no_route, :raised, :bad_reply] ->
              {:error, reply}

            :fail ->
              {:error, :failed}
          end

        GenServer.reply(from, answer)
        Hermetic.Telemetry.call(state, entry.name, started, answer)
        {:ok, %{state | pending: pending}}

      {nil, _} ->
        # Answered after it timed out here.
        {:ok, state}
    end
  end

  defp arrived(_envelope, state), do: {:close, :not_an_envelope, state}

  # Answer one call in a process of its own; it sends the frame back here.
  # Linked as well as monitored, so a peer killed outright, which runs no
  # code on the way out, still takes its handlers with it.
  defp answer(state, ref, entry, message) do
    me = self()
    router = state.router
    peer = peer(state)
    {name, args} = split(message)

    {pid, _mref} =
      :erlang.spawn_opt(
        fn ->
          frame =
            try do
              reply = Router.dispatch(router, name, args, peer)

              case Codec.reply(entry, reply) do
                :ok ->
                  {:reply, ref, reply}

                {:error, reason} ->
                  Logger.error(
                    "hermetic: #{inspect(router)}: #{name} gave a reply the contract does not allow: #{inspect(reason)}"
                  )

                  {:fail, ref, :bad_reply}
              end
            rescue
              error ->
                Logger.error(
                  "hermetic: #{inspect(router)}: #{name} raised: " <>
                    Exception.format(:error, error, __STACKTRACE__)
                )

                {:fail, ref, :raised}
            catch
              kind, reason ->
                Logger.error(
                  "hermetic: #{inspect(router)}: #{name} failed: #{inspect({kind, reason})}"
                )

                {:fail, ref, :raised}
            end

          send(me, {:answer, self(), frame})
        end,
        [:link, :monitor]
      )

    send(state.reaper, {:handler, pid})
    pid
  end

  # Kills this peer's handlers when it goes, however it goes. Links do
  # that too, except for a handler that traps exits, and for a peer that
  # ends normally; this is for those.
  defp reaper(peer) do
    spawn(fn ->
      ref = Process.monitor(peer)
      reap(ref, MapSet.new())
    end)
  end

  @spec reap(reference(), MapSet.t(pid())) :: :ok
  defp reap(ref, handlers) do
    receive do
      {:handler, pid} ->
        Process.monitor(pid)
        reap(ref, MapSet.put(handlers, pid))

      # The connection was replaced: its handlers go now, even if the
      # peer is too busy (stuck in a send) to hear it was.
      :reap ->
        Enum.each(handlers, &Process.exit(&1, :kill))
        reap(ref, handlers)

      {:DOWN, ^ref, :process, _, _} ->
        Enum.each(handlers, &Process.exit(&1, :kill))

      {:DOWN, _, :process, pid, _} ->
        reap(ref, MapSet.delete(handlers, pid))
    end
  end

  defp inbox(router) do
    receive do
      {:cast, name, args, peer} ->
        try do
          Router.dispatch(router, name, args, peer)
        rescue
          error ->
            Logger.error(
              "hermetic: #{inspect(router)}: #{name} raised: " <>
                Exception.format(:error, error, __STACKTRACE__)
            )
        catch
          kind, reason ->
            Logger.error(
              "hermetic: #{inspect(router)}: #{name} failed: #{inspect({kind, reason})}"
            )
        end

        inbox(router)
    end
  end

  # ---- helpers ----

  defp split(name) when is_atom(name), do: {name, []}
  defp split(tuple), do: {elem(tuple, 0), tuple |> Tuple.to_list() |> tl()}

  defp peer(state),
    do: %{id: state.id, hello: state.their_hello, assigns: state.assigns, pid: self()}

  defp secret(state), do: Keyword.get(state.opts, :secret)

  defp other(%{role: :client}), do: :server
  defp other(%{role: :server}), do: :client

  defp send_frame(%{transport: t}, envelope) do
    case Transport.send(t, Codec.encode(envelope)) do
      :ok ->
        :ok

      {:error, reason} = error ->
        send(self(), {:hermetic_send_failed, t, reason})
        error
    end
  end

  defp cancel(nil), do: :ok
  defp cancel(timer), do: Process.cancel_timer(timer)

  defp tell(state, status) do
    for {pid, _} <- state.watchers, do: send(pid, {:hermetic, self(), status})
  end

  defp schedule_heartbeat(state),
    do: Process.send_after(self(), :heartbeat, Keyword.get(state.opts, :heartbeat, 15_000))

  defp now, do: System.monotonic_time(:millisecond)
end
