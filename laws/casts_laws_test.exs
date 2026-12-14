defmodule Hermetic.CastsLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Casts

  @moduletag timeout: :infinity

  # A well-formed receiver: integer counts 0 <= told <= handled <= received
  # and a positive window (other keys may be present; nothing reads them).
  def receiver?(%{received: received, handled: handled, told: told, window: window})
      when is_integer(received) and is_integer(handled) and is_integer(told) and
             is_integer(window) and 0 <= told and told <= handled and handled <= received and
             window > 0,
      do: true

  def receiver?(_), do: false

  def arrived_result?({:ok, _}), do: true
  def arrived_result?({:error, :gap}), do: true
  def arrived_result?({:error, :overloaded}), do: true
  def arrived_result?(_), do: false

  def check_result?(:ok), do: true
  def check_result?({:error, :gap}), do: true
  def check_result?(_), do: false

  def ok?({:ok, _}), do: true
  def ok?(_), do: false

  def ack?({:ack, _, _}), do: true
  def ack?(_), do: false

  # R2: only the next number is taken, within the window, and the receiver
  # it returns is well-formed with only received moved.
  def arrived_ok?(r, x, {:ok, r2}),
    do:
      x == r.received + 1 and r2.received === x and r.received - r.handled < r.window and
        receiver?(r2) and r2 === %{r | received: x}

  def arrived_ok?(_r, _x, _), do: false

  def due_ok?(r, {:ack, n, r2}), do: n === r.handled and n > r.told and r2 === %{r | told: n}
  def due_ok?(_r, nil), do: true
  def due_ok?(_r, _), do: false

  # A well-formed sender: integer counts 0 <= acked <= next, a positive
  # window, and unacked a queue of exactly {acked + 1, _} .. {next, _}, in
  # order (other keys may be present).
  def sender?(%{next: next, acked: acked, window: window, unacked: unacked})
      when is_integer(next) and is_integer(acked) and is_integer(window) and 0 <= acked and
             acked <= next and window > 0,
      do: :queue.is_queue(unacked) and numbered?(:queue.to_list(unacked), acked + 1, next)

  def sender?(_), do: false

  # The counts alone, for next/1, which reads nothing else.
  def counts?(%{next: next, acked: acked, window: window})
      when is_integer(next) and is_integer(acked) and is_integer(window) and 0 <= acked and
             acked <= next and window > 0,
      do: true

  def counts?(_), do: false

  # S3: busy exactly at a full window, and otherwise the next number.
  def next_ok?(s, {:error, :busy}), do: s.next - s.acked >= s.window
  def next_ok?(s, {:ok, k}), do: s.next - s.acked < s.window and k === s.next + 1
  def next_ok?(_s, _), do: false

  def numbered?([], from, to), do: from === to + 1
  def numbered?([{seq, _} | rest], from, to), do: seq === from and numbered?(rest, from + 1, to)
  def numbered?(_, _, _), do: false

  def acked_result?({:ok, _}), do: true
  def acked_result?({:error, :bad_ack}), do: true
  def acked_result?(_), do: false

  def acked_ok?(s, x, {:ok, s2}),
    do:
      is_integer(x) and s.acked <= x and x <= s.next and s2.acked === x and s2.next === s.next and
        sender?(s2)

  def acked_ok?(_s, _x, _), do: false

  # The messages of {seq, message} pairs numbered above n, in order.
  def above([], _n), do: []
  def above([{seq, m} | rest], n) when seq > n, do: [m | above(rest, n)]
  def above([_ | rest], n), do: above(rest, n)

  def unacked_ok?(s, x, {:ok, s2}),
    do: Casts.unacknowledged(s2) === above(:queue.to_list(s.unacked), x)

  def unacked_ok?(_s, _x, _), do: false

  laws "casts" do
    cutoff_impls(Enumerable, except: [List])
    # drop/2 recurs on :queue.drop/1, which Lean cannot see shrink: it is
    # a partial fixpoint, and the proofs show it returns on a numbered queue.
    termination_suffix(&Casts.drop/2, ~LEAN"partial_fixpoint")
    postlude("casts_lean")

    # R1
    law(arrived_total(r, x),
      requires: receiver?(r),
      ensures: arrived_result?(Casts.arrived(r, x)),
      proof: ~LEAN"exact t_arrived_total r x requires"
    )

    law(check_total(r, x),
      requires: receiver?(r),
      ensures: check_result?(Casts.check(r, x)),
      proof: ~LEAN"exact t_check_total r x requires"
    )

    # R2, for any term x.
    law(arrived_order(r, x),
      requires: receiver?(r) and ok?(Casts.arrived(r, x)),
      ensures: arrived_ok?(r, x, Casts.arrived(r, x)),
      proof: ~LEAN"exact t_arrived_order r x requires"
    )

    # R3
    law(arrived_window(r),
      requires: receiver?(r) and r.received - r.handled >= r.window,
      ensures: Casts.arrived(r, r.received + 1) === {:error, :overloaded},
      proof: ~LEAN"exact t_arrived_window r requires"
    )

    # R4
    law(due_exact(r),
      requires: receiver?(r),
      ensures: due_ok?(r, Casts.due(r)),
      proof: ~LEAN"exact t_due_exact r requires"
    )

    # R5
    law(due_caught_up(r),
      requires: receiver?(r) and r.handled > r.told and r.handled == r.received,
      ensures: ack?(Casts.due(r)),
      proof: ~LEAN"exact t_due_caught_up r requires"
    )

    # R6
    law(handled_next(r),
      requires: receiver?(r) and r.handled < r.received,
      ensures:
        receiver?(Casts.handled(r, r.handled + 1)) and
          Casts.handled(r, r.handled + 1) === %{r | handled: r.handled + 1},
      proof: ~LEAN"exact t_handled_next r requires"
    )

    # S1
    law(acked_total(s, x),
      requires: sender?(s),
      ensures: acked_result?(Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_total s x requires"
    )

    # S2, and the sender it returns is well-formed.
    law(acked_range(s, x),
      requires: sender?(s) and ok?(Casts.acked(s, x)),
      ensures: acked_ok?(s, x, Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_range s x requires"
    )

    # S3
    law(next_busy(s),
      requires: counts?(s),
      ensures: next_ok?(s, Casts.next(s)),
      proof: ~LEAN"exact t_next_busy s requires"
    )

    # S4, acked/2: what is left unacknowledged is the messages numbered above n.
    law(acked_unacknowledged(s, x),
      requires: sender?(s) and ok?(Casts.acked(s, x)),
      ensures: unacked_ok?(s, x, Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_unacknowledged s x requires"
    )

    # S4, sent/3: the message goes on the end, and the sender stays well-formed.
    law(sent_appends(s, m),
      requires: sender?(s),
      ensures:
        Casts.unacknowledged(Casts.sent(s, s.next + 1, m)) ===
          Casts.unacknowledged(s) ++ [m] and sender?(Casts.sent(s, s.next + 1, m)),
      proof: ~LEAN"exact t_sent_appends s m requires"
    )
  end
end
