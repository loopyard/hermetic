defmodule Tether.Watch do
  @moduledoc false
  # One `Tether.watch/1`: a process between a peer and whoever watches
  # it, so that what the watcher hears does not depend on how the peer
  # ends, or on which process the peer is today.
  #
  #   * It monitors the peer: a peer killed outright (no `terminate/2`,
  #     so nothing of the peer's runs to say so) is heard as `:down`.
  #   * A peer watched by name is watched again when a process takes that
  #     name: the peer, starting, finds this in `Tether.Watchers` under
  #     its name and says so (`arrived/1`).
  #   * It passes on a status only when it changes, so the watcher hears
  #     `:down` once however many of the above say it.
  #   * It ends with the watcher, at `Tether.unwatch/1`, or, for a
  #     peer watched by pid, once that pid is gone (no other will be it).
  #     The peer monitors it, so it is forgotten there too.
  use GenServer

  # The registry in which a watch is found by its reference (for unwatch)
  # and, for a peer watched by name, by that name (for a peer that starts).
  @registry Tether.Watchers

  # How long it waits for a busy peer to take it on. Past that the request
  # is still in the peer's mailbox, and the peer says how it is when it
  # gets to it.
  @ask_ms 5_000

  @doc false
  # Watch `peer` for the caller: once this returns, every change is heard.
  @spec start(Tether.peer()) :: reference()
  def start(peer) do
    ref = make_ref()

    case GenServer.start(__MODULE__, {self(), ref, peer}, hibernate_after: 15_000) do
      {:ok, _pid} -> ref
      # Nothing to watch, and nothing will be: it said :down, and ended.
      :ignore -> ref
    end
  end

  @doc false
  # Stop the watch `ref`, and take what it sent out of the caller's
  # mailbox.
  @spec stop(reference()) :: :ok
  def stop(ref) do
    for {pid, _} <- Registry.lookup(@registry, ref) do
      try do
        GenServer.stop(pid, :normal, :infinity)
      catch
        :exit, _gone -> :ok
      end
    end

    flush(ref)
  end

  defp flush(ref) do
    receive do
      {:tether, ^ref, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  @doc false
  # A peer started under `name`: every watch of that name watches it now.
  @spec arrived(GenServer.name() | nil) :: :ok
  def arrived(nil), do: :ok

  def arrived(name) do
    for {pid, _ref} <- Registry.lookup(@registry, watch_key(name)),
        do: send(pid, {:tether_arrived, self()})

    :ok
  end

  @impl true
  def init({watcher, ref, peer}) do
    Process.monitor(watcher)
    {:ok, _} = Registry.register(@registry, ref, watcher)

    # Under its name first, then looked for: a peer that takes the name
    # in between finds this, so it is never missed.
    named? = named?(peer)
    if named?, do: {:ok, _} = Registry.register(@registry, watch_key(peer), ref)

    state = %{watcher: watcher, ref: ref, named?: named?, pid: nil, mref: nil, last: nil}

    case GenServer.whereis(Tether.resolve_registry(peer)) do
      pid when is_pid(pid) ->
        {:ok, attach(state, pid)}

      # A name no process has yet: down, until one takes it.
      _ when named? ->
        {:ok, tell(state, :down)}

      _ ->
        tell(state, :down)
        :ignore
    end
  end

  @impl true
  # A change, from the peer it watches now. Casts handed back are passed
  # on whichever process of the peer's sends them: a connection's ending
  # is told before the process that had it is gone.
  def handle_info({:tether, pid, {:unacknowledged, _} = what}, state) when is_pid(pid) do
    send(state.watcher, {:tether, state.ref, what})
    {:noreply, state}
  end

  def handle_info({:tether, pid, status}, %{pid: pid} = state),
    do: {:noreply, tell(state, status)}

  def handle_info({:tether, _old, _status}, state), do: {:noreply, state}

  def handle_info({:tether_arrived, pid}, %{pid: pid} = state), do: {:noreply, state}

  def handle_info({:tether_arrived, pid}, state) do
    if state.mref, do: Process.demonitor(state.mref, [:flush])
    {:noreply, attach(%{state | pid: nil, mref: nil}, pid)}
  end

  # The peer is gone: `:down`, unless the last word was `:replaced`,
  # which says down already. Watched by name, the next process to take
  # the name is watched; by pid, there is no next one, and the watch is
  # over.
  def handle_info({:DOWN, mref, :process, _, _}, %{mref: mref} = state) do
    state = %{state | pid: nil, mref: nil}
    state = if state.last == :replaced, do: state, else: tell(state, :down)
    if state.named?, do: {:noreply, state}, else: {:stop, :normal, state}
  end

  # The watcher is gone (its monitor is the only other one).
  def handle_info({:DOWN, _, :process, _, _}, state), do: {:stop, :normal, state}

  # Watched from here on: monitored, and asked to say how it is now and
  # whenever that changes. A peer that is gone already is heard of by
  # the monitor.
  defp attach(state, pid) do
    mref = Process.monitor(pid)

    try do
      GenServer.call(pid, {:watch, self()}, @ask_ms)
    catch
      :exit, _ -> :ok
    end

    %{state | pid: pid, mref: mref}
  end

  defp tell(%{last: status} = state, status), do: state

  defp tell(state, status) do
    send(state.watcher, {:tether, state.ref, status})
    %{state | last: status}
  end

  # Registry metadata belongs to the registration, not the lookup key.
  defp watch_key({:via, Registry, {registry, key, _value}}), do: {:via, Registry, {registry, key}}
  defp watch_key(name), do: name

  defp named?(peer), do: is_atom(peer) or match?({:via, _, _}, peer) or match?({:global, _}, peer)
end
