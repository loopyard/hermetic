defmodule Hermetic.CastsRulesTest do
  @moduledoc """
  The rules of casts (`Hermetic.Casts`), as data: the properties the
  model in `formal/tla/Casts.tla` checks of the design, checked here of
  the code, over random runs of a sender, a receiver and a link that can
  end at any moment.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Hermetic.Casts

  describe "a sender" do
    test "numbers from one, holds what it sent, and lets go what is acknowledged" do
      s = Casts.sender(3)
      assert {:ok, 1} = Casts.next(s)
      s = Casts.sent(s, 1, :a)
      {:ok, 2} = Casts.next(s)
      s = Casts.sent(s, 2, :b)
      assert Casts.unacknowledged(s) == [:a, :b]
      assert {:ok, s} = Casts.acked(s, 1)
      assert Casts.unacknowledged(s) == [:b]
      assert Casts.settled?(s, 1)
      refute Casts.settled?(s, 2)
    end

    test "is busy at a whole window unacknowledged, and not a cast before" do
      s = Enum.reduce(1..3, Casts.sender(3), &Casts.sent(&2, &1, &1))
      assert {:error, :busy} = Casts.next(s)
      {:ok, s} = Casts.acked(s, 1)
      assert {:ok, 4} = Casts.next(s)
    end

    test "refuses an acknowledgement of what it never sent, or one that goes back" do
      s = Enum.reduce(1..2, Casts.sender(3), &Casts.sent(&2, &1, &1))
      assert {:error, :bad_ack} = Casts.acked(s, 3)
      {:ok, s} = Casts.acked(s, 2)
      assert {:error, :bad_ack} = Casts.acked(s, 1)
      assert {:error, :bad_ack} = Casts.acked(s, -1)
      assert {:error, :bad_ack} = Casts.acked(s, :all)
      assert {:error, :bad_ack} = Casts.acked(s, 2.0)
      # The same one again is no harm: a heartbeat says it over.
      assert {:ok, ^s} = Casts.acked(s, 2)
    end
  end

  describe "a receiver" do
    test "takes casts only in order: a number skipped, said twice, or not a number is a gap" do
      r = Casts.receiver(3)
      assert {:error, :gap} = Casts.arrived(r, 2)
      assert {:error, :gap} = Casts.arrived(r, 0)
      assert {:error, :gap} = Casts.arrived(r, :one)
      # Found by the Lean proof: 1.0 == 1, and a float is no cast's number.
      assert {:error, :gap} = Casts.arrived(r, 1.0)
      assert {:error, :gap} = Casts.check(r, 0.0)
      {:ok, r} = Casts.arrived(r, 1)
      assert {:error, :gap} = Casts.arrived(r, 1)
      assert {:error, :gap} = Casts.arrived(r, 3)
    end

    test "is overloaded by one cast past its window, unhandled" do
      r = Enum.reduce(1..3, Casts.receiver(3), fn n, r -> elem(Casts.arrived(r, n), 1) end)
      assert {:error, :overloaded} = Casts.arrived(r, 4)
      r = Casts.handled(r, 1)
      assert {:ok, _} = Casts.arrived(r, 4)
    end

    test "knows from a heartbeat that the last cast sent never came" do
      {:ok, r} = Casts.arrived(Casts.receiver(3), 1)
      assert :ok = Casts.check(r, 1)
      assert {:error, :gap} = Casts.check(r, 2)
      assert {:error, :gap} = Casts.check(r, 0)
    end

    test "acknowledges when it has caught up, or every half window, never what it only received" do
      r = Enum.reduce(1..4, Casts.receiver(4), fn n, r -> elem(Casts.arrived(r, n), 1) end)
      assert Casts.due(r) == nil
      r = Casts.handled(r, 1)
      # One of four handled, three waiting: not yet.
      assert Casts.due(r) == nil
      r = Casts.handled(r, 2)
      assert {:ack, 2, r} = Casts.due(r)
      assert Casts.due(r) == nil
      r = r |> Casts.handled(3) |> Casts.handled(4)
      # Caught up.
      assert {:ack, 4, _} = Casts.due(r)
    end
  end

  # One step of a run: the sender casts, a frame crosses, the receiver
  # handles one, an acknowledgement crosses, or the link ends.
  defp step, do: member_of([:cast, :deliver, :handle, :ack, :ack, :deliver, :handle, :cut])

  property "every cast said :ok is acknowledged or handed back, never both; acknowledged was handled; handled in order, once" do
    check all(
            window <- integer(1..4),
            steps <- list_of(step(), max_length: 80),
            max_runs: 500
          ) do
      start = %{
        s: Casts.sender(window),
        r: Casts.receiver(window),
        # Frames written and not yet read, each way.
        to_r: [],
        to_s: [],
        # Casts the receiver holds unhandled, oldest first.
        inbox: [],
        id: 0,
        ok: [],
        busy: [],
        handled: [],
        acked: [],
        back: [],
        cut: false
      }

      final =
        Enum.reduce_while(steps, start, fn step, m ->
          m = run(step, m, window)
          if m.cut, do: {:halt, m}, else: {:cont, m}
        end)

      # The connection ends, here if not before: what is held is handed back.
      final = if final.cut, do: final, else: run(:cut, final, window)

      # A1: each :ok cast is in exactly one of acknowledged and handed back.
      assert Enum.sort(final.acked ++ final.back) == Enum.sort(final.ok)
      assert final.acked -- final.back == final.acked
      # Handed back oldest first.
      assert final.back == Enum.sort(final.back)
      # A2: acknowledged was handled.
      assert final.acked -- final.handled == []
      # A4: handled in the order sent, a prefix of it, each once.
      assert final.handled == Enum.take(Enum.reverse(final.ok), length(final.handled))
      # A5: one told :busy was never handled.
      assert final.busy -- final.handled == final.busy
    end
  end

  defp run(:cast, m, _window) do
    id = m.id + 1

    case Casts.next(m.s) do
      {:ok, seq} ->
        %{m | id: id, s: Casts.sent(m.s, seq, id), to_r: m.to_r ++ [{seq, id}], ok: [id | m.ok]}

      {:error, :busy} ->
        # A6: busy exactly at a whole window unacknowledged.
        assert m.s.next - m.s.acked == m.s.window
        %{m | id: id, busy: [id | m.busy]}
    end
  end

  defp run(:deliver, %{to_r: [{seq, id} | rest]} = m, window) do
    # An honest sender never overloads the receiver or leaves a gap.
    assert {:ok, r} = Casts.arrived(m.r, seq)
    assert length(m.inbox) < window
    %{m | r: r, to_r: rest, inbox: m.inbox ++ [{seq, id}]}
  end

  defp run(:handle, %{inbox: [{seq, id} | rest]} = m, _window) do
    r = Casts.handled(m.r, seq)

    case Casts.due(r) do
      {:ack, n, r} -> %{m | r: r, inbox: rest, handled: m.handled ++ [id], to_s: m.to_s ++ [n]}
      nil -> %{m | r: r, inbox: rest, handled: m.handled ++ [id]}
    end
  end

  defp run(:ack, %{to_s: [n | rest]} = m, _window) do
    held = Casts.unacknowledged(m.s)
    assert {:ok, s} = Casts.acked(m.s, n)
    %{m | s: s, to_s: rest, acked: m.acked ++ (held -- Casts.unacknowledged(s))}
  end

  defp run(:cut, m, _window), do: %{m | cut: true, back: Casts.unacknowledged(m.s)}
  defp run(_step, m, _window), do: m
end
