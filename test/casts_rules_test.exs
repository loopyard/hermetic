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
      s = Casts.sender(3, 100)
      assert {:ok, 1} = Casts.next(s, 10)
      s = Casts.sent(s, 1, :a, 10)
      {:ok, 2} = Casts.next(s, 10)
      s = Casts.sent(s, 2, :b, 10)
      assert Casts.unacknowledged(s) == [:a, :b]
      assert {:ok, s} = Casts.acked(s, 1)
      assert Casts.unacknowledged(s) == [:b]
      assert Casts.settled?(s, 1)
      refute Casts.settled?(s, 2)
    end

    test "is busy at a whole window unacknowledged, and not a cast before" do
      s = Enum.reduce(1..3, Casts.sender(3, 100), &Casts.sent(&2, &1, &1, 1))
      assert {:error, :busy} = Casts.next(s, 1)
      {:ok, s} = Casts.acked(s, 1)
      assert {:ok, 4} = Casts.next(s, 1)
    end

    test "refuses an acknowledgement of what it never sent, or one that goes back" do
      s = Enum.reduce(1..2, Casts.sender(3, 100), &Casts.sent(&2, &1, &1, 1))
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

  describe "a sender's bytes" do
    test "is busy when the next cast would take it past the byte window, and too big past all of it" do
      s = Casts.sender(10, 100)
      assert {:error, :too_big} = Casts.next(s, 101)
      assert {:ok, 1} = Casts.next(s, 100)
      s = Casts.sent(s, 1, :a, 60)
      assert {:error, :busy} = Casts.next(s, 41)
      assert {:ok, 2} = Casts.next(s, 40)
      s = Casts.sent(s, 2, :b, 40)
      assert s.used == 100
      assert {:error, :busy} = Casts.next(s, 1)
      # Too big is said even with room in the window: it never fits.
      assert {:error, :too_big} = Casts.next(s, 101)
    end

    test "lets the bytes of what is acknowledged go" do
      s = Casts.sender(10, 100)
      s = s |> Casts.sent(1, :a, 60) |> Casts.sent(2, :b, 30)
      {:ok, s} = Casts.acked(s, 1)
      assert s.used == 30
      assert {:ok, 3} = Casts.next(s, 70)
      {:ok, s} = Casts.acked(s, 2)
      assert s.used == 0
      # Said again, nothing more goes.
      assert {:ok, ^s} = Casts.acked(s, 2)
    end
  end

  describe "a receiver's bytes" do
    test "is overloaded by a cast that would take it past its bytes, and lets them go as each is handled" do
      r = Casts.receiver(10, 100)
      {:ok, r} = Casts.arrived(r, 1, 60)
      assert {:error, :overloaded} = Casts.arrived(r, 2, 41)
      {:ok, r} = Casts.arrived(r, 2, 40)
      assert r.used == 100
      r = Casts.handled(r, 1)
      assert r.used == 40
      assert {:ok, _} = Casts.arrived(r, 3, 60)
      r = Casts.handled(r, 2)
      assert r.used == 0
    end

    test "a cast bigger than all its bytes is overloaded even with nothing held" do
      assert {:error, :overloaded} = Casts.arrived(Casts.receiver(10, 100), 1, 101)
    end
  end

  describe "a receiver" do
    test "takes casts only in order: a number skipped, said twice, or not a number is a gap" do
      r = Casts.receiver(3, 100)
      assert {:error, :gap} = Casts.arrived(r, 2, 1)
      assert {:error, :gap} = Casts.arrived(r, 0, 1)
      assert {:error, :gap} = Casts.arrived(r, :one, 1)
      # Found by the Lean proof: 1.0 == 1, and a float is no cast's number.
      assert {:error, :gap} = Casts.arrived(r, 1.0, 1)
      assert {:error, :gap} = Casts.check(r, 0.0)
      {:ok, r} = Casts.arrived(r, 1, 1)
      assert {:error, :gap} = Casts.arrived(r, 1, 1)
      assert {:error, :gap} = Casts.arrived(r, 3, 1)
    end

    test "is overloaded by one cast past its window, unhandled" do
      r =
        Enum.reduce(1..3, Casts.receiver(3, 100), fn n, r -> elem(Casts.arrived(r, n, 1), 1) end)

      assert {:error, :overloaded} = Casts.arrived(r, 4, 1)
      r = Casts.handled(r, 1)
      assert {:ok, _} = Casts.arrived(r, 4, 1)
    end

    test "knows from a heartbeat that the last cast sent never came" do
      {:ok, r} = Casts.arrived(Casts.receiver(3, 100), 1, 1)
      assert :ok = Casts.check(r, 1)
      assert {:error, :gap} = Casts.check(r, 2)
      assert {:error, :gap} = Casts.check(r, 0)
    end

    test "acknowledges when it has caught up, or every half window, never what it only received" do
      r =
        Enum.reduce(1..4, Casts.receiver(4, 100), fn n, r -> elem(Casts.arrived(r, n, 1), 1) end)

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
            # What the receiver says in the handshake, and the sender's own
            # limits: it keeps to the smaller of each.
            window <- integer(1..4),
            bytes <- integer(1..12),
            own_window <- integer(1..5),
            own_bytes <- integer(1..14),
            steps <- list_of(tuple({step(), integer(0..6)}), max_length: 80),
            max_runs: 500
          ) do
      start = %{
        s: Casts.sender(min(window, own_window), min(bytes, own_bytes)),
        r: Casts.receiver(window, bytes),
        own: {own_window, own_bytes},
        # Frames written and not yet read, each way.
        to_r: [],
        to_s: [],
        # Casts the receiver holds unhandled, oldest first.
        inbox: [],
        id: 0,
        ok: [],
        busy: [],
        big: [],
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
      final = if final.cut, do: final, else: run({:cut, 0}, final, window)

      # A1: each :ok cast is in exactly one of acknowledged and handed back.
      assert Enum.sort(final.acked ++ final.back) == Enum.sort(final.ok)
      assert final.acked -- final.back == final.acked
      # Handed back oldest first.
      assert final.back == Enum.sort(final.back)
      # A2: acknowledged was handled.
      assert final.acked -- final.handled == []
      # A4: handled in the order sent, a prefix of it, each once.
      assert final.handled == Enum.take(Enum.reverse(final.ok), length(final.handled))
      # A5: one told :busy or :too_big was never handled.
      assert (final.busy ++ final.big) -- final.handled == final.busy ++ final.big
    end
  end

  defp run({:cast, size}, m, _window) do
    id = m.id + 1
    {own_window, own_bytes} = m.own
    held = m.s.next - m.s.acked

    case Casts.next(m.s, size) do
      {:ok, seq} ->
        s = Casts.sent(m.s, seq, id, size)
        # The sender never holds more than its own limits, or the other side's.
        assert s.next - s.acked <= min(own_window, m.r.window)
        assert s.used <= min(own_bytes, m.r.bytes)
        assert s.used == Enum.sum(for {_, _, size} <- :queue.to_list(s.unacked), do: size)

        %{
          m
          | id: id,
            s: s,
            to_r: m.to_r ++ [{seq, id, size}],
            ok: [id | m.ok]
        }

      {:error, :busy} ->
        # A6: busy exactly at a whole window unacknowledged, in casts or bytes.
        assert held == m.s.window or m.s.used + size > m.s.bytes
        %{m | id: id, busy: [id | m.busy]}

      {:error, :too_big} ->
        assert size > m.s.bytes
        %{m | id: id, big: [id | m.big]}
    end
  end

  defp run({:deliver, _}, %{to_r: [{seq, id, size} | rest]} = m, window) do
    # An honest sender never overloads the receiver, in casts or in bytes,
    # or leaves a gap.
    assert {:ok, r} = Casts.arrived(m.r, seq, size)
    assert length(m.inbox) < window
    assert r.used == Enum.sum(for {_, _, size} <- m.inbox ++ [{seq, id, size}], do: size)
    assert r.used <= r.bytes
    %{m | r: r, to_r: rest, inbox: m.inbox ++ [{seq, id, size}]}
  end

  defp run({:handle, _}, %{inbox: [{seq, id, _size} | rest]} = m, _window) do
    r = Casts.handled(m.r, seq)
    assert r.used == Enum.sum(for {_, _, size} <- rest, do: size)

    case Casts.due(r) do
      {:ack, n, r} -> %{m | r: r, inbox: rest, handled: m.handled ++ [id], to_s: m.to_s ++ [n]}
      nil -> %{m | r: r, inbox: rest, handled: m.handled ++ [id]}
    end
  end

  defp run({:ack, _}, %{to_s: [n | rest]} = m, _window) do
    held = Casts.unacknowledged(m.s)
    assert {:ok, s} = Casts.acked(m.s, n)
    assert s.used == Enum.sum(for {_, _, size} <- :queue.to_list(s.unacked), do: size)
    %{m | s: s, to_s: rest, acked: m.acked ++ (held -- Casts.unacknowledged(s))}
  end

  defp run({:cut, _}, m, _window), do: %{m | cut: true, back: Casts.unacknowledged(m.s)}
  defp run(_step, m, _window), do: m
end
