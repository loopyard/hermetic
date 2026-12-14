defmodule Hermetic.Listener do
  @moduledoc """
  Accepts connections and starts a server peer for each. Keeps which peer
  is which, by the id `authenticate:` gave it: when a peer with an id that
  is already connected says hello, the older connection is closed. The
  newest wins, so a hung old connection can never speak alongside its
  replacement.
  """
  use GenServer
  require Logger

  alias Hermetic.{Peer, Transport}

  @spec start_link(Hermetic.Sealed.t() | keyword()) :: GenServer.on_start()
  def start_link(%Hermetic.Sealed{} = sealed), do: start_link(Hermetic.Sealed.open(sealed))
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{
      id: Keyword.get(opts, :id, __MODULE__),
      # Sealed, so the secret isn't in the supervisor's child spec.
      start: {__MODULE__, :start_link, [Hermetic.Sealed.seal(opts)]},
      type: :supervisor
    }

  # The most runs of one id remembered as replaced.
  @retired 16

  # How long an id's replaced runs are remembered once it has gone: as
  # long as its client might take to notice a drop and dial again.
  defp grace(opts),
    do: Keyword.get(opts, :dead_after, 45_000) + Keyword.get(opts, :heartbeat, 15_000)

  @doc "Where it listens: its port; for `:local` its path, for `:memory` its address."
  @spec port(Hermetic.listener()) :: Hermetic.Transport.where()
  def port(listener), do: GenServer.call(listener, :port)

  @doc "Connected peers: `[{id, pid}]`."
  @spec peers(Hermetic.listener()) :: [{term(), Hermetic.peer()}]
  def peers(listener), do: GenServer.call(listener, :peers)

  @doc "The peer connected under `id`, or nil."
  @spec whereis(Hermetic.listener(), term()) :: Hermetic.peer() | nil
  def whereis(listener, id), do: GenServer.call(listener, {:whereis, id})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    kind = Keyword.get(opts, :transport, :tcp)
    Transport.private!(kind, Keyword.get(opts, :ip), opts, :server)
    Peer.check!(Keyword.put(opts, :role, :server))

    case Transport.listen(kind, Keyword.get(opts, :port, 0), opts) do
      {:ok, listen} ->
        # Asked once, while the socket is surely open: where it listens
        # doesn't change, and a socket closing later would answer with an
        # error where a port is expected.
        {:ok, where} = Transport.port(listen)

        {:ok, sup} =
          DynamicSupervisor.start_link(
            strategy: :one_for_one,
            max_children: Keyword.get(opts, :max_peers, 1_000)
          )

        me = self()
        acceptor = spawn_link(fn -> accept(listen, sup, me, opts) end)

        {:ok,
         %{
           listen: listen,
           where: where,
           sup: sup,
           acceptor: acceptor,
           ids: %{},
           pids: %{},
           retired: %{},
           away: %{},
           grace: grace(opts)
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp accept(listen, sup, listener, opts) do
    case Transport.accept(listen, :infinity) do
      {:ok, t} ->
        # Not Keyword.merge: it raises, options and all, on a key that isn't an atom.
        peer_opts = [listener: listener, role: :server] ++ opts

        case DynamicSupervisor.start_child(sup, %{
               id: Peer,
               start: {Peer, :start_server, [Hermetic.Sealed.seal(peer_opts)]},
               restart: :temporary
             }) do
          {:ok, pid} ->
            # The peer can be gone already (it waits only so long).
            case Transport.give(t, pid) do
              :ok -> send(pid, {:hermetic_go, t})
              {:error, _} -> Transport.close(t)
            end

          {:error, reason} ->
            Logger.warning("hermetic: turned a connection away: #{inspect(reason)}")
            Transport.close(t)
        end

        accept(listen, sup, listener, opts)

      {:error, reason} ->
        # Only the listening socket closing ends this. Anything else (out
        # of file descriptors, a connection reset before it was taken) is
        # about one connection or a moment: wait a little and go on.
        if Transport.open?(listen) do
          if reason not in [:closed, :econnaborted],
            do: Logger.warning("hermetic: could not accept a connection: #{inspect(reason)}")

          Process.sleep(10)
          accept(listen, sup, listener, opts)
        end
    end
  end

  @impl true
  def handle_call(:port, _from, state),
    do: {:reply, state.where, state}

  def handle_call(:peers, _from, state), do: {:reply, Map.to_list(state.ids), state}
  def handle_call({:whereis, id}, _from, state), do: {:reply, Map.get(state.ids, id), state}

  # A connection from a run of a client this listener has already
  # replaced is turned away: that client missed being told (it was stuck,
  # or the frame was lost) and would otherwise evict its replacement.
  def handle_call({:register, id, pid, reaper, instance}, from, state) do
    if instance != nil and instance in Map.get(state.retired, id, []),
      do: {:reply, {:error, :replaced}, state},
      else: register(id, pid, reaper, instance, from, state)
  end

  defp register(id, pid, reaper, instance, _from, state) do
    state =
      case Map.get(state.ids, id) do
        old when is_pid(old) and old != pid ->
          # A run replacing its own stale connection (its network dropped
          # before the server noticed) isn't retired: it is the one here.
          case Map.get(state.pids, old, {nil, nil, nil}) do
            {_id, _reaper, ^instance} ->
              state

            {_id, _reaper, nil} ->
              state

            {_id, _reaper, old_instance} ->
              retired = Enum.take([old_instance | Map.get(state.retired, id, [])], @retired)
              %{state | retired: Map.put(state.retired, id, retired)}
          end

        _ ->
          state
      end

    case Map.get(state.ids, id) do
      nil ->
        :ok

      ^pid ->
        :ok

      old ->
        # Its handlers go at once, through its reaper: the old peer may be
        # stuck in a send and not hear :replaced for a while.
        send(old, :replaced)
        with {_id, old_reaper, _} <- Map.get(state.pids, old), do: send(old_reaper, :reap)
    end

    Process.monitor(pid)

    {:reply, :ok,
     %{
       state
       | ids: Map.put(state.ids, id, pid),
         pids: Map.put(state.pids, pid, {id, reaper, instance})
     }}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    {{id, _reaper, _instance}, pids} = Map.pop(state.pids, pid, {nil, nil, nil})

    # When an id's connection goes, which runs of it were replaced is kept
    # a while longer: long enough for its client to come back from an
    # ordinary drop, which a run replaced earlier must not then evict. It
    # is forgotten only once the id has stayed away that long.
    ids =
      case Map.get(state.ids, id) do
        ^pid -> Map.delete(state.ids, id)
        _ -> state.ids
      end

    # Each going is marked, so only the timer of the last one forgets: an
    # id that came back and went again is away from then, not from before.
    away =
      if not is_map_key(ids, id) and is_map_key(state.ids, id) and
           is_map_key(state.retired, id) do
        mark = make_ref()
        Process.send_after(self(), {:forget, id, mark}, state.grace)
        Map.put(state.away, id, mark)
      else
        state.away
      end

    {:noreply, %{state | ids: ids, pids: pids, away: away}}
  end

  def handle_info({:forget, id, mark}, state) do
    if not is_map_key(state.ids, id) and Map.get(state.away, id) == mark,
      do:
        {:noreply,
         %{state | retired: Map.delete(state.retired, id), away: Map.delete(state.away, id)}},
      else: {:noreply, state}
  end

  # The acceptor ends only when the listening socket has gone, whatever
  # the reason; a listener that can no longer accept stops, so whatever
  # supervises it can start it again.
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state),
    do: {:stop, {:shutdown, {:not_accepting, reason}}, state}

  # For :memory, the listening socket is a process, linked to this one.
  def handle_info({:EXIT, pid, reason}, %{listen: %{kind: :memory, socket: {pid, _}}} = state),
    do: {:stop, {:shutdown, {:not_accepting, reason}}, state}

  def handle_info({:EXIT, _pid, reason}, state) when reason not in [:normal, :shutdown],
    do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Transport.unlisten(state.listen)
    :ok
  end
end
