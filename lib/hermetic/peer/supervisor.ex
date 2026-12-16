defmodule Hermetic.Peer.Supervisor do
  @moduledoc false
  # A peer's processes, under one supervisor the peer starts, linked, as
  # it starts:
  #
  #     Hermetic.Peer                 (the process you call; traps exits)
  #     └─ Hermetic.Peer.Supervisor   (:one_for_all, no restarts)
  #        ├─ Task.Supervisor         the call handlers, and the dial (a
  #        │                          client) or the handshake (a server)
  #        ├─ Hermetic.Peer.Writer    once a connection is up
  #        └─ Hermetic.Peer.Inbox     once a connection is up
  #
  # A server peer is one connection, so this is that connection's. A
  # client's outlives each of its connections: the writer and the inbox
  # are the connection's, started when it comes up and stopped when it
  # ends, under ids of their own.
  #
  # Nothing here is restarted: what a connection does when one of its
  # processes ends is the peer's to decide (`Hermetic.Peer.Core`), from
  # its monitor. What this gives is that nothing outlives the peer: its
  # parent is the peer, so however the peer ends (`:normal`, killed
  # outright, without a `terminate/2`), this ends with it and takes every
  # child, each killed outright (`:brutal_kill`), whether it traps exits
  # or not. A child is stopped (`stop/2`) through this, so an ordinary end
  # is no crash report, and a crash is one.
  use Supervisor

  @doc false
  @spec start_link() :: Supervisor.on_start()
  def start_link, do: Supervisor.start_link(__MODULE__, nil)

  @doc "Its task supervisor: where handlers, the dial and the handshake run."
  @spec tasks(pid()) :: pid()
  def tasks(sup) do
    [pid] = for {:tasks, pid, :supervisor, _} <- Supervisor.which_children(sup), do: pid
    pid
  end

  @doc "Start a writer or an inbox (their `child_spec/1`), as `{pid, id}`."
  @spec start(pid(), Supervisor.child_spec()) :: {:ok, {pid(), term()}} | {:error, term()}
  def start(sup, spec) do
    with {:ok, pid} <- Supervisor.start_child(sup, spec), do: {:ok, {pid, spec.id}}
  end

  @doc "Stop one, and wait until it has gone."
  @spec stop(pid(), term()) :: :ok
  def stop(sup, id) do
    _ = Supervisor.terminate_child(sup, id)
    :ok
  catch
    # Gone with the supervisor already.
    :exit, _ -> :ok
  end

  @impl true
  def init(nil) do
    children = [
      %{
        id: :tasks,
        start: {Task.Supervisor, :start_link, [[]]},
        type: :supervisor,
        shutdown: :infinity
      }
    ]

    Supervisor.init(children, strategy: :one_for_all, max_restarts: 0)
  end
end
