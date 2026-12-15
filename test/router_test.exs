defmodule Hermetic.RouterTest.Contract do
  @moduledoc false
  use Hermetic.Contract

  call :charge, [card: :string, cents: :integer], from: :client, reply: [ok: []]
  cast :ping, [], from: :client
  cast :notice, [text: :string], from: :server
end

defmodule Hermetic.RouterTest.Handlers do
  @moduledoc false
  def charge(_card, _cents), do: :ok
  def ping, do: :ok
  def ping(_peer), do: :ok
end

defmodule Hermetic.RouterTest do
  @moduledoc """
  Layer 2: a router is checked against its contract when it compiles, and
  every mistake is reported at the line it is on, not inside Hermetic.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @file_name "bad_router.ex"

  # Compiles a router whose body starts on line 3, after `defmodule` and
  # `use`, so a route's line is its index in `routes` plus 3.
  defp router(routes) do
    n = System.unique_integer([:positive])

    Code.compile_string(
      """
      defmodule Hermetic.RouterTest.R#{n} do
        use Hermetic.Router, contract: Hermetic.RouterTest.Contract, role: :server
        #{Enum.join(routes, "\n  ")}
      end
      """,
      @file_name
    )
  end

  defp router_frame?({_m, _f, _a, location}),
    do: String.ends_with?(to_string(location[:file] || ""), "lib/hermetic/router.ex")

  defp error_with_trace(routes) do
    router(routes)
    flunk("compiled")
  rescue
    error in CompileError -> {error, __STACKTRACE__}
  end

  @ok [
    "call :charge, Hermetic.RouterTest.Handlers, :charge",
    "cast :ping, Hermetic.RouterTest.Handlers, :ping"
  ]

  test "a router that routes every message compiles, with no warning" do
    assert {[{_, _}], []} = Code.with_diagnostics(fn -> router(@ok) end)
  end

  for {what, extra, pattern} <- [
        {"an unknown message", "cast :pong, Hermetic.RouterTest.Handlers, :ping",
         ~r/has no message pong/},
        {"a cast routed as a call", "call :ping, Hermetic.RouterTest.Handlers, :ping",
         ~r/ping is a cast in the contract, not a call/},
        {"a message this side sends", "cast :notice, Hermetic.RouterTest.Handlers, :ping",
         ~r/notice is sent by the server/},
        {"a duplicate route", "cast :ping, Hermetic.RouterTest.Handlers, :ping",
         ~r/ping is routed twice \(first on line 4\)/},
        {"an unknown route option",
         "cast :pong, Hermetic.RouterTest.Handlers, :ping, peers: true",
         ~r/a route takes only peer: true or false/}
      ] do
    test "#{what} is a compile error at its own line, with no trace into the router" do
      {error, trace} = error_with_trace(@ok ++ [unquote(extra)])
      assert Path.basename(error.file) == @file_name
      assert error.line == 5
      assert Exception.message(error) =~ unquote(Macro.escape(pattern))
      refute Enum.any?(trace, &router_frame?/1), inspect(trace)
    end
  end

  test "a message with no route is a compile error at the use line" do
    {error, trace} = error_with_trace(["cast :ping, Hermetic.RouterTest.Handlers, :ping"])
    assert Path.basename(error.file) == @file_name
    assert error.line == 2
    assert Exception.message(error) =~ "no route for charge"
    refute Enum.any?(trace, &router_frame?/1), inspect(trace)
  end

  # A handler is a run-time dependency of the router, so whether its
  # function exists is checked once it is compiled (@after_verify), as a
  # warning at the route's line: `--warnings-as-errors` fails the build.
  for {what, route, pattern} <- [
        {"a missing handler module", "call :charge, Hermetic.RouterTest.Nobody, :charge",
         "charge routes to Hermetic.RouterTest.Nobody, which does not exist"},
        {"a missing handler function", "call :charge, Hermetic.RouterTest.Handlers, :charges",
         "charge routes to Hermetic.RouterTest.Handlers.charges/2, which does not exist"},
        {"a handler of the wrong arity", "call :charge, Hermetic.RouterTest.Handlers, :ping",
         "charge routes to Hermetic.RouterTest.Handlers.ping/2, which does not exist"},
        {"peer: true on a handler without the peer argument",
         "call :charge, Hermetic.RouterTest.Handlers, :charge, peer: true",
         "charge routes to Hermetic.RouterTest.Handlers.charge/3, which does not exist"}
      ] do
    test "#{what} is a warning at the route's own line" do
      routes = ["cast :ping, Hermetic.RouterTest.Handlers, :ping", unquote(route)]
      # Logged as well as collected; the log is not what this checks.
      {result, diagnostics} =
        with_io(:stderr, fn -> Code.with_diagnostics(fn -> router(routes) end) end) |> elem(0)

      assert [{_, _}] = result
      assert [diagnostic] = diagnostics
      assert diagnostic.severity == :warning
      assert Path.basename(diagnostic.file) == @file_name
      assert diagnostic.position == 4
      assert diagnostic.message =~ unquote(pattern)
    end
  end

  test "peer: true passes the peer last" do
    [{router, _}] =
      router([
        "call :charge, Hermetic.RouterTest.Handlers, :charge",
        "cast :ping, Hermetic.RouterTest.Handlers, :ping, peer: true"
      ])

    assert {:ok, {Hermetic.RouterTest.Handlers, :ping, true}} = router.__hermetic_route__(:ping)
    assert Hermetic.Router.dispatch(router, :charge, ["4242", 100], %{}) == :ok
  end
end
