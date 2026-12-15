defmodule Hermetic.ConformanceCoreTest do
  @moduledoc """
  formal/tla/Peer.tla's connections, tied to lib/hermetic/peer/core.ex:
  every trace in formal/tla/traces/PeerTrace*.json is replayed through
  `Hermetic.Peer.Core.handle/2`, one core for the client and one for each
  server peer. At each step the code must send the frames the model
  sent, answer the callers the model answered (with the answer made for
  that call), and be where the model is: up, down or gone, waiting on
  the same calls, running the same handlers. See
  `Hermetic.Conformance.Core` for the mapping and the abstraction.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Conformance

  # The actions a peer decides, each seen in some trace.
  @actions ~w(Connect Abandon ServerReady ClientUp ServerHere Overtaken HandshakeEnd Replaced
              Down Stop RequestDown RequestLate RequestBusy RequestSend
              Timeout CallerGone DeliverRun DeliverBusy DeliverAnswer DeliverLate
              DeliverCancel HandlerDeadline HandleAnswer HandleDown)

  @files Conformance.files("PeerTrace")

  test "there are traces, made from the model as it is now" do
    assert @files != [], "no traces: run formal/tla/traces.sh"

    for file <- @files do
      {header, _} = Conformance.load(file)

      assert Conformance.stale(header) == [],
             "#{file} was made from an older #{Enum.join(Conformance.stale(header), ", ")}: run formal/tla/traces.sh"
    end
  end

  test "Hermetic.Peer.Core does what Peer.tla's peers do, at every step of every trace" do
    result = Conformance.replay_all(@files, Conformance.Core, Hermetic.Peer.Core)

    assert result.failures == [],
           Enum.map_join(result.failures, "\n", &Conformance.describe/1)

    assert result.traces > 0
    assert @actions -- MapSet.to_list(result.actions) == [], "actions no trace took"
    IO.puts("\n  Peer.tla (the peers): #{result.traces} traces, #{result.steps} steps replayed")
  end
end
