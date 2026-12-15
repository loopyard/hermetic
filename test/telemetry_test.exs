defmodule Hermetic.TelemetryTest.Contract do
  use Hermetic.Contract, name: :telemetry_test

  hello([id: {:string, max: 16}], from: :client)

  call(:echo, [n: {:integer, min: 0, max: 100}], from: :client, reply: [echoed: [n: :integer]])
  call(:boom, [], from: :client, reply: [done: []])
  call(:hold, [], from: :client, reply: [done: []])
  cast(:note, [n: {:integer, min: 0, max: 100}], from: :client)
  cast(:crash, [], from: :client)
end

defmodule Hermetic.TelemetryTest.Handlers do
  @moduledoc false

  def echo(n), do: {:echoed, n}
  def boom, do: raise("boom")

  # Tells the test it runs, then waits for good.
  def hold(peer) do
    send(peer.assigns.test, {:holding, self()})
    Process.sleep(:infinity)
  end

  def note(n, peer), do: send(peer.assigns.test, {:noted, n})
  def crash, do: raise("crash")
end

defmodule Hermetic.TelemetryTest.Router do
  use Hermetic.Router, contract: Hermetic.TelemetryTest.Contract, role: :server
  call(:echo, Hermetic.TelemetryTest.Handlers, :echo)
  call(:boom, Hermetic.TelemetryTest.Handlers, :boom)
  call(:hold, Hermetic.TelemetryTest.Handlers, :hold, peer: true)
  cast(:note, Hermetic.TelemetryTest.Handlers, :note, peer: true)
  cast(:crash, Hermetic.TelemetryTest.Handlers, :crash)
end

defmodule Hermetic.TelemetryTest do
  @moduledoc """
  What Hermetic tells `:telemetry` of calls and handlers: each event's
  measurements and metadata, as `Hermetic.Telemetry` says.
  """
  use ExUnit.Case, async: false

  alias Hermetic.TelemetryTest.{Contract, Router}

  @moduletag :capture_log

  @events [
    [:hermetic, :call, :start],
    [:hermetic, :call, :stop],
    [:hermetic, :handler, :start],
    [:hermetic, :handler, :stop],
    [:hermetic, :handler, :exception]
  ]

  setup do
    test = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      @events,
      fn event, measurements, meta, _ ->
        # This contract's connections only.
        if meta.name == Contract.__hermetic__(:name),
          do: send(test, {:event, event, measurements, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, l} =
      Hermetic.listen(
        contract: Contract,
        router: Router,
        transport: :tcp,
        anyone: true,
        port: 0,
        authenticate: fn h -> {:ok, h.id, %{test: test}} end
      )

    on_exit(fn -> Hermetic.stop(l) end)

    {:ok, c} =
      Hermetic.connect(
        contract: Contract,
        transport: :tcp,
        anyone: true,
        host: "127.0.0.1",
        port: Hermetic.port(l),
        hello: %{id: "t"},
        backoff_ms: {10, 30}
      )

    on_exit(fn -> Hermetic.stop(c) end)
    :ok = Hermetic.monitor(c)
    up(c)
    %{client: c}
  end

  # The first word from monitor/1 can be :down, before it comes :up.
  defp up(c) do
    receive do
      {:hermetic, ^c, :up} -> :ok
      {:hermetic, ^c, :down} -> up(c)
    after
      5_000 -> flunk("never came up")
    end
  end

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
             shared: :all,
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
end
