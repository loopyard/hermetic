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

  describe "arriving and overtaken" do
    test "a peer that has proven an id is arriving under it, and still counted" do
      admission = Admission.new(2) |> Admission.admitted(pid(1)) |> Admission.admitted(pid(2))
      arriving = Admission.arriving(admission, pid(1), :shop)
      assert arriving.handshaking == %{pid(1) => {:arriving, :shop}, pid(2) => true}
      assert Admission.size(arriving) == 2
      assert Admission.admit(arriving) == {:error, :too_many_handshakes}
      refute Admission.overtaken?(arriving, pid(1))
      # One not in its handshake is not put there.
      assert Admission.arriving(admission, pid(9), :shop) == admission
    end

    test "one that registers overtakes every other arriving under its id, and only those" do
      admission =
        Enum.reduce(1..5, Admission.new(5), &Admission.admitted(&2, pid(&1)))
        |> Admission.arriving(pid(1), :shop)
        |> Admission.arriving(pid(2), :shop)
        |> Admission.arriving(pid(3), :shop)
        |> Admission.arriving(pid(4), :bank)

      # pid(5) is still in its handshake: it has proven no id yet.
      assert {others, after_} = Admission.overtaken(admission, pid(2), :shop)
      assert others == [pid(1), pid(3)]

      assert after_.handshaking == %{
               pid(1) => :overtaken,
               pid(2) => {:arriving, :shop},
               pid(3) => :overtaken,
               pid(4) => {:arriving, :bank},
               pid(5) => true
             }

      assert Admission.overtaken?(after_, pid(1)) and Admission.overtaken?(after_, pid(3))
      refute Admission.overtaken?(after_, pid(2)) or Admission.overtaken?(after_, pid(5))
      # Still counted until each is settled, and gone once it is.
      assert Admission.size(after_) == 5
      refute Admission.overtaken?(Admission.settled(after_, pid(1)), pid(1))
    end

    test "one overtaken stays so: proving its id again does not bring it back, and it is overtaken once" do
      admission =
        Admission.new(3)
        |> Admission.admitted(pid(1))
        |> Admission.admitted(pid(2))
        |> Admission.arriving(pid(1), :shop)

      {[overtaken], admission} = Admission.overtaken(admission, pid(2), :shop)
      assert overtaken == pid(1)
      assert Admission.arriving(admission, pid(1), :shop) == admission
      assert Admission.overtaken(admission, pid(2), :shop) == {[], admission}
    end

    property "exactly the others arriving under the id are overtaken, and nothing else changes" do
      check all(
              entries <-
                list_of(
                  tuple(
                    {integer(1..8),
                     one_of([
                       constant(true),
                       constant(:overtaken),
                       tuple({constant(:arriving), member_of([:a, :b])})
                     ])}
                  ),
                  max_length: 8
                ),
              n <- integer(1..8),
              id <- member_of([:a, :b])
            ) do
        handshaking = Map.new(entries, fn {k, v} -> {pid(k), v} end)
        admission = %{handshaking: handshaking, limit: 8}
        {others, after_} = Admission.overtaken(admission, pid(n), id)

        expected =
          for {p, {:arriving, ^id}} <- handshaking, p != pid(n), do: p

        assert others == Enum.sort(expected)
        assert Map.keys(after_.handshaking) == Map.keys(handshaking)
        assert after_.limit == 8

        for {p, was} <- handshaking do
          now = after_.handshaking[p]
          if p in expected, do: assert(now == :overtaken), else: assert(now == was)
        end
      end
    end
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
