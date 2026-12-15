defmodule Hermetic.Transport.Lock do
  @moduledoc false
  # One at a time, in this BEAM, for whatever is done under a key: a
  # `:local` listener working out whether a path is free and taking it.
  # A process of Hermetic's own, not `:global`, which belongs to
  # distributed Erlang. Whoever holds a key and dies lets it go.
  use GenServer

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Run `fun` while no other process runs one under `key`; gives what it gives."
  @spec hold(term(), (-> result)) :: result when result: term()
  def hold(key, fun) do
    :ok = GenServer.call(__MODULE__, {:lock, key}, :infinity)

    try do
      fun.()
    after
      GenServer.call(__MODULE__, {:unlock, key}, :infinity)
    end
  end

  # Each key: who holds it (and the monitor on them), and who waits.
  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:lock, key}, {pid, _} = from, locks) do
    case locks do
      %{^key => {holder, waiting}} ->
        {:noreply, %{locks | key => {holder, :queue.in(from, waiting)}}}

      _ ->
        GenServer.reply(from, :ok)
        {:noreply, Map.put(locks, key, {{pid, Process.monitor(pid)}, :queue.new()})}
    end
  end

  def handle_call({:unlock, key}, {pid, _}, locks) do
    case locks do
      %{^key => {{^pid, ref}, waiting}} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, next(locks, key, waiting)}

      _ ->
        {:reply, :ok, locks}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, locks) do
    case Enum.find(locks, &match?({_key, {{^pid, ^ref}, _}}, &1)) do
      {key, {_holder, waiting}} -> {:noreply, next(locks, key, waiting)}
      nil -> {:noreply, locks}
    end
  end

  # To the one who has waited longest. One that died waiting is given
  # it all the same: the monitor says so at once, and the next has it.
  defp next(locks, key, waiting) do
    case :queue.out(waiting) do
      {{:value, {pid, _} = from}, waiting} ->
        GenServer.reply(from, :ok)
        Map.put(locks, key, {{pid, Process.monitor(pid)}, waiting})

      {:empty, _} ->
        Map.delete(locks, key)
    end
  end
end
