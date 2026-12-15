defmodule Hermetic.HandbackTest do
  @moduledoc """
  A cast is told about once (docs/spec.md L5): `cast/2` says `:ok` and it
  is later acknowledged or handed back, or `cast/2` says an error and it
  is never handed back.

  Found by the random whole-connection test on a loaded machine: a peer
  took a cast just before its `by` (its clock read before the deadline),
  was slow to reply, and `cast/2`, which stopped waiting at that same
  `by`, said `{:error, :timeout}` ("won't be sent later"); the cast was
  sent all the same, and handed back when the connection ended.
  """
  use ExUnit.Case, async: false

  defmodule Contract do
    @moduledoc false
    use Hermetic.Contract, name: :handback

    hello([id: {:string, max: 16}], from: :client)
    cast(:big, [items: {:list, :integer, max: 2_000_000}], from: :client)
  end

  defmodule Handlers do
    @moduledoc false
    # Never returns, so the cast is never acknowledged: whatever was taken
    # is handed back when the connection ends.
    def big(_items, peer) do
      send(peer.assigns.test, :handling)
      Process.sleep(:infinity)
    end
  end

  defmodule Router do
    @moduledoc false
    use Hermetic.Router, contract: Hermetic.HandbackTest.Contract, role: :server
    cast(:big, Hermetic.HandbackTest.Handlers, :big, peer: true)
  end

  # Room for one big frame, and no heartbeat to arrive while the client
  # is held still.
  @big [
    max_frame_bytes: 64_000_000,
    max_cast_bytes: 64_000_000,
    max_send_queue_bytes: 64_000_000,
    heartbeat_ms: 30_000,
    dead_after_ms: 60_000
  ]

  @items 300_000

  defp now, do: System.monotonic_time(:millisecond)

  defp until(fun) do
    case fun.() do
      v when v not in [nil, false] -> v
      _ -> until(fun)
    end
  end

  test "a cast its caller gave up on is not handed back; one taken is :ok" do
    test = self()

    {:ok, listener} =
      Hermetic.listen(
        [
          contract: Contract,
          router: Router,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn hello -> {:ok, hello.id, %{test: test}} end
        ] ++ @big
      )

    {:ok, client} =
      Hermetic.connect(
        [
          contract: Contract,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: Hermetic.address(listener),
          hello: %{id: "c"},
          backoff_ms: {5_000, 5_000}
        ] ++ @big
      )

    until(fn -> Hermetic.Test.Peers.info(client).status == :up end)
    client_ref = Hermetic.watch(client)
    assert_receive {:hermetic, ^client_ref, :up}

    # The cast waits in the client's mailbox, the client held still.
    :ok = :sys.suspend(client)
    message = {:big, Enum.to_list(1..@items)}
    caller = Task.async(fn -> Hermetic.cast(client, message) end)
    # Other messages can be waiting too (its writer saying how far it got).
    waiting = fn ->
      {:messages, messages} = Process.info(client, :messages)
      Enum.find_value(messages, fn m -> match?({:"$gen_call", _, {:cast, _, _}}, m) && m end)
    end

    until(fn -> waiting.() != nil end)
    {:"$gen_call", _from, {:cast, _, by}} = waiting.()

    # Let go a little before `by`: the client reads its clock before the
    # deadline, and starts checking a big cast. Held still again there,
    # between reading its clock and answering, until past `by`.
    until(fn -> now() >= by - 300 end)
    :ok = :sys.resume(client)
    until(fn -> Process.info(client, :message_queue_len) == {:message_queue_len, 0} end)
    true = :erlang.suspend_process(client)

    assert Task.yield(caller, 0) == nil,
           "the client answered before it could be held still: make the cast bigger"

    # Held until its caller has given up, or half the second it waits
    # past `by` has gone (it hasn't given up: it waits on, and is answered).
    until(fn -> not Process.alive?(caller.pid) or now() >= by + 500 end)
    true = :erlang.resume_process(client)
    said = Task.await(caller, 10_000)

    # Whether or not it was taken, the connection ends now, and what was
    # taken and not acknowledged is handed back.
    :ok = Hermetic.stop(client)
    assert_receive {:hermetic, ^client_ref, :down}, 5_000

    handed =
      receive do
        {:hermetic, ^client_ref, {:unacknowledged, casts}} -> casts
      after
        0 -> []
      end

    if said == :ok do
      assert handed == [message], "cast/2 said :ok, and it was not handed back"
    else
      assert handed == [],
             "cast/2 said #{inspect(said)}, and it was handed back all the same"
    end

    :ok = Hermetic.stop(listener)
  end
end
