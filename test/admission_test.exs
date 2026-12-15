defmodule Hermetic.AdmissionTest do
  @moduledoc """
  The listener's limit on handshakes in progress (`max_handshakes:`), as
  data: direct cases, and a property over random runs.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Listener.Admission

  # Pids that need no process: they are only kept and compared.
  defp pid(n), do: :erlang.list_to_pid(~c"<0.#{100_000 + n}.0>")

  test "a connection is let in until `limit` are in their handshake" do
    admission = Admission.new(2)
    assert Admission.admit(admission) == :ok
    admission = Admission.admitted(admission, pid(1))
    assert Admission.admit(admission) == :ok
    admission = Admission.admitted(admission, pid(2))
    assert Admission.size(admission) == 2
    assert Admission.admit(admission) == {:error, :too_many_handshakes}
    # Not even by asking: one past the limit is never taken.
    assert_raise FunctionClauseError, fn -> Admission.admitted(admission, pid(3)) end
  end

  test "a peer whose handshake is over makes room, and one that was not there changes nothing" do
    full = Admission.new(2) |> Admission.admitted(pid(1)) |> Admission.admitted(pid(2))
    assert Admission.settled(full, pid(9)) == full

    one = Admission.settled(full, pid(1))
    assert Admission.size(one) == 1
    assert Admission.admit(one) == :ok
    # Settled twice (it registered, and later it went): as once.
    assert Admission.settled(one, pid(1)) == one
  end

  test "the same peer admitted again is still one" do
    admission = Admission.new(2) |> Admission.admitted(pid(1)) |> Admission.admitted(pid(1))
    assert Admission.size(admission) == 1
  end

  test "a limit of none is refused" do
    assert_raise FunctionClauseError, fn -> Admission.new(0) end
  end

  property "no more than the limit are ever in their handshake, and those in it are those let in and not yet settled" do
    check all(
            limit <- integer(1..4),
            steps <- list_of(tuple({member_of([:admit, :settle]), integer(1..8)}))
          ) do
      Enum.reduce(steps, {Admission.new(limit), MapSet.new()}, fn step, {admission, model} ->
        {admission, model} =
          case step do
            {:admit, n} ->
              case Admission.admit(admission) do
                :ok ->
                  assert MapSet.size(model) < limit
                  {Admission.admitted(admission, pid(n)), MapSet.put(model, pid(n))}

                {:error, :too_many_handshakes} ->
                  assert MapSet.size(model) == limit
                  {admission, model}
              end

            {:settle, n} ->
              {Admission.settled(admission, pid(n)), MapSet.delete(model, pid(n))}
          end

        assert Admission.size(admission) <= limit
        assert MapSet.new(Map.keys(admission.handshaking)) == model
        {admission, model}
      end)
    end
  end
end
