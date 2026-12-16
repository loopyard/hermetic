defmodule Hermetic.BoundsTest do
  @moduledoc """
  The bounds on memory that need no change to the wire (issue #48): the
  bytes of the other side's calls running at once, and the refusal of a
  bound that could never be met.
  """
  use ExUnit.Case, async: true

  defmodule Slow do
    @moduledoc false
    @behaviour Hermetic.Handler

    @impl true
    def handle_call({:hold, _bytes, ms}, _peer) do
      Process.sleep(ms)
      :held
    end
  end

  @base [protocol: "bounds", transport: :tcp, anyone: true, heartbeat_ms: 50]

  test "calls running hold no more than max_call_bytes: past it the caller is told the other side is busy" do
    listener =
      start_supervised!(
        {Hermetic.Listener,
         @base ++
           [
             handler: Slow,
             port: 0,
             max_frame_bytes: 200_000,
             max_call_bytes: 250_000,
             authenticate: fn _ -> {:ok, :one} end
           ]}
      )

    client =
      start_supervised!(
        {Hermetic.Peer,
         @base ++
           [host: "127.0.0.1", port: Hermetic.address(listener), max_frame_bytes: 200_000]}
      )

    ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^ref, :up}, 5_000

    big = :binary.copy("x", 150_000)
    slow = Task.async(fn -> Hermetic.call(client, {:hold, big, 500}) end)
    until(fn -> match?({:ok, %{running: 1}}, server_info(listener)) end)

    # A second as big would take what is running past 250,000 bytes.
    assert Hermetic.call(client, {:hold, big, 0}) == {:error, {:remote, :busy}}
    # A small one fits beside it.
    assert Hermetic.call(client, {:hold, "small", 0}) == {:ok, :held}

    assert Task.await(slow) == {:ok, :held}
    assert {:ok, %{running: 0, running_bytes: 0}} = server_info(listener)
    assert Hermetic.call(client, {:hold, big, 0}) == {:ok, :held}
  end

  test "a max_call_bytes smaller than a frame is refused at start: such a call could never run" do
    assert_raise ArgumentError,
                 ~r/max_call_bytes: \(1000\) must be at least max_frame_bytes:/,
                 fn ->
                   Hermetic.Listener.start_link(@base ++ [port: 0, max_call_bytes: 1_000])
                 end
  end

  defp server_info(listener) do
    case Hermetic.peers(listener) do
      [{_id, pid}] -> Hermetic.info(pid)
      _ -> nil
    end
  end

  defp until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("not within 5 seconds")
      true -> Process.sleep(10) && until(fun, tries - 1)
    end
  end
end
