defmodule Hermetic.ConformanceCallsTest do
  @moduledoc """
  formal/tla/Peer.tla's call tables, tied to lib/hermetic/calls.ex:
  every trace in formal/tla/traces/PeerTrace*.json (TLC's simulation of
  the model, formal/tla/traces.sh) is replayed through `Hermetic.Calls`,
  and the code must do at each step what the model's Calls* operators
  did. See `Hermetic.Conformance.Calls` for the mapping and the
  abstraction. Only the call tables: conformance_core_test.exs replays the
  same traces through the whole of `Hermetic.Peer.Core`.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Conformance

  # The actions that touch the call table, each seen in some trace.
  @actions ~w(RequestSend RequestBusy Timeout DeliverAnswer DeliverLate CallerGone Down)

  @files Conformance.files("PeerTrace")

  test "there are traces, made from the model as it is now" do
    assert @files != [], "no traces: run formal/tla/traces.sh"

    for file <- @files do
      {header, _} = Conformance.load(file)

      assert Conformance.stale(header) == [],
             "#{file} was made from an older #{Enum.join(Conformance.stale(header), ", ")}: run formal/tla/traces.sh"
    end
  end

  test "Hermetic.Calls does what Peer.tla's call tables do, at every step of every trace" do
    result = Conformance.replay_all(@files, Conformance.Calls, Hermetic.Calls)

    assert result.failures == [],
           Enum.map_join(result.failures, "\n", &Conformance.describe/1)

    assert result.traces > 0
    assert @actions -- MapSet.to_list(result.actions) == [], "actions no trace took"
    IO.puts("\n  Peer.tla (call tables): #{result.traces} traces, #{result.steps} steps replayed")
  end
end
