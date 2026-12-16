defmodule Hermetic.FrameDefaultsTest do
  @moduledoc """
  Raising `max_frame_bytes:` is one decision, not three: the send queue and the
  cast window default to at least one frame, so the biggest message
  allowed can be sent. A limit that is said is kept as said, and one
  that could never pass a frame is refused at start.
  """
  use ExUnit.Case, async: true

  defmodule Handler do
    @behaviour Hermetic.Handler

    @impl true
    def handle_cast({:note, text}, peer) when is_binary(text),
      do: send(peer.assigns.test, {:noted, byte_size(text)})
  end

  @big 32 * 1_048_576

  defp options(extra),
    do: [transport: :memory, address: {:frame_defaults, make_ref()}, anyone: true] ++ extra

  test "a bigger max_frame alone starts, with a queue and a cast window of a frame" do
    opts = options(max_frame_bytes: @big)
    {:ok, listener} = Hermetic.listen([protocol: "frame_defaults"] ++ opts)
    {:ok, peer} = Hermetic.connect([protocol: "frame_defaults"] ++ opts)
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}, 5_000

    assert :sys.get_state(peer).core.limits.max_send_queue == @big
    assert Hermetic.Test.Peers.info(peer).status == :up

    Hermetic.stop(peer)
    Hermetic.stop(listener)
  end

  test "a cast bigger than the usual window goes, with max_frame alone" do
    test = self()

    opts = options(max_frame_bytes: @big)

    {:ok, listener} =
      Hermetic.listen(
        [
          protocol: "frame_defaults",
          handler: Handler,
          authenticate: fn _hello -> {:ok, "a", %{test: test}} end
        ] ++ opts
      )

    {:ok, peer} = Hermetic.connect([protocol: "frame_defaults"] ++ opts)
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}, 5_000

    # 20 MB: past the 16 MB a window is when nothing is said, under the frame.
    text = String.duplicate("x", 20 * 1_048_576)
    assert :ok = Hermetic.cast(peer, {:note, text})
    assert_receive {:noted, 20_971_520}, 30_000

    Hermetic.stop(peer)
    Hermetic.stop(listener)
  end

  test "a send queue said smaller than a frame is refused at start" do
    Process.flag(:trap_exit, true)
    opts = options(max_frame_bytes: @big, max_send_queue_bytes: 1_048_576)

    assert %ArgumentError{message: message} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect([protocol: "frame_defaults"] ++ opts)
             end)

    assert message =~ "max_send_queue"
  end
end
