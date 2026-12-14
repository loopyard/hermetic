defmodule Hermetic.Listener do
  @moduledoc """
  Accepts connections and starts a server peer for each. Keeps which peer
  is which, by the id `authenticate:` gave it: when a peer with an id that
  is already connected says hello, the older connection is closed. The
  newest wins, so a hung old connection can never speak alongside its
  replacement.

  The rules are `Hermetic.Listener.Registry`'s, as data; this process
  carries out what they say to do.
  """
  use GenServer
  require Logger

  alias Hermetic.{Peer, Transport}
  alias Hermetic.Listener.Registry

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
    kind = Transport.kind(opts)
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

        state = %{listen: listen, where: where, sup: sup, acceptor: acceptor, grace: grace(opts)}
        {:ok, put_registry(state, Registry.new())}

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
            sparingly("turned a connection away: #{inspect(reason)}")
            Transport.close(t)
        end

        accept(listen, sup, listener, opts)

      {:error, reason} ->
        # Only the listening socket closing ends this. Anything else (out
        # of file descriptors, a connection reset before it was taken) is
        # about one connection or a moment: wait a little and go on.
        if Transport.open?(listen) do
          if reason not in [:closed, :econnaborted],
            do: sparingly("could not accept a connection: #{inspect(reason)}")

          Process.sleep(10)
          accept(listen, sup, listener, opts)
        end
    end
  end

  @impl true
  def handle_call(:port, _from, state),
    do: {:reply, state.where, state}

  def handle_call(:peers, _from, state), do: {:reply, Registry.peers(registry(state)), state}

  def handle_call({:whereis, id}, _from, state),
    do: {:reply, Registry.whereis(registry(state), id), state}

  # A connection from a run of a client this listener has already
  # replaced is turned away: that client missed being told (it was stuck,
  # or the frame was lost) and would otherwise evict its replacement.
  def handle_call({:register, id, pid, reaper, instance}, _from, state) do
    case Registry.register(registry(state), id, pid, reaper, instance) do
      {:ok, reg, effects} -> {:reply, :ok, apply_effects(put_registry(state, reg), effects)}
      {:error, :replaced, _reg} -> {:reply, {:error, :replaced}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    {reg, effects} = Registry.down(registry(state), pid)
    {:noreply, apply_effects(put_registry(state, reg), effects)}
  end

  def handle_info({:forget, id, mark}, state),
    do: {:noreply, put_registry(state, Registry.forget(registry(state), id, mark))}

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

  defp apply_effects(state, effects) do
    Enum.each(effects, fn
      {:replace, old, old_reaper} ->
        send(old, :replaced)
        if old_reaper, do: send(old_reaper, :reap)

      {:monitor, pid} ->
        Process.monitor(pid)

      {:forget_after, id, mark} ->
        Process.send_after(self(), {:forget, id, mark}, state.grace)
    end)

    state
  end

  # The registry's fields sit in this process's state itself, where
  # `:sys.get_state/1` shows them as before.
  @registry Map.keys(Map.from_struct(%Registry{}))
  defp registry(state), do: struct!(Registry, Map.take(state, @registry))
  defp put_registry(state, reg), do: Map.merge(state, Map.from_struct(reg))

  @impl true
  def terminate(_reason, state) do
    Transport.unlisten(state.listen)
    :ok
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
