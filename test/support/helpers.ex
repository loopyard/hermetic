defmodule Hermetic.Test.Helpers do
  @moduledoc """
  What every test of a running peer or listener needs: waiting for a
  condition, waiting for a process to go, a peer's status, and a private
  folder. `import Hermetic.Test.Helpers` and use these rather than a copy.

  A test never waits a fixed time for something to happen: it waits for
  the thing itself (`assert_receive`, a monitor's `:DOWN`, or
  `eventually/2`). The one wait that has to be a fixed time is for
  something *not* to happen, and that is `never/2`, named so it reads as
  what it is.
  """

  import ExUnit.Assertions

  @poll 10

  @doc """
  Calls `fun` until it gives something other than `nil` or `false`, and
  gives that; `false` if it hasn't within `timeout` milliseconds (5
  seconds). `assert eventually(fn -> ... end)` waits for a condition on a
  loaded machine as long as it takes, and no longer.
  """
  def eventually(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) >= deadline do
          false
        else
          Process.sleep(@poll)
          poll(fun, deadline)
        end

      value ->
        value
    end
  end

  @doc """
  Whether `fun` stays `nil` or `false` for all of `ms` milliseconds:
  `false` the moment it gives anything else. This is for asserting that
  something does *not* happen, which no message can say, so it waits the
  whole time: `assert never(fn -> up?(client) end, 300)`.
  """
  def never(fun, ms), do: not eventually(fun, ms)

  @doc "Whether `peer` is up now; false for one not running or too busy to say."
  def up?(nil), do: false
  def up?(peer), do: Hermetic.Test.Peers.info(peer).status == :up

  @doc """
  Waits until `peer` is up, watching it rather than polling, and gives
  `peer`. Flunks if it isn't within `timeout` (5 seconds).
  """
  def wait_up(peer, timeout \\ 5_000) do
    ref = Hermetic.watch(peer)
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      await_up(ref, deadline)
    after
      Hermetic.unwatch(ref)
    end

    peer
  end

  defp await_up(ref, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:hermetic, ^ref, :up} -> :ok
      {:hermetic, ^ref, _} -> await_up(ref, deadline)
    after
      left -> flunk("never came up")
    end
  end

  @doc "Waits for `pid` to end, and gives its exit reason. Flunks after `timeout`."
  def gone(pid, timeout \\ 5_000) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, timeout
    reason
  end

  @doc """
  Every peer process a listener runs, whatever it is doing: in its
  handshake, up, or lingering after it was replaced.
  """
  def server_peers(listener) do
    case Hermetic.Test.Listening.peer_sup(listener) do
      nil -> []
      sup -> for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), do: pid
    end
  end

  @doc """
  A new folder only this user can open, removed when the test ends: a
  `:local` listener's socket goes in one.
  """
  def private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
