defmodule Hermetic.Peer.Inbox do
  @moduledoc false
  # A connection's casts, handled one at a time, in order, by this side's
  # handler (`Hermetic.Handler`). Each is said handled to the peer
  # (`{:handled, self(), seq, complaint}`) however it ended; what went wrong
  # in it goes back with that, and the peer says what to log of it. Which
  # cast is running is the peer's to know: it handed them over in order.
  use GenServer

  alias Hermetic.{Codec, Handler, Telemetry}

  # Bytes of binaries held after a cast past which it collects at once.
  @big 65_536

  @doc false
  @spec child_spec({module() | nil, pid(), timeout()}) :: Supervisor.child_spec()
  def child_spec({_handler, _owner, _hibernate_after} = args) do
    %{
      id: {__MODULE__, make_ref()},
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      shutdown: :brutal_kill
    }
  end

  @doc false
  @spec start_link({module() | nil, pid(), timeout()}) :: GenServer.on_start()
  def start_link({handler, owner, hibernate_after}),
    do: GenServer.start_link(__MODULE__, {handler, owner}, hibernate_after: hibernate_after)

  @doc "A cast to handle, as its bytes, after those handed over before it."
  @spec cast(pid(), non_neg_integer(), atom(), binary(), map(), map()) :: :ok
  def cast(inbox, seq, name, bytes, peer, meta),
    do: GenServer.cast(inbox, {:cast, seq, name, bytes, peer, meta})

  @doc "A cast not to handle (it was refused), said handled in its turn."
  @spec skip(pid(), non_neg_integer()) :: :ok
  def skip(inbox, seq), do: GenServer.cast(inbox, {:skip, seq})

  @impl true
  def init({handler, owner}), do: {:ok, %{handler: handler, owner: owner}}

  @impl true
  def handle_cast({:skip, seq}, state) do
    send(state.owner, {:handled, self(), seq, nil})
    {:noreply, state}
  end

  # The cast comes as the bytes it travelled as, and is decoded and
  # checked here, not in the peer. One that can't be (an atom this side
  # never loaded, or not plain data) is dropped, and said refused.
  def handle_cast({:cast, seq, name, bytes, peer, meta}, state) do
    complaint =
      case Codec.payload(bytes) do
        {:ok, _name, message} -> run(state, name, message, peer, meta)
        {:error, :not_understood} -> {:cast, name, :refused, :undecodable}
        {:error, :not_plain} -> {:cast, name, :refused, :not_plain}
      end

    # Handled, however it ended: the handler ran to its end.
    send(state.owner, {:handled, self(), seq, complaint})
    {:noreply, state, {:continue, :collect}}
  end

  defp run(state, name, message, peer, meta) do
    result =
      Telemetry.handler(meta, :cast, name, fn ->
        Handler.run(state.handler, :handle_cast, message, peer)
      end)

    # No clause of handle_cast/2 matched it: dropped, and said so.
    if result == :not_understood, do: {:cast, name, :not_understood, nil}
  catch
    kind, reason -> {:cast, name, :raised, {kind, reason, __STACKTRACE__}}
  end

  # A big cast handled: what it held goes now, not at some later
  # collection (an inbox that is then idle may not have one for a long
  # time). An idle one hibernates after `hibernate_after:` besides.
  @impl true
  def handle_continue(:collect, state) do
    {:binary, binaries} = Process.info(self(), :binary)
    held = Enum.reduce(binaries, 0, fn {_, size, _}, sum -> sum + size end)
    if held > @big, do: :erlang.garbage_collect()
    {:noreply, state}
  end
end
