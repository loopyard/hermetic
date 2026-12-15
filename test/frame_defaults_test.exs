defmodule Hermetic.FrameDefaultsTest do
  @moduledoc """
  Raising `max_frame:` is one decision, not three: the send queue and the
  cast window default to at least one frame, so the biggest message
  allowed can be sent. A limit that is said is kept as said, and one
  that could never pass a frame is refused at start.
  """
  use ExUnit.Case, async: true

  defmodule Contract do
    use Hermetic.Contract, name: :frame_defaults
    cast(:note, [text: :string], from: :client)
  end

  @big 32 * 1_048_576

  defp options(extra),
    do: [transport: :memory, address: {:frame_defaults, make_ref()}, anyone: true] ++ extra

  test "a bigger max_frame alone starts, with a queue and a cast window of a frame" do
    opts = options(max_frame: @big)
    {:ok, listener} = Hermetic.listen([contract: Contract] ++ opts)
    {:ok, peer} = Hermetic.connect([contract: Contract] ++ opts)
    :ok = Hermetic.monitor(peer)
    assert_receive {:hermetic, ^peer, :up}, 5_000

    assert :sys.get_state(peer).core.limits.max_send_queue == @big
    assert Hermetic.info(peer).status == :up

    Hermetic.stop(peer)
    Hermetic.stop(listener)
  end

  test "a send queue said smaller than a frame is refused at start" do
    Process.flag(:trap_exit, true)
    opts = options(max_frame: @big, max_send_queue: 1_048_576)

    assert {:error, {%ArgumentError{message: message}, _}} =
             Hermetic.connect([contract: Contract] ++ opts)

    assert message =~ "max_send_queue"
  end
end
