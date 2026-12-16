defmodule Hermetic.WriterTest do
  @moduledoc """
  A connection's writer (`Hermetic.Peer.Writer`) over a link that streams:
  small frames waiting behind one another go out in one write (#69), in
  the order they were handed over, and a big frame or a flush behind them
  is done in its turn. What it says it has written is every frame's bytes.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Peer.Writer
  alias Hermetic.Transport

  # A link that streams, and tells the test each write it is given.
  defmodule Recorder do
    @moduledoc false
    def send(test, data) do
      Kernel.send(test, {:wrote, IO.iodata_to_binary(data)})
      :ok
    end
  end

  setup do
    t = %Transport{mod: Recorder, kind: :recorder, socket: self()}
    {:ok, writer} = Writer.start_link({t, self(), true, 60_000})
    on_exit(fn -> if Process.alive?(writer), do: GenServer.stop(writer) end)
    %{writer: writer}
  end

  test "small frames that wait go out in one write, in order, with their lengths", %{writer: w} do
    frames = for n <- 1..10, do: :binary.copy(<<n>>, 100 * n)

    # Held, so they are all waiting when it next runs.
    :ok = :sys.suspend(w)
    for frame <- frames, do: Writer.write(w, frame)
    :ok = :sys.resume(w)

    assert_receive {:wrote, bytes}, 5_000
    assert bytes == IO.iodata_to_binary(for f <- frames, do: [<<byte_size(f)::32>>, f])
    assert_receive {:written, ^w, written}, 5_000
    assert written == Enum.sum(Enum.map(frames, &byte_size/1))
    refute_received {:wrote, _}
  end

  test "a big frame or a flush behind small ones ends the batch, and is done in its turn",
       %{writer: w} do
    small = fn n -> :binary.copy(<<n>>, 10) end
    big = :binary.copy(<<0xBB>>, 200_000)
    ref = make_ref()

    :ok = :sys.suspend(w)
    Writer.write(w, small.(1))
    Writer.write(w, small.(2))
    Writer.write(w, big)
    Writer.write(w, small.(3))
    Writer.flush(w, ref)
    Writer.write(w, small.(4))
    :ok = :sys.resume(w)

    # A second flush, to wait on: the first stays in the mailbox, in its place.
    last = make_ref()
    Writer.flush(w, last)
    assert_receive {:flushed, ^w, ^last}, 5_000

    {:messages, messages} = Process.info(self(), :messages)
    writes = for {:wrote, bytes} <- messages, do: bytes
    frame = fn f -> <<byte_size(f)::32, f::binary>> end

    # On the wire, as packet: 4 would have written them, in order.
    assert IO.iodata_to_binary(writes) ==
             Enum.map_join([small.(1), small.(2), big, small.(3), small.(4)], frame)

    # The two before the big frame went together; the big one in slices.
    assert hd(writes) == frame.(small.(1)) <> frame.(small.(2))
    assert length(writes) > 4

    # The flush came after all handed over before it was written, and
    # before what came after it.
    {before, _} = Enum.split_while(messages, &(not match?({:flushed, _, ^ref}, &1)))
    sent_before = IO.iodata_to_binary(for {:wrote, bytes} <- before, do: bytes)
    assert byte_size(sent_before) == 4 * 4 + 30 + 200_000

    written = for {:written, ^w, n} <- messages, do: n
    assert Enum.sum(written) == 40 + 200_000
  end

  test "a batch is bounded in frames and in bytes", %{writer: w} do
    :ok = :sys.suspend(w)
    for _ <- 1..200, do: Writer.write(w, :binary.copy(<<1>>, 100))
    for _ <- 1..20, do: Writer.write(w, :binary.copy(<<2>>, 16_000))
    :ok = :sys.resume(w)
    Writer.flush(w, make_ref())
    assert_receive {:flushed, ^w, _}, 5_000

    {:messages, messages} = Process.info(self(), :messages)
    sizes = for {:wrote, bytes} <- messages, do: byte_size(bytes)
    assert Enum.sum(sizes) == 200 * 104 + 20 * 16_004
    # At most 64 frames in a write, and no more than a slice and a frame.
    assert Enum.all?(sizes, &(&1 <= 64 * 104 or &1 <= 65_536 + 16_004))
    assert hd(sizes) == 64 * 104
    assert Enum.max(sizes) <= 65_536 + 16_004
  end
end
