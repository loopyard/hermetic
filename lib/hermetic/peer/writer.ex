defmodule Hermetic.Peer.Writer do
  @moduledoc false
  # A connection's writer: frames, in the order handed over, to the
  # socket, so the peer never waits on a write and keeps reading
  # (`Hermetic.Outbox` counts what it holds).
  #
  # Over a link that streams (`Hermetic.Transport.stream/1`), a frame goes
  # out as its 4-byte length and then slices of @slice bytes, each its own
  # write: `send_timeout:` is a limit on a slice, so a big frame on a slow
  # link that is moving gets through, and one whose reader has stopped is
  # still cut off. The bytes are those `packet: 4` would have written.
  # Over a link that carries whole frames, a frame is one write.
  #
  # Small frames that wait behind one another (replies, acks and casts
  # under load) go in one write over a link that streams: at most
  # @batch_frames of them, of at most @small bytes each and @slice bytes
  # in all. Only those that come next, in order, are taken: a big frame
  # or a flush behind them ends the batch and is done in its turn.
  #
  # It says how far it has got (`{:written, self(), bytes}`, bytes of
  # frames, not of lengths) every @report_bytes and whenever it runs out.
  # A write that fails (the socket closed, or `send_timeout:` passed, which
  # closes it) is said (`{:hermetic_send_failed, t, reason}`), and it ends.
  use GenServer

  alias Hermetic.Transport
  alias Hermetic.Transport.Frames

  # How much of a frame goes in one write.
  @slice 65_536
  # How often it says how far it has got while it has more to write.
  @report_bytes 65_536
  # Frames written together, and how big each may be to join.
  @small 16_384
  @batch_frames 64

  @doc false
  @spec child_spec({Transport.t(), pid(), boolean(), timeout()}) :: Supervisor.child_spec()
  def child_spec({_t, _owner, _stream?, _hibernate_after} = args) do
    %{
      id: {__MODULE__, make_ref()},
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      shutdown: :brutal_kill
    }
  end

  @doc false
  @spec start_link({Transport.t(), pid(), boolean(), timeout()}) :: GenServer.on_start()
  def start_link({t, owner, stream?, hibernate_after}),
    do: GenServer.start_link(__MODULE__, {t, owner, stream?}, hibernate_after: hibernate_after)

  @doc "Hand it a frame to write."
  @spec write(pid(), binary()) :: :ok
  def write(writer, bytes), do: GenServer.cast(writer, {:write, bytes})

  @doc "Ask it to say `{:flushed, writer, ref}` once all handed to it so far is written."
  @spec flush(pid(), reference()) :: :ok
  def flush(writer, ref), do: GenServer.cast(writer, {:flush, ref})

  @impl true
  def init({t, owner, stream?}), do: {:ok, %{t: t, owner: owner, stream?: stream?, done: 0}}

  @impl true
  def handle_cast({:write, bytes}, %{stream?: true} = state) when byte_size(bytes) <= @small,
    do: batch(state, [[Frames.header(byte_size(bytes)), bytes]], byte_size(bytes), 1)

  def handle_cast({:write, bytes}, state) do
    case write_frame(state, bytes) do
      {:ok, state} ->
        state =
          if state.done >= @report_bytes, do: report(state), else: state

        # A big frame written: what it held goes now. Otherwise, run out:
        # said once nothing else waits (the timeout of 0).
        if byte_size(bytes) > @slice,
          do: {:noreply, state, {:continue, :collect}},
          else: {:noreply, state, 0}

      {:error, reason} ->
        send(state.owner, {:hermetic_send_failed, state.t, reason})
        {:stop, :normal, state}
    end
  end

  def handle_cast({:flush, ref}, state) do
    state = report(state)
    send(state.owner, {:flushed, self(), ref})
    {:noreply, state}
  end

  # More small frames, if they are next in the mailbox; then one write of
  # them all (`acc` is newest first). Whatever else is next is handled as
  # it would have been, after the write.
  defp batch(state, acc, n, k) when k < @batch_frames and n < @slice do
    receive do
      {:"$gen_cast", {:write, bytes}} when byte_size(bytes) <= @small ->
        batch(
          state,
          [[Frames.header(byte_size(bytes)), bytes] | acc],
          n + byte_size(bytes),
          k + 1
        )

      {:"$gen_cast", next} ->
        with {:noreply, state, _} <- write_batch(state, acc, n), do: handle_cast(next, state)
    after
      0 -> write_batch(state, acc, n)
    end
  end

  defp batch(state, acc, n, _k), do: write_batch(state, acc, n)

  defp write_batch(state, acc, n) do
    case Transport.send(state.t, :lists.reverse(acc)) do
      :ok ->
        state = %{state | done: state.done + n}
        state = if state.done >= @report_bytes, do: report(state), else: state
        {:noreply, state, 0}

      {:error, reason} ->
        send(state.owner, {:hermetic_send_failed, state.t, reason})
        {:stop, :normal, state}
    end
  end

  @impl true
  def handle_continue(:collect, state) do
    :erlang.garbage_collect()
    {:noreply, state, 0}
  end

  @impl true
  def handle_info(:timeout, state), do: {:noreply, report(state)}

  defp write_frame(%{stream?: false} = state, bytes) do
    with :ok <- Transport.send(state.t, bytes),
         do: {:ok, %{state | done: state.done + byte_size(bytes)}}
  end

  defp write_frame(state, bytes) do
    size = byte_size(bytes)
    first = min(size, @slice)

    with :ok <- Transport.send(state.t, [Frames.header(size), binary_part(bytes, 0, first)]) do
      slices(progress(state, first), bytes, first, size)
    end
  end

  defp slices(state, _bytes, at, size) when at >= size, do: {:ok, state}

  defp slices(state, bytes, at, size) do
    n = min(size - at, @slice)

    with :ok <- Transport.send(state.t, binary_part(bytes, at, n)),
         do: slices(progress(state, n), bytes, at + n, size)
  end

  # Said as it goes, so what the outbox counts drains while a big frame
  # is still being written.
  defp progress(state, n) do
    state = %{state | done: state.done + n}
    if state.done >= @report_bytes, do: report(state), else: state
  end

  defp report(%{done: 0} = state), do: state

  defp report(state) do
    send(state.owner, {:written, self(), state.done})
    %{state | done: 0}
  end
end
