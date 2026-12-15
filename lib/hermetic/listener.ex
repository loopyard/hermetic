defmodule Hermetic.Listener do
  @moduledoc """
  The side that listens: accepts connections from clients
  (`Hermetic.Client`) and starts a server peer for each. Start it under
  your application's supervisor:

      children = [
        {Hermetic.Listener,
         name: Coffee.Shops,
         contract: Coffee.Protocol,
         router: Coffee.Headquarters,
         port: 4100,
         secret: {System, :fetch_env!, ["HQ_SECRET"]},
         authenticate: fn hello -> {:ok, hello.shop} end}
      ]

  Its pid or `name:` is what `Hermetic.broadcast/2`, `Hermetic.peers/1`,
  `Hermetic.whereis/2` and `Hermetic.address/1` take. Each peer it starts is
  the process you `Hermetic.call/3` and `Hermetic.cast/2` to talk to that
  client.

  It keeps which peer is which by the id `authenticate:` gave it: when a
  client with an id that is already connected finishes its handshake and
  says `:here`, the older connection is closed. The newest wins, so a hung
  old connection can never speak alongside its replacement; and it wins
  only by being there, so a handshake its client has given up on replaces
  no one.

  ## Its processes

  A listener is a `Supervisor`, as `ranch_listener_sup` is, of three
  children, `:rest_for_one`, started in this order:

    * the registrar (`Hermetic.Listener.Registrar`), which holds the
      listening socket and carries out what `Hermetic.Listener.Registry`'s
      and `Hermetic.Listener.Admission`'s rules say to do;
    * a `DynamicSupervisor` of the server peers;
    * the acceptor (`Hermetic.Listener.Acceptor`), which takes each
      connection and asks the registrar for a peer to hand it to.

  So a stop is ordered and waits: the acceptor goes first and nothing new
  comes in; then each peer, its handlers given `shutdown_grace_ms:` to
  finish; last the registrar, which closes the listening socket. When the
  stop returns, nothing the listener started is running. Any of the three
  ending ends the listener, for whatever supervises it to start again.

  A listener whose listening socket goes stops as `{:shutdown,
  {:not_accepting, reason}}`, so whatever supervises it can start it
  again.

  ## Who may connect

  `authenticate:` is `fn hello -> {:ok, id} | {:ok, id, assigns} |
  {:error, reason} end`, called once the hello passed the contract and
  the client proved the secret. It runs in a process of its own: if it
  raises, or takes longer than `authenticate_timeout:`, the client is
  refused `:not_allowed`, and one that is too slow is killed and logged.
  The id names the peer, and a newer connection under the same id
  replaces the older. The assigns are given to handlers routed with
  `peer: true`.

  An `authenticate:` that takes two, here or on a client, is also given
  who the link says the other end is: `fn hello, identity`, with
  `identity.certificate` the certificate it presented over TLS (DER, and
  already checked by TLS against your authority when you ask for one with
  `socket: [verify: :verify_peer, fail_if_no_peer_cert: true]`), or nil.
  With an `identity:` of this side's own, `identity.name` is the name in
  that certificate. An id taken from the certificate is one a client
  cannot claim by saying so, which a shared secret alone can't give you.

  ## Options

  #{Hermetic.Options.docs(:listener)}
  """
  use Supervisor

  alias Hermetic.Listener.{Acceptor, Registrar}
  alias Hermetic.Options

  @doc """
  Start a listener linked to the caller. Gives `{:ok, pid}` once it is
  listening, so `Hermetic.address/1` says where.

  The options are checked here, before anything is started: a mistake (a
  misspelled option, one only a client takes, a limit that isn't a
  positive integer, a timeout of `:infinity`) raises `ArgumentError`
  naming it. An address it can't listen at, or a `secret:` or
  `identity:` given as a function that gives something unusable, is
  `{:error, reason}`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    # Checked here, in the caller, before anything is started.
    options = Options.validate!(opts, :listener)
    name = if options.name, do: [name: options.name], else: []

    # Started empty, and its three children added one by one: so the
    # options, which may hold a secret given as a value, are neither this
    # supervisor's own argument nor in a child spec it keeps (a supervisor
    # keeps no arguments for a `:temporary` child). Whatever `:sys.get_status/1`
    # or a crash report shows of it, it shows no secret.
    with {:ok, sup} <- Supervisor.start_link(__MODULE__, nil, name) do
      case start_children(sup, options) do
        :ok ->
          {:ok, sup}

        {:error, reason} ->
          # As a supervisor that fails in init/1: the caller is told why,
          # and has no exit to read.
          Process.unlink(sup)
          Supervisor.stop(sup)

          receive do
            {:EXIT, ^sup, _} -> :ok
          after
            0 -> :ok
          end

          {:error, reason}
      end
    end
  end

  @doc """
  The child spec `{Hermetic.Listener, opts}` gives: a `:permanent`
  supervisor, with `id:` (default `Hermetic.Listener`). The options are
  checked as it is built, as `start_link/1` checks them; the spec holds
  them as given, so a `secret:` given as a function is a function there.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    # Checked now, in whoever builds the supervisor's children; the spec
    # holds the options as given, and start_link/1 checks them again.
    options = Options.validate!(opts, :listener)

    %{
      id: options.id || __MODULE__,
      start: {__MODULE__, :start_link, [Options.given(opts)]},
      type: :supervisor
    }
  end

  # Any child ending ends the listener, for whatever supervises it to
  # start again: none of the three can be restarted alone. The registrar
  # is `:temporary` (so its arguments, the options, aren't kept) and
  # significant, so its ending ends the listener all the same.
  @impl true
  def init(nil),
    do:
      Supervisor.init([],
        strategy: :rest_for_one,
        max_restarts: 0,
        auto_shutdown: :any_significant
      )

  defp start_children(sup, options) do
    children = [
      %{
        id: Registrar,
        start: {Registrar, :start_link, [{options, sup}]},
        restart: :temporary,
        significant: true
      },
      %{
        id: :peers,
        start:
          {DynamicSupervisor, :start_link,
           [[strategy: :one_for_one, max_children: options.max_peers]]},
        type: :supervisor
      },
      %{id: Acceptor, start: {Acceptor, :start_link, [sup]}, shutdown: :brutal_kill}
    ]

    Enum.reduce_while(children, :ok, fn child, :ok ->
      case Supervisor.start_child(sup, child) do
        {:ok, _} -> {:cont, :ok}
        # The reason alone: what comes with it is the child, options and all.
        {:error, {reason, _child}} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Where it listens: its port; for `:local` its path, for `:memory` its
  address. nil for a listener that is not running (or is stopping).
  """
  @spec port(Hermetic.listener()) :: Hermetic.Transport.where() | nil
  def port(listener), do: ask(listener, :port, nil)

  @doc "Connected peers: `[{id, pid}]`; none for a listener that is not running."
  @spec peers(Hermetic.listener()) :: [{term(), Hermetic.peer()}]
  def peers(listener), do: ask(listener, :peers, [])

  @doc "The peer connected under `id`, or nil (as for a listener that is not running)."
  @spec whereis(Hermetic.listener(), term()) :: Hermetic.peer() | nil
  def whereis(listener, id), do: ask(listener, {:whereis, id}, nil)

  @doc false
  # Whether the listener is running and answers: `:ok`, or `{:error,
  # :disconnected}`, as a peer that isn't running answers.
  @spec running(Hermetic.listener()) :: :ok | {:error, :disconnected}
  def running(listener) do
    if ask(listener, :port, nil) == nil, do: {:error, :disconnected}, else: :ok
  end

  # Asked of a listener that is gone, stopping, or too busy to answer in
  # 5 seconds, these answer `none` rather than exit the caller.
  defp ask(listener, request, none) do
    case registrar(listener) do
      nil -> none
      pid -> GenServer.call(pid, request)
    end
  catch
    :exit, _ -> none
  end

  @doc false
  # The listener's three processes, by what they do.
  @spec parts(Hermetic.listener()) :: %{
          registrar: pid() | :undefined | :restarting,
          peers: pid() | :undefined | :restarting,
          acceptor: pid() | :undefined | :restarting
        }
  def parts(listener) do
    children = Supervisor.which_children(listener)
    pid = fn id -> with {^id, pid, _, _} <- List.keyfind(children, id, 0), do: pid end
    %{registrar: pid.(Registrar), peers: pid.(:peers), acceptor: pid.(Acceptor)}
  end

  # Going, or gone: nil.
  defp registrar(listener) do
    case parts(listener) do
      %{registrar: pid} when is_pid(pid) -> pid
      _ -> nil
    end
  end
end

defmodule Hermetic.Listener.Registrar do
  @moduledoc false
  # The listener's state: the listening socket, which peer is which (the
  # rules are Hermetic.Listener.Registry's, as data; this process carries
  # out what they say to do), and which peers are still in their
  # handshake.
  use GenServer
  require Logger

  alias Hermetic.{Peer, Transport}
  alias Hermetic.Listener.{Admission, Registry}

  @spec start_link({Hermetic.Options.t(), pid()}) :: GenServer.on_start()
  def start_link({options, sup}), do: GenServer.start_link(__MODULE__, {options, sup})

  # How long an id's replaced runs are remembered once it has gone: as
  # long as its client might take to notice a drop and dial again.
  defp grace(options), do: options.dead_after_ms + options.heartbeat_ms

  @impl true
  def init({given, sup}) do
    Process.flag(:trap_exit, true)

    # What `secret:` and `identity:` were given as is called here, to
    # check what it gives and to listen with it; what this process keeps
    # for its peers is the options as given (each peer calls them too).
    opts =
      if Hermetic.Options.deferred?(given) do
        resolved = Hermetic.Options.resolve(given, [:secret, :identity])
        Hermetic.Options.check_resolved!(resolved)
        resolved
      else
        given
      end

    case listen(opts, sup) do
      {:ok, listen} ->
        # Asked once, while the socket is surely open: where it listens
        # doesn't change, and a socket closing later would answer with an
        # error where a port is expected.
        {:ok, where} = Transport.port(listen)
        peer = %{given | listener: self(), role: :server}

        state = %{
          listen: listen,
          where: where,
          sup: sup,
          grace: grace(opts),
          peer: peer,
          # A peer is given this long to stop: its handlers' grace, and
          # a little for itself.
          peer_shutdown: Peer.shutdown(opts),
          # Peers started and not yet registered: still in their
          # handshake, and held to max_handshakes (Admission).
          admission: Admission.new(opts.max_handshakes),
          watched: MapSet.new(),
          stopping: false
        }

        {:ok, put_registry(state, Registry.new())}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # A listener killed outright is started again by its supervisor at
  # once, and what it held (the port, the path, the address) is let go a
  # moment later, when the last of it has noticed and gone. Three quick
  # tries would then be three failures, and a supervisor that gives up.
  # So each listener says what it was asked to listen at, and under which
  # supervisor; one that finds its address in use, held by a listener
  # whose supervisor is dead, waits for that listener to go. It waits on
  # the going itself, not on a clock: a busy machine can take seconds to
  # get round to it. The clock is only the most it will wait. An address
  # anything else holds is an error at once.
  @address_ms 30_000
  @address_step 10

  defp listen(opts, sup) do
    asked = {opts.transport, opts.port, Map.take(opts, [:ip, :address, :path])}
    listen(opts.transport, Hermetic.Options.to_list(opts), sup, asked, nil, true)
  end

  # `until`: nil until a predecessor has been seen going; from then, when
  # to give up. `again`: whether an address found taken by no one going
  # is asked for once more: its holder can have been a predecessor that
  # went between the link looking and this looking.
  defp listen(kind, opts, sup, asked, until, again) do
    case Transport.listen(kind, Keyword.fetch!(opts, :port), opts) do
      {:ok, listen} ->
        {:ok, _} = Elixir.Registry.register(Hermetic.Listening, asked, sup)
        {:ok, listen}

      {:error, :eaddrinuse} = taken ->
        now = System.monotonic_time(:millisecond)
        going = going(asked)

        cond do
          going != [] ->
            until = until || now + @address_ms
            gone(going, max(until - now, 0))
            if now < until, do: listen(kind, opts, sup, asked, until, again), else: taken

          # Its predecessor has gone; what it held follows a moment after.
          until != nil and now < until ->
            Process.sleep(@address_step)
            listen(kind, opts, sup, asked, until, again)

          again ->
            listen(kind, opts, sup, asked, until, false)

          true ->
            taken
        end

      error ->
        error
    end
  end

  # The listeners of this BEAM's, asked for the same, that are on their
  # way out: each with its supervisor dead, and itself not yet.
  defp going(asked) do
    for {registrar, sup} <- Elixir.Registry.lookup(Hermetic.Listening, asked),
        not Process.alive?(sup),
        do: registrar
  end

  # Wait for each to be gone, `ms` at most in all.
  defp gone(registrars, ms) do
    until = System.monotonic_time(:millisecond) + ms

    for registrar <- registrars do
      ref = Process.monitor(registrar)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        max(until - System.monotonic_time(:millisecond), 0) -> Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end

  # This state can be printed (`:sys.get_status/1`, a crash report):
  # never with a secret or a key that was given as a value. A TLS
  # listening socket holds the options it listens with, the identity's
  # key among them, so it is shown as which link it is and no more.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{peer: peer, listen: listen} = state} ->
        peer = %{peer | secret: :redacted, identity: :redacted}
        {:state, %{state | peer: peer, listen: redact_listen(listen)}}

      other ->
        other
    end)
  end

  defp redact_listen(%Transport{} = listen), do: %{listen | socket: :redacted}
  defp redact_listen(other), do: other

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.where, state}
  def handle_call(:listen, _from, state), do: {:reply, state.listen, state}
  def handle_call(:peers, _from, state), do: {:reply, Registry.peers(registry(state)), state}

  def handle_call({:whereis, id}, _from, state),
    do: {:reply, Registry.whereis(registry(state), id), state}

  # The acceptor has a connection: a peer for it, unless as many as
  # max_handshakes are still in theirs. Those have proven nothing yet, so
  # they are held to a number of their own, apart from max_peers.
  # Whether it may is a rule, as data (Admission.admit/1). Past max_peers
  # it is the supervisor that refuses to start it (`max_children`): that
  # count is the supervisor's own, of the processes it holds.
  def handle_call({:admit, peers}, _from, state) do
    case Admission.admit(state.admission) do
      {:error, _} = error ->
        {:reply, error, state}

      :ok ->
        spec = %{
          id: Peer,
          start: {Peer, :start_server, [state.peer]},
          restart: :temporary,
          shutdown: state.peer_shutdown
        }

        case start_peer(peers, spec) do
          {:ok, pid} ->
            state = watch(state, pid)
            {:reply, {:ok, pid}, %{state | admission: Admission.admitted(state.admission, pid)}}

          {:error, _} = error ->
            {:reply, error, state}
        end
    end
  end

  # Before a handshake says :ready: a connection from a run of a client
  # this listener has already replaced is turned away. That client missed
  # being told (it was stuck, or the frame was lost) and would otherwise
  # evict its replacement. Nothing is registered: the peer is arriving
  # under its id, still counted among the handshakes, until its client
  # says :here.
  def handle_call({:check, id, pid, instance}, _from, state) do
    case Registry.check(registry(state), id, instance) do
      :ok -> {:reply, :ok, %{state | admission: Admission.arriving(state.admission, pid, id)}}
      {:error, :replaced} = error -> {:reply, error, state}
    end
  end

  # The client has said :here: its connection takes the id, and whoever
  # held it is replaced. Every other connection still arriving under the
  # id is overtaken: what its client said, it said before this one's
  # handshake was done, so it is the older, and may not take the id
  # back. A run replaced since its check is turned away, as at the check.
  #
  # A peer asks and does not wait (it has its own time limit, and must
  # hear its own stop): one that has gone by the time its request is
  # read holds nothing to register, and replaces no one.
  def handle_call({:register, id, pid, reaper, instance}, _from, state) do
    cond do
      Admission.overtaken?(state.admission, pid) ->
        {:reply, {:error, :overtaken}, settled(state, pid)}

      not Process.alive?(pid) ->
        {:reply, {:error, :closing}, settled(state, pid)}

      true ->
        register(state, id, pid, reaper, instance)
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    state = %{
      state
      | watched: MapSet.delete(state.watched, pid),
        admission: Admission.settled(state.admission, pid)
    }

    {reg, effects} = Registry.down(registry(state), pid)
    {:noreply, apply_effects(put_registry(state, reg), effects)}
  end

  def handle_info({:forget, id, mark}, state),
    do: {:noreply, put_registry(state, Registry.forget(registry(state), id, mark))}

  # The acceptor says the listening socket has gone, whatever the reason;
  # a listener that can no longer accept stops, so whatever supervises it
  # can start it again.
  def handle_info({:not_accepting, reason}, state), do: {:noreply, not_accepting(state, reason)}

  # For :memory, the listening socket is a process, linked to this one.
  def handle_info({:EXIT, pid, reason}, %{listen: %{kind: :memory, socket: {pid, _}}} = state),
    do: {:noreply, not_accepting(state, reason)}

  def handle_info(_message, state), do: {:noreply, state}

  # The supervisor is stopped from outside it, so it stops as one does:
  # its children in order, and with this reason.
  defp not_accepting(%{stopping: true} = state, _reason), do: state

  defp not_accepting(state, reason) do
    sup = state.sup

    spawn(fn ->
      try do
        :proc_lib.stop(sup, {:shutdown, {:not_accepting, reason}}, :infinity)
      catch
        :exit, _ -> :ok
      end
    end)

    %{state | stopping: true}
  end

  defp register(state, id, pid, reaper, instance) do
    case Registry.register(registry(state), id, pid, reaper, instance) do
      {:ok, reg, effects} ->
        {others, admission} = Admission.overtaken(state.admission, pid, id)
        for other <- others, do: send(other, :overtaken)
        state = settled(%{state | admission: admission}, pid)
        {:reply, :ok, apply_effects(put_registry(state, reg), effects)}

      {:error, :replaced, _reg} ->
        {:reply, {:error, :replaced}, settled(state, pid)}
    end
  end

  defp settled(state, pid),
    do: %{state | admission: Admission.settled(state.admission, pid)}

  # The peers' supervisor can be going (the listener killed outright).
  defp start_peer(peers, spec) do
    DynamicSupervisor.start_child(peers, spec)
  catch
    :exit, reason -> {:error, {:no_peers, reason}}
  end

  defp watch(state, pid) do
    if MapSet.member?(state.watched, pid) do
      state
    else
      Process.monitor(pid)
      %{state | watched: MapSet.put(state.watched, pid)}
    end
  end

  defp apply_effects(state, effects) do
    Enum.reduce(effects, state, fn
      {:replace, old, old_reaper}, state ->
        send(old, :replaced)
        if old_reaper, do: send(old_reaper, :reap)
        state

      {:monitor, pid}, state ->
        watch(state, pid)

      {:forget_after, id, mark}, state ->
        Process.send_after(self(), {:forget, id, mark}, state.grace)
        state
    end)
  end

  # The registry's fields sit in this process's state itself, where
  # `:sys.get_state/1` shows them as before.
  @registry Map.keys(Map.from_struct(%Registry{}))
  defp registry(state), do: struct!(Registry, Map.take(state, @registry))
  defp put_registry(state, reg), do: Map.merge(state, Map.from_struct(reg))

  # The last of the listener to stop: its peers have gone by now.
  #
  # A `:memory` listening socket is a process linked to this one, which a
  # listener killed outright used to take with it at once. Stopped in
  # order it may first answer every dial queued ahead (a burst); a
  # listener restarted at its address then finds it still held. So unless
  # this stops in order, it is killed: its dialers hear it went.
  @impl true
  def terminate(reason, state) do
    case state.listen do
      %{kind: :memory, socket: {pid, _}}
      when reason not in [:normal, :shutdown] and
             not (is_tuple(reason) and
                      elem(reason, 0) == :shutdown) ->
        Process.exit(pid, :kill)

      listen ->
        Transport.unlisten(listen)
    end

    :ok
  end
end

defmodule Hermetic.Listener.Acceptor do
  @moduledoc false
  # Takes each connection, and hands it to the peer the registrar starts
  # for it.
  require Logger

  alias Hermetic.Transport

  @spec start_link(pid()) :: {:ok, pid()}
  def start_link(sup), do: {:ok, :proc_lib.spawn_link(__MODULE__, :init, [sup])}

  @doc false
  def init(sup) do
    # Answered once the listener has started all three: this is the last.
    %{registrar: registrar, peers: peers} = Hermetic.Listener.parts(sup)
    listen = GenServer.call(registrar, :listen, :infinity)
    accept(listen, registrar, peers)
  end

  # It waits for each connection in Hermetic.Transport, which calls
  # accepted/4 back by name with what came: so while it waits, none of
  # this module's code is on its stack, and the module can be loaded
  # again, twice, without the acceptor (and so the listener) being killed
  # with the old code. It runs the newest each time round.
  defp accept(listen, registrar, peers),
    do:
      Transport.accept_then(
        listen,
        :infinity,
        {__MODULE__, :accepted, [listen, registrar, peers]}
      )

  @doc false
  @spec accepted({:ok, Transport.t()} | {:error, term()}, Transport.t(), pid(), pid()) ::
          no_return()
  def accepted(result, listen, registrar, peers) do
    case result do
      {:ok, t} ->
        case GenServer.call(registrar, {:admit, peers}, :infinity) do
          {:ok, pid} ->
            # The peer can be gone already (it waits only so long).
            case Transport.give(t, pid) do
              :ok -> send(pid, {:hermetic_go, t})
              {:error, _} -> Transport.close(t)
            end

          {:error, reason} ->
            sparingly("turned a connection away: #{inspect(reason)}")
            Transport.close(t)
        end

        accept(listen, registrar, peers)

      {:error, reason} ->
        # Only the listening socket closing ends this. Anything else (out
        # of file descriptors, a connection reset before it was taken) is
        # about one connection or a moment: wait a little and go on.
        if Transport.open?(listen) do
          if reason not in [:closed, :econnaborted],
            do: sparingly("could not accept a connection: #{inspect(reason)}")

          Process.sleep(10)
          accept(listen, registrar, peers)
        else
          # The registrar stops the listener; this waits to be stopped
          # with it, so its supervisor sees no child end on its own.
          send(registrar, {:not_accepting, reason})
          Process.sleep(:infinity)
        end
    end
  end

  # Whoever connects decides how often these happen, so at most one line
  # every ten seconds, saying how many went unsaid. Kept by the acceptor,
  # the one process that calls this.
  @quiet_ms 10_000

  defp sparingly(text) do
    now = System.monotonic_time(:millisecond)

    case Process.get(:hermetic_quiet, {nil, 0}) do
      {last, unsaid} when last == nil or now - last >= @quiet_ms ->
        more = if unsaid > 0, do: " (and #{unsaid} more like it since the last line)", else: ""
        Logger.warning("hermetic: " <> text <> more)
        Process.put(:hermetic_quiet, {now, 0})

      {last, unsaid} ->
        Process.put(:hermetic_quiet, {last, unsaid + 1})
    end

    :ok
  end
end
