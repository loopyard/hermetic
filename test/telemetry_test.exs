defmodule Hermetic.TelemetryTest.Handler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_call({:echo, n}, _peer) when n in 0..100, do: {:echoed, n}
  def handle_call(:boom, _peer), do: raise("boom")

  # Tells the test it runs, then waits for good.
  def handle_call(:hold, peer) do
    send(peer.assigns.test, {:holding, self()})
    # A handler that never answers: its caller goes first.
    Process.sleep(:infinity)
  end

  @impl true
  def handle_cast({:note, n}, peer) when n in 0..100, do: send(peer.assigns.test, {:noted, n})
  def handle_cast(:crash, _peer), do: raise("crash")
end

defmodule Hermetic.TelemetryTest do
  @moduledoc """
  What Hermetic tells `:telemetry`: a connection's up and down, its
  stats at each heartbeat, a call's start and stop on the caller's side,
  a handler's span on the side that runs it, a refusal and a `:busy`.
  Each event's measurements and metadata are as `Hermetic.Telemetry`
  says.
  """
  # Each test hears only the events of protocols named for this file.
  use ExUnit.Case, async: true

  import Hermetic.Test.Helpers

  alias Hermetic.TelemetryTest.Handler
  alias Hermetic.Test.{Greeter, ServerHandler, Wire}

  @moduletag :capture_log

  @name "telemetry_test"

  @events [
    [:hermetic, :call, :start],
    [:hermetic, :call, :stop],
    [:hermetic, :handler, :start],
    [:hermetic, :handler, :stop],
    [:hermetic, :handler, :exception]
  ]

  setup do
    attach(@events, @name)
    listener = listen(@name, handler: Handler)
    %{client: connect(listener, @name, hello: %{id: "t"})}
  end

  # Sends the test each of `events` of the protocol `name`'s connections.
  defp attach(events, name) do
    test = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, meta, _ ->
        if meta.name == name, do: send(test, {:event, event, measurements, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp listen(name, opts) do
    test = self()

    {:ok, listener} =
      Hermetic.listen(
        opts ++
          [
            protocol: name,
            transport: :tcp,
            anyone: true,
            port: 0,
            authenticate: fn h -> {:ok, h[:id] || make_ref(), %{test: test}} end
          ]
      )

    on_exit(fn -> Hermetic.stop(listener) end)
    listener
  end

  # A client of `name`, dialed and not waited for.
  defp dial(listener, name, opts \\ []) do
    {:ok, client} =
      Hermetic.connect(
        opts ++
          [
            protocol: name,
            transport: :tcp,
            anyone: true,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            backoff_ms: {10, 30}
          ]
      )

    on_exit(fn -> Hermetic.stop(client) end)
    client
  end

  defp connect(listener, name, opts), do: wait_up(dial(listener, name, opts))

  test "a call is a start and a stop on the caller's side, joined, with its duration", %{
    client: c
  } do
    assert {:ok, {:echoed, 7}} = Hermetic.call(c, {:echo, 7})

    assert_receive {:event, [:hermetic, :call, :start], start, start_meta}
    assert %{monotonic_time: t0, system_time: wall} = start
    assert is_integer(t0) and is_integer(wall)

    assert %{
             name: "telemetry_test",
             role: :client,
             # A client's connection has no id: the server gives one.
             id: nil,
             version: 1,
             message: :echo,
             telemetry_span_context: context
           } = start_meta

    assert {pid, ref} = context
    assert is_pid(pid) and is_integer(ref)

    assert_receive {:event, [:hermetic, :call, :stop], stop, stop_meta}
    assert %{monotonic_time: t1, duration: duration} = stop
    assert duration == t1 - t0 and duration >= 0

    assert %{
             role: :client,
             message: :echo,
             result: :ok,
             telemetry_span_context: ^context
           } = stop_meta
  end

  test "a call that fails stops with the error its caller was given", %{client: c} do
    assert {:error, :raised} = Hermetic.call(c, :boom)
    assert_receive {:event, [:hermetic, :call, :start], _, %{message: :boom}}
    assert_receive {:event, [:hermetic, :call, :stop], _, %{message: :boom, result: :raised}}
  end

  test "a call whose caller goes stops as :caller_gone", %{client: c} do
    caller = spawn(fn -> Hermetic.call(c, :hold, 60_000) end)
    assert_receive {:holding, _handler}, 2_000
    ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

    assert_receive {:event, [:hermetic, :call, :start], _, %{message: :hold} = meta}
    context = meta.telemetry_span_context

    assert_receive {:event, [:hermetic, :call, :stop], %{duration: duration},
                    %{message: :hold, result: :caller_gone, telemetry_span_context: ^context}},
                   2_000

    assert duration >= 0
  end

  test "a call's handler is a span on the side that runs it", %{client: c} do
    assert {:ok, {:echoed, 3}} = Hermetic.call(c, {:echo, 3})

    assert_receive {:event, [:hermetic, :handler, :start], %{monotonic_time: _, system_time: _},
                    meta}

    assert %{
             name: "telemetry_test",
             role: :server,
             id: "t",
             what: :call,
             message: :echo,
             telemetry_span_context: context
           } = meta

    assert_receive {:event, [:hermetic, :handler, :stop],
                    %{monotonic_time: _, duration: duration},
                    %{what: :call, message: :echo, telemetry_span_context: ^context}}

    assert duration >= 0
  end

  test "a call's handler that raises is an exception event, and its caller is told :raised",
       %{client: c} do
    assert {:error, :raised} = Hermetic.call(c, :boom)

    assert_receive {:event, [:hermetic, :handler, :exception], %{duration: duration},
                    %{
                      role: :server,
                      what: :call,
                      message: :boom,
                      kind: :error,
                      reason: %RuntimeError{message: "boom"},
                      stacktrace: [_ | _]
                    }}

    assert duration >= 0
    refute_received {:event, [:hermetic, :handler, :stop], _, %{message: :boom}}
  end

  test "a cast's handler is a span too, and one that raises an exception event", %{client: c} do
    :ok = Hermetic.cast(c, {:note, 5})
    assert_receive {:noted, 5}

    assert_receive {:event, [:hermetic, :handler, :start], _,
                    %{role: :server, id: "t", what: :cast, message: :note} = meta}

    context = meta.telemetry_span_context

    assert_receive {:event, [:hermetic, :handler, :stop], %{duration: _},
                    %{what: :cast, message: :note, telemetry_span_context: ^context}}

    :ok = Hermetic.cast(c, :crash)

    assert_receive {:event, [:hermetic, :handler, :exception], %{duration: _},
                    %{what: :cast, message: :crash, kind: :error, reason: %RuntimeError{}}}
  end

  test "connections, calls and refusals are reported" do
    name = "telemetry_test.reports"

    attach(
      [[:hermetic, :connection, :up], [:hermetic, :call, :stop], [:hermetic, :refused]],
      name
    )

    listener = listen(name, handler: ServerHandler)
    peer = connect(listener, name, [])
    assert_receive {:event, [:hermetic, :connection, :up], _, %{role: :client, version: 1}}

    {:ok, _} = Hermetic.call(peer, {:grant, "a"})

    assert_receive {:event, [:hermetic, :call, :stop], %{duration: d},
                    %{message: :grant, result: :ok}}
                   when is_integer(d)

    {s, _} = Wire.handshake(Hermetic.address(listener), protocol: name)
    :ok = Wire.send_term(s, {:call, 0, {:launch, 1}, nil})

    assert_receive {:event, [:hermetic, :refused], %{count: 1}, %{what: :call, role: :server}}
  end

  test "every :up is followed by a :down, including when the peer is stopped" do
    name = "telemetry_test.up_down"
    attach([[:hermetic, :connection, :up], [:hermetic, :connection, :down]], name)

    listener = listen(name, handler: Handler)
    client = dial(listener, name, hello: %{id: "c"})
    assert_receive {:event, [:hermetic, :connection, :up], _, %{role: :client}}, 1_000

    Hermetic.stop(client)
    assert_receive {:event, [:hermetic, :connection, :down], _, %{role: :client}}, 1_000
  end

  test "each connection says how it is at every heartbeat, and :telemetry hears a :busy" do
    # A protocol of this test's own: :telemetry hears every connection
    # in the suite, and the name it gives is the protocol's.
    mine = "greeting-stats"
    attach([[:hermetic, :connection, :stats], [:hermetic, :busy]], mine)

    test = self()

    listener =
      listen(mine,
        handler: Greeter,
        max_casts: 1,
        heartbeat_ms: 50,
        dead_after_ms: 2_000,
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid, test: test, shout_ms: 500}} end
      )

    client = connect(listener, mine, hello: %{id: "a"}, heartbeat_ms: 50, dead_after_ms: 2_000)

    # The next heartbeat's, however long a loaded machine takes to beat.
    assert_receive {:event, [:hermetic, :connection, :stats], stats,
                    %{role: :client, name: ^mine}},
                   5_000

    assert %{pending: 0, send_queue: _, quiet_ms: _, bytes_in: _} = stats
    refute Map.has_key?(stats, :status)

    # The server holds one cast at a time and the first is slow: the
    # second is turned away here, and said so.
    assert :ok = Hermetic.cast(client, {:shout, "slow"})
    assert {:error, :busy} = Hermetic.cast(client, {:shout, "again"})

    assert_receive {:event, [:hermetic, :busy], %{count: 1},
                    %{what: :cast, limit: :cast_window, role: :client, name: ^mine}}
  end
end
