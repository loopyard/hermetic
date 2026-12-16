defmodule Hermetic.SlowLinkTest do
  @moduledoc """
  A healthy link that is slow (issue #42): a frame that takes several
  times `dead_after_ms:`, or `send_timeout:`, to cross is still a
  connection that is there.

  Before, the side reading it heard nothing until the frame was whole and
  went down as `:silent`, and the side writing it had all of the frame
  held to one `send_timeout:` and went down as `{:send, :timeout}`. Each
  side is tried here on its own, the other's limit out of the way.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{ServerHandler, SlowLink, Wire}

  test "reading a big frame over a slow link that is moving is hearing: the connection stays up" do
    test = self()
    # 3 MB at 500 KB/s: about six seconds, three times dead_after, or
    # longer on a busy machine. Writes have all the time they need.
    timing = [heartbeat_ms: 200, dead_after_ms: 2_000, max_frame_bytes: 4_000_000]
    writes = [send_timeout: 60_000]

    {:ok, listener} =
      Hermetic.listen(
        [
          protocol: "demo",
          handler: ServerHandler,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn h -> {:ok, h[:id], %{test: test}} end
        ] ++ timing ++ writes
      )

    link = start_supervised!({SlowLink, to: Hermetic.address(listener), rate: 500_000})

    {:ok, client} =
      Hermetic.connect(
        [
          protocol: "demo",
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: SlowLink.port(link),
          hello: %{id: "slow"}
        ] ++ timing ++ writes
      )

    # Watched once up, so the first thing heard is :up.
    up(client)
    ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^ref, :up}
    server = server(listener, "slow")
    server_ref = Hermetic.watch(server)
    assert_receive {:hermetic, ^server_ref, :up}

    note = :binary.copy("x", 3_000_000)
    started = System.monotonic_time(:millisecond)
    assert :ok = Hermetic.cast(client, {:note, note})
    assert_receive {:note, arrived}, 45_000
    took = System.monotonic_time(:millisecond) - started
    assert arrived == note

    # Long enough that a reader hearing only whole frames would have
    # taken it for silence, more than once over.
    assert took > 2 * timing[:dead_after_ms], "it crossed in #{took} ms: the link was not slow"
    refute_received {:hermetic, ^server_ref, _}
    refute_received {:hermetic, ^ref, _}
    assert :ok = Hermetic.sync(client)

    GenServer.stop(client)
    GenServer.stop(listener)
  end

  test "writing a big frame to a slow reader: send_timeout is a limit on each slice, not the frame" do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: 4, active: false, ip: {127, 0, 0, 1}, recbuf: 131_072])

    {:ok, port} = :inet.port(listen)
    test = self()

    # The other end, by hand: the handshake, then the bytes read 64 KB
    # at a time, 50 ms apart, as a slow network would let them through.
    reader =
      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(listen)
        :ok = Wire.welcome(s, %{}, Wire.max_frame(10_000_000))
        :ok = Wire.send_term(s, Wire.ready())
        :ok = :inet.setopts(s, packet: :raw, buffer: 65_536)
        send(test, :handshaken)
        send(test, {:read, slowly(s, <<>>)})

        receive do
          :close -> :gen_tcp.close(s)
        end
      end)

    {:ok, client} =
      Hermetic.connect(
        protocol: "demo",
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: port,
        # Nothing is heard from the hand-written end: liveness is out of
        # the way, and only the writes are held to a limit. Heartbeats are
        # still written, as the frame is: each waits its turn behind it.
        heartbeat_ms: 200,
        dead_after_ms: 120_000,
        send_timeout: 3_000,
        max_frame_bytes: 10_000_000,
        # A send buffer of a set size: one the kernel grows as it likes
        # can take in much of the frame at once, and then the writer has
        # little left to wait on.
        socket: [sndbuf: 65_536]
      )

    assert_receive :handshaken, 5_000
    up(client)
    ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^ref, :up}

    # 8 MB: six seconds or more to read at that pace, twice send_timeout;
    # each 64 KB slice of it, a read or two.
    note = :binary.copy("x", 8_000_000)
    started = System.monotonic_time(:millisecond)
    assert :ok = Hermetic.cast(client, {:note, note})
    assert_receive {:read, bytes}, 45_000
    took = System.monotonic_time(:millisecond) - started

    # The same bytes packet: 4 would have written: :here, then the cast,
    # with whatever heartbeats came between.
    assert [:here | rest] = frames(bytes)
    assert [{:cast, _seq, {:note, arrived}}] = Enum.reject(rest, &match?({:ping, _, _}, &1))
    assert arrived == note
    assert took > 3_000, "it was read in #{took} ms: the reader was not slow"
    refute_received {:hermetic, ^ref, _}
    assert Hermetic.Test.Peers.info(client).status == :up

    GenServer.stop(client)
    send(reader, :close)
    :gen_tcp.close(listen)
  end

  # What a slow reader reads until the frame it waits for is whole: the
  # pace of a network, not a test waiting on something.
  defp slowly(s, acc) do
    if whole?(acc) do
      acc
    else
      {:ok, data} = :gen_tcp.recv(s, 0, 30_000)
      Process.sleep(50)
      slowly(s, acc <> data)
    end
  end

  # Every frame here whole, and one of them big: the cast.
  defp whole?(bytes), do: whole?(bytes, false)
  defp whole?(<<>>, big?), do: big?

  defp whole?(<<n::32, _::binary-size(n), rest::binary>>, big?),
    do: whole?(rest, big? or n > 1_000_000)

  defp whole?(_, _), do: false

  defp frames(<<>>), do: []

  defp frames(<<n::32, frame::binary-size(n), rest::binary>>),
    do: [Hermetic.Test.Wire.term(frame) | frames(rest)]

  # Asked until it says so, each time a round trip to it.
  defp up(peer) do
    if Hermetic.Test.Peers.info(peer).status != :up, do: up(peer)
  end

  defp server(listener, id) do
    case Hermetic.whereis(listener, id) do
      nil -> server(listener, id)
      pid -> pid
    end
  end
end
