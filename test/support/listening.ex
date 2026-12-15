defmodule Hermetic.Test.Listening do
  @moduledoc """
  A listener's insides, for tests that look at them. A listener is a
  supervisor of three (`Hermetic.Listener`): the registrar, whose state is
  what was the listener's (`listen`, `ids`, `pids`, `retired`, ...), the
  peers' DynamicSupervisor, and the acceptor.
  """

  @doc "The registrar: the process whose state is the listener's."
  def registrar(listener), do: Hermetic.Listener.parts(listener).registrar

  @doc "The DynamicSupervisor of the listener's peers."
  def peer_sup(listener), do: Hermetic.Listener.parts(listener).peers

  @doc "The process that accepts connections."
  def acceptor(listener), do: Hermetic.Listener.parts(listener).acceptor

  @doc "The listener's state: the registrar's."
  def state(listener), do: :sys.get_state(registrar(listener))

  @doc "Change the listener's state: the registrar's."
  def replace_state(listener, fun), do: :sys.replace_state(registrar(listener), fun)

  @doc """
  The listener's peers, once it has `count` of them. A client is up as
  soon as it has its `:ready`; its server peer is among the listener's
  only when it has read the client's `:here`, a moment later. So a test
  that has seen its client up and wants its server peer waits for it
  here. Raises if they are not there within 5 seconds.
  """
  def peers(listener, count \\ 1, tries \\ 500) do
    case Hermetic.peers(listener) do
      peers when length(peers) >= count ->
        peers

      peers when tries == 0 ->
        raise "the listener has #{length(peers)} peers, not #{count}: #{inspect(peers)}"

      _ ->
        Process.sleep(10)
        peers(listener, count, tries - 1)
    end
  end

  @doc "The peer under `id`, once the listener has it (see `peers/2`)."
  def whereis(listener, id, tries \\ 500) do
    case Hermetic.whereis(listener, id) do
      nil when tries == 0 ->
        raise "the listener has no peer under #{inspect(id)}"

      nil ->
        Process.sleep(10)
        whereis(listener, id, tries - 1)

      pid ->
        pid
    end
  end

  @doc """
  Start a listener linked to nothing, as `GenServer.start/2` did when a
  listener was one process: `{:ok, pid}` or `{:error, reason}`. Options
  refused in the caller (an `ArgumentError`) are `{:error, {exception,
  stacktrace}}`, as `GenServer.start/2` gives a raise in `init/1`.
  """
  def start(opts) do
    trapping = Process.flag(:trap_exit, true)

    result =
      case start_or_raised(opts) do
        {:ok, pid} ->
          Process.unlink(pid)
          {:ok, pid}

        other ->
          receive do
            {:EXIT, _, {:shutdown, {:failed_to_start_child, _, _}}} -> :ok
          after
            100 -> :ok
          end

          other
      end

    Process.flag(:trap_exit, trapping)
    result
  end

  defp start_or_raised(opts) do
    Hermetic.Listener.start_link(opts)
  rescue
    error in ArgumentError -> {:error, {error, __STACKTRACE__}}
  end
end
