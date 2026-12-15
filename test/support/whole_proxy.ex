defmodule Hermetic.Test.Whole.Proxy do
  @moduledoc """
  Hermetic.Test.Proxy, with one difference: a delay taken off while
  frames are still delayed doesn't let the next frames overtake them.
  (Hermetic.Test.Proxy sends a frame at once whenever the delay is 0, so
  `delay(proxy, 0)` with frames still waiting reorders the link, which
  TCP never does: the other side then sees call numbers go backwards and
  refuses them, `:said_again`.)

  A proxy between two peers that misbehaves on command, frame by frame.

      proxy = start_supervised!({Hermetic.Test.Whole.Proxy, to: server_port})
      client connects to Proxy.port(proxy)

      Proxy.cut(proxy)              # close every connection through it now
      Proxy.mode(proxy, :stall)     # hold frames, both ways, until :pass
      Proxy.mode(proxy, :blackhole) # swallow frames, keep connections open
      Proxy.mode(proxy, :pass)      # back to normal; stalled frames go on
      Proxy.delay(proxy, 100)       # add 100 ms to every frame

  It speaks Hermetic's framing (`packet: 4`), so it holds or drops whole
  frames, the way a real network fails a connection: a stall, a half-open
  link that says nothing, a cut.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  def port(proxy), do: GenServer.call(proxy, :port)
  def cut(proxy), do: GenServer.call(proxy, :cut)

  def mode(proxy, mode) when mode in [:pass, :stall, :blackhole],
    do: GenServer.call(proxy, {:mode, mode})

  def delay(proxy, ms), do: GenServer.call(proxy, {:delay, ms})
  def connections(proxy), do: GenServer.call(proxy, :connections)

  @impl true
  def init(opts) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    me = self()
    spawn_link(fn -> accept(listen, me) end)

    {:ok,
     %{
       listen: listen,
       to: Keyword.fetch!(opts, :to),
       mode: :pass,
       delay: 0,
       links: %{},
       held: [],
       late: %{}
     }}
  end

  defp accept(listen, proxy) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        :ok = :gen_tcp.controlling_process(socket, proxy)
        send(proxy, {:accepted, socket})
        accept(listen, proxy)

      {:error, _} ->
        :ok
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, :inet.port(state.listen) |> elem(1), state}

  def handle_call(:cut, _from, state) do
    Enum.each(state.links, fn {socket, _other} -> :gen_tcp.close(socket) end)
    {:reply, :ok, %{state | links: %{}, held: []}}
  end

  def handle_call({:mode, :pass}, _from, state) do
    state =
      Enum.reduce(Enum.reverse(state.held), state, fn {socket, frame}, state ->
        forward(state, socket, frame)
      end)

    {:reply, :ok, %{state | mode: :pass, held: []}}
  end

  def handle_call({:mode, mode}, _from, state), do: {:reply, :ok, %{state | mode: mode}}
  def handle_call({:delay, ms}, _from, state), do: {:reply, :ok, %{state | delay: ms}}
  def handle_call(:connections, _from, state), do: {:reply, div(map_size(state.links), 2), state}

  @impl true
  def handle_info({:accepted, client}, state) do
    case :gen_tcp.connect(~c"127.0.0.1", state.to, [:binary, packet: 4, active: :once]) do
      {:ok, server} ->
        :ok = :inet.setopts(client, active: :once)
        links = state.links |> Map.put(client, server) |> Map.put(server, client)
        {:noreply, %{state | links: links}}

      {:error, _} ->
        close(client)
        {:noreply, state}
    end
  end

  def handle_info({:tcp, from, frame}, state) do
    :inet.setopts(from, active: :once)

    case {state.mode, Map.fetch(state.links, from)} do
      {_, :error} -> {:noreply, state}
      {:pass, {:ok, to}} -> {:noreply, forward(state, to, frame)}
      {:stall, {:ok, to}} -> {:noreply, %{state | held: [{to, frame} | state.held]}}
      {:blackhole, {:ok, _}} -> {:noreply, state}
    end
  end

  # A timer says only that one frame for `to` is due: the frame sent is
  # the oldest waiting, so frames keep their order, as TCP keeps it, even
  # when two timers set in the same millisecond fire the other way round.
  def handle_info({:due, to}, state) do
    case Map.get(state.late, to, []) do
      [frame | rest] ->
        if Map.has_key?(state.links, to), do: :gen_tcp.send(to, frame)
        {:noreply, %{state | late: Map.put(state.late, to, rest)}}

      [] ->
        {:noreply, state}
    end
  end

  def handle_info({:tcp_closed, socket}, state) do
    case Map.pop(state.links, socket) do
      {nil, _} ->
        {:noreply, state}

      {other, links} ->
        close(other)
        {:noreply, %{state | links: Map.delete(links, other)}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # With a delay, frames go out in order after it; without, at once.
  defp forward(%{delay: 0} = state, to, frame) do
    case Map.get(state.late, to, []) do
      [] ->
        :gen_tcp.send(to, frame)
        state

      # Frames delayed before still wait: this one goes after them.
      _waiting ->
        send(self(), {:due, to})
        %{state | late: Map.update(state.late, to, [frame], &(&1 ++ [frame]))}
    end
  end

  defp forward(%{delay: ms} = state, to, frame) do
    Process.send_after(self(), {:due, to}, ms)
    %{state | late: Map.update(state.late, to, [frame], &(&1 ++ [frame]))}
  end

  defp close(socket), do: :gen_tcp.close(socket) || true
end
