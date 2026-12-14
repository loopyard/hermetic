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
  Start a listener linked to nothing, as `GenServer.start/2` did when a
  listener was one process: `{:ok, pid}` or `{:error, reason}`.
  """
  def start(opts) do
    trapping = Process.flag(:trap_exit, true)

    result =
      case Hermetic.Listener.start_link(opts) do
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
end
