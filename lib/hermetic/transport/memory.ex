defmodule Hermetic.Transport.Memory do
  @moduledoc """
  A socket made of processes, for two peers in one BEAM.

  It behaves like a `:gen_tcp` socket with `packet: 4`: whole frames,
  `active: :once`, a frame cap (`packet_size`), an owner that can hand it
  on, and a close the other end hears about. It is not one: nothing leaves
  the BEAM, and nothing keeps one process from another. Both ends trust
  the BEAM they share. That is the point: every layer above the socket
  (the handshake, the codec, the contract, the router) runs as it would
  over a network, with nothing in between to fail or to wait on.

  Each end of a connection is a process. It is linked to nothing, and
  goes when its owner does, when it is closed, or when the other end goes.
  Frames are copied as binaries, so a peer gets bytes, never a term the
  other side built.

  A listener is found by an address, any term, in `Hermetic.Memory`
  (a `Registry` Hermetic starts).
  """

  use GenServer

  @registry Hermetic.Memory

  defmodule Listen do
    @moduledoc false
    use GenServer

    def init({address, owner, backlog}) do
      case Registry.register(Hermetic.Memory, address, nil) do
        {:ok, _} ->
          ref = Process.monitor(owner)

          {:ok,
           %{
             address: address,
             owner: ref,
             backlog: backlog,
             dialers: :queue.new(),
             acceptors: :queue.new()
           }}

        {:error, {:already_registered, _}} ->
          {:stop, :eaddrinuse}
      end
    end

    def handle_call(:address, _from, s), do: {:reply, {:ok, s.address}, s}

    def handle_call({:dial, owner, size}, from, s) do
      if :queue.len(s.dialers) >= s.backlog do
        {:reply, {:error, :econnrefused}, s}
      else
        pair(%{s | dialers: :queue.in({from, owner, size}, s.dialers)})
      end
    end

    def handle_call({:accept, owner, size}, from, s),
      do: pair(%{s | acceptors: :queue.in({from, owner, size}, s.acceptors)})

    # A dialer and an acceptor, both waiting: give each an end.
    defp pair(s) do
      with {{:value, {dfrom, downer, dsize}}, dialers} <- :queue.out(s.dialers),
           {{:value, {afrom, aowner, asize}}, acceptors} <- :queue.out(s.acceptors) do
        {:ok, a} = GenServer.start(Hermetic.Transport.Memory, {downer, dsize})
        {:ok, b} = GenServer.start(Hermetic.Transport.Memory, {aowner, asize})
        :ok = GenServer.call(a, {:other, b})
        :ok = GenServer.call(b, {:other, a})
        GenServer.reply(dfrom, {:ok, a})
        GenServer.reply(afrom, {:ok, b})
        pair(%{s | dialers: dialers, acceptors: acceptors})
      else
        _ -> {:noreply, s}
      end
    end

    def handle_info({:DOWN, ref, _, _, _}, %{owner: ref} = s), do: {:stop, :normal, s}
    def handle_info(_, s), do: {:noreply, s}

    def terminate(_, s) do
      for {from, _, _} <- :queue.to_list(s.dialers),
          do: GenServer.reply(from, {:error, :econnrefused})

      for {from, _, _} <- :queue.to_list(s.acceptors),
          do: GenServer.reply(from, {:error, :closed})

      :ok
    end
  end

  # ---- the gen_tcp-shaped calls Hermetic.Transport makes ----

  @doc "Listen at `address`. The listener goes when the calling process does."
  def listen(address, opts) do
    backlog = Keyword.get(opts, :backlog, 1_024)

    case GenServer.start(Listen, {address, self(), backlog}) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Dial `address`."
  def connect(address, opts, timeout) do
    case Registry.lookup(@registry, address) do
      [{listen, _}] -> safe_call(listen, {:dial, self(), size(opts)}, timeout, :econnrefused)
      [] -> {:error, :econnrefused}
    end
  end

  @doc "Wait for the next dialer. `size` is the frame cap of the end returned."
  def accept(listen, size, timeout),
    do: safe_call(listen, {:accept, self(), size}, timeout, :closed)

  def address(listen), do: safe_call(listen, :address, 5_000, :closed)
  def close_listen(listen), do: GenServer.stop(listen, :normal) |> then(fn _ -> :ok end)

  def send(socket, data),
    do: safe_call(socket, {:send, IO.iodata_to_binary(data)}, :infinity, :closed)

  def recv(socket, timeout), do: safe_call(socket, {:recv, timeout}, :infinity, :closed)
  def setopts(socket, opts), do: safe_call(socket, {:setopts, opts}, 5_000, :closed)

  def controlling_process(socket, pid),
    do: safe_call(socket, {:give, self(), pid}, 5_000, :closed)

  def close(socket) do
    if Process.alive?(socket), do: GenServer.stop(socket, :normal)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_call(pid, message, timeout, gone) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, gone}
  end

  defp size(opts), do: Keyword.get(opts, :packet_size, 1_048_576)

  # ---- one end of a connection ----

  @impl true
  def init({owner, size}) do
    {:ok,
     %{
       owner: owner,
       watch: Process.monitor(owner),
       other: nil,
       frames: :queue.new(),
       active: false,
       size: size,
       waiting: nil,
       timer: nil,
       ended: nil
     }}
  end

  # After an end has failed, nothing more is taken in.
  @impl true
  def handle_cast({:frame, _}, %{ended: ended} = s) when ended != nil, do: {:noreply, s}

  def handle_cast({:frame, frame}, s) when byte_size(frame) > s.size,
    do: deliver(%{s | ended: {:error, :emsgsize}})

  def handle_cast({:frame, frame}, s), do: deliver(%{s | frames: :queue.in(frame, s.frames)})

  @impl true
  def handle_call({:other, pid}, _from, s) do
    Process.monitor(pid)
    {:reply, :ok, %{s | other: pid}}
  end

  def handle_call({:send, _}, _from, %{ended: ended} = s) when ended != nil,
    do: {:reply, {:error, :closed}, s}

  def handle_call({:send, frame}, _from, s) do
    GenServer.cast(s.other, {:frame, frame})
    {:reply, :ok, s}
  end

  def handle_call({:recv, timeout}, from, s) do
    timer =
      if timeout == :infinity, do: nil, else: Process.send_after(self(), :recv_timeout, timeout)

    deliver(%{s | waiting: from, timer: timer})
  end

  def handle_call({:setopts, opts}, from, s) do
    GenServer.reply(from, :ok)

    deliver(%{
      s
      | active: Keyword.get(opts, :active, s.active),
        size: Keyword.get(opts, :packet_size, s.size)
    })
  end

  def handle_call({:give, from, to}, _from, %{owner: from} = s) do
    Process.demonitor(s.watch, [:flush])
    {:reply, :ok, %{s | owner: to, watch: Process.monitor(to)}}
  end

  def handle_call({:give, _, _}, _from, s), do: {:reply, {:error, :not_owner}, s}

  @impl true
  def handle_info(:recv_timeout, %{waiting: from} = s) when from != nil do
    GenServer.reply(from, {:error, :timeout})
    {:noreply, %{s | waiting: nil, timer: nil}}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{watch: ref} = s), do: {:stop, :normal, s}
  def handle_info({:DOWN, _, _, pid, _}, %{other: pid} = s), do: deliver(%{s | ended: :closed})
  def handle_info(_, s), do: {:noreply, s}

  # Hand over what's waiting: to a recv, or to the owner if it asked for
  # one frame. Frames already here go before the close that followed them.
  defp deliver(s) do
    cond do
      s.waiting != nil and not :queue.is_empty(s.frames) ->
        {{:value, frame}, frames} = :queue.out(s.frames)
        GenServer.reply(s.waiting, {:ok, frame})
        cancel(s.timer)
        deliver(%{s | frames: frames, waiting: nil, timer: nil})

      s.waiting != nil and s.ended != nil ->
        GenServer.reply(s.waiting, if(s.ended == :closed, do: {:error, :closed}, else: s.ended))
        cancel(s.timer)
        {:noreply, %{s | waiting: nil, timer: nil}}

      s.active == :once and not :queue.is_empty(s.frames) ->
        {{:value, frame}, frames} = :queue.out(s.frames)
        Kernel.send(s.owner, {:hermetic_memory, self(), frame})
        deliver(%{s | frames: frames, active: false})

      s.active == :once and s.ended != nil ->
        Kernel.send(s.owner, ended(s.ended))
        {:stop, :normal, s}

      true ->
        {:noreply, s}
    end
  end

  defp ended(:closed), do: {:hermetic_memory_closed, self()}
  defp ended({:error, reason}), do: {:hermetic_memory_error, self(), reason}

  defp cancel(nil), do: :ok
  defp cancel(timer), do: Process.cancel_timer(timer)
end
