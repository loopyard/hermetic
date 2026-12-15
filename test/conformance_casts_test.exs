defmodule Hermetic.ConformanceCastsTest do
  @moduledoc """
  formal/tla/Casts.tla, tied to lib/hermetic/casts.ex: every trace in
  formal/tla/traces/CastsTrace*.json (TLC's simulation of the model,
  formal/tla/traces.sh) is replayed through `Hermetic.Casts`, and the
  code must do at each step what the model did. See
  `Hermetic.Conformance.Casts` for the mapping and the abstraction.
  """
  use ExUnit.Case, async: true

  alias Hermetic.Conformance

  # Every action of the model, each seen in some trace. SAckBad is not:
  # the model's receiver never says a number it could not have, so no
  # trace has the sender refuse one (casts_rules_test.exs checks that).
  @actions ~w(Init Connect CastDown CastBusy CastTooBig CastSend SBeat SAckOk SNotice SStop SyncCall
              SyncDone Drop LoseFrame RNotice RStop RTake RGap ROverloaded RBeatOk RBeatGap
              RHandle RBeat)

  @files Conformance.files("CastsTrace")

  test "there are traces, made from the model as it is now" do
    assert @files != [], "no traces: run formal/tla/traces.sh"

    for file <- @files do
      {header, _} = Conformance.load(file)

      assert Conformance.stale(header) == [],
             "#{file} was made from an older #{Enum.join(Conformance.stale(header), ", ")}: run formal/tla/traces.sh"
    end
  end

  test "Hermetic.Casts does what Casts.tla does, at every step of every trace" do
    result = Conformance.replay_all(@files, Conformance.Casts, Hermetic.Casts)

    assert result.failures == [],
           Enum.map_join(result.failures, "\n", &Conformance.describe/1)

    assert result.traces > 0
    assert @actions -- MapSet.to_list(result.actions) == [], "actions no trace took"
    IO.puts("\n  Casts.tla: #{result.traces} traces, #{result.steps} steps replayed")
  end
end
