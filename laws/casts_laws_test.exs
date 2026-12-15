defmodule Hermetic.CastsLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Casts

  @moduletag timeout: :infinity

  # A well-formed receiver: integer counts 0 <= told <= handled <= received,
  # a positive window, a positive byte window, and sizes a queue of the
  # received - handled sizes unhandled, each a non-negative integer, that
  # add up to used, which is within the byte window (other keys may be
  # present; nothing reads them).
  def receiver?(%{
        received: received,
        handled: handled,
        told: told,
        window: window,
        bytes: bytes,
        used: used,
        sizes: sizes
      })
      when is_integer(received) and is_integer(handled) and is_integer(told) and
             is_integer(window) and is_integer(bytes) and is_integer(used) and 0 <= told and
             told <= handled and handled <= received and window > 0 and bytes > 0 and
             used <= bytes,
      do:
        :queue.is_queue(sizes) and sizes?(:queue.to_list(sizes)) and
          length(:queue.to_list(sizes)) === received - handled and
          used === sum(:queue.to_list(sizes))

  def receiver?(_), do: false

  # Each a non-negative integer.
  def sizes?([]), do: true
  def sizes?([size | rest]) when is_integer(size) and size >= 0, do: sizes?(rest)
  def sizes?(_), do: false

  def sum([]), do: 0
  def sum([size | rest]), do: size + sum(rest)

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

  # R2: only the next number is taken, within the window in casts and in
  # bytes, and the receiver it returns is well-formed with received moved
  # to it and its size added to what is held.
  def arrived_ok?(r, x, size, {:ok, r2}),
    do:
      x == r.received + 1 and r2.received === x and r.received - r.handled < r.window and
        r.used + size <= r.bytes and r2.used === r.used + size and
        :queue.to_list(r2.sizes) === :queue.to_list(r.sizes) ++ [size] and receiver?(r2) and
        r2 === %{r | received: x, used: r.used + size, sizes: r2.sizes}

  def arrived_ok?(_r, _x, _size, _), do: false

  # R6: the oldest unhandled cast is handled, and its bytes let go.
  def handled_ok?(r, r2),
    do:
      receiver?(r2) and r2.handled === r.handled + 1 and
        r2.used === r.used - hd(:queue.to_list(r.sizes)) and
        :queue.to_list(r2.sizes) === tl(:queue.to_list(r.sizes)) and
        r2 === %{r | handled: r.handled + 1, used: r2.used, sizes: r2.sizes}

  def due_ok?(r, {:ack, n, r2}), do: n === r.handled and n > r.told and r2 === %{r | told: n}
  def due_ok?(_r, nil), do: true
  def due_ok?(_r, _), do: false

  # A well-formed sender: integer counts 0 <= acked <= next, a positive
  # window, a positive byte window, and unacked a queue of exactly
  # {acked + 1, _, size} .. {next, _, size}, in order, each size a
  # non-negative integer, that add up to used, which is within the byte
  # window (other keys may be present).
  def sender?(%{
        next: next,
        acked: acked,
        window: window,
        bytes: bytes,
        used: used,
        unacked: unacked
      })
      when is_integer(next) and is_integer(acked) and is_integer(window) and is_integer(bytes) and
             is_integer(used) and 0 <= acked and acked <= next and window > 0 and bytes > 0 and
             used <= bytes,
      do:
        :queue.is_queue(unacked) and numbered?(:queue.to_list(unacked), acked + 1, next) and
          used === total(:queue.to_list(unacked))

  def sender?(_), do: false

  # The counts alone, for next/2, which reads nothing else.
  def counts?(%{next: next, acked: acked, window: window, bytes: bytes, used: used})
      when is_integer(next) and is_integer(acked) and is_integer(window) and is_integer(bytes) and
             is_integer(used) and 0 <= acked and acked <= next and window > 0 and bytes > 0,
      do: true

  def counts?(_), do: false

  # S3: too big exactly past the whole byte window; otherwise busy exactly
  # at a full window of casts or of bytes; otherwise the next number.
  def next_ok?(s, size, {:error, :too_big}), do: size > s.bytes

  def next_ok?(s, size, {:error, :busy}),
    do: size <= s.bytes and (s.next - s.acked >= s.window or s.used + size > s.bytes)

  def next_ok?(s, size, {:ok, k}),
    do:
      size <= s.bytes and s.next - s.acked < s.window and s.used + size <= s.bytes and
        k === s.next + 1

  def next_ok?(_s, _size, _), do: false

  def numbered?([], from, to), do: from === to + 1

  def numbered?([{seq, _, size} | rest], from, to) when is_integer(size) and size >= 0,
    do: seq === from and numbered?(rest, from + 1, to)

  def numbered?(_, _, _), do: false

  # The bytes of {seq, message, size} triples.
  def total([]), do: 0
  def total([{_, _, size} | rest]), do: size + total(rest)

  def acked_result?({:ok, _}), do: true
  def acked_result?({:error, :bad_ack}), do: true
  def acked_result?(_), do: false

  def acked_ok?(s, x, {:ok, s2}),
    do:
      is_integer(x) and s.acked <= x and x <= s.next and s2.acked === x and s2.next === s.next and
        sender?(s2)

  def acked_ok?(_s, _x, _), do: false

  # The messages of {seq, message, size} triples numbered above n, in order.
  def above([], _n), do: []
  def above([{seq, m, _} | rest], n) when seq > n, do: [m | above(rest, n)]
  def above([_ | rest], n), do: above(rest, n)

  def unacked_ok?(s, x, {:ok, s2}),
    do: Casts.unacknowledged(s2) === above(:queue.to_list(s.unacked), x)

  def unacked_ok?(_s, _x, _), do: false

  laws "casts" do
    cutoff_impls(Enumerable, except: [List])
    # drop/3 recurs on :queue.drop/1, which Lean cannot see shrink: it is
    # a partial fixpoint, and the proofs show it returns on a numbered queue.
    termination_suffix(&Casts.drop/3, ~LEAN"partial_fixpoint")
    postlude("casts_lean")

    # R1
    law(arrived_total(r, x, size),
      requires: receiver?(r) and is_integer(size) and size >= 0,
      ensures: arrived_result?(Casts.arrived(r, x, size)),
      proof: ~LEAN"exact t_arrived_total r x size requires"
    )

    law(check_total(r, x),
      requires: receiver?(r),
      ensures: check_result?(Casts.check(r, x)),
      proof: ~LEAN"exact t_check_total r x requires"
    )

    # R2, for any term x.
    law(arrived_order(r, x, size),
      requires:
        receiver?(r) and is_integer(size) and size >= 0 and ok?(Casts.arrived(r, x, size)),
      ensures: arrived_ok?(r, x, size, Casts.arrived(r, x, size)),
      proof: ~LEAN"exact t_arrived_order r x size requires"
    )

    # R3, in casts.
    law(arrived_window(r, size),
      requires:
        receiver?(r) and is_integer(size) and size >= 0 and r.received - r.handled >= r.window,
      ensures: Casts.arrived(r, r.received + 1, size) === {:error, :overloaded},
      proof: ~LEAN"exact t_arrived_window r size requires"
    )

    # R3, in bytes.
    law(arrived_bytes(r, size),
      requires: receiver?(r) and is_integer(size) and size >= 0 and r.used + size > r.bytes,
      ensures: Casts.arrived(r, r.received + 1, size) === {:error, :overloaded},
      proof: ~LEAN"exact t_arrived_bytes r size requires"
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
      ensures: handled_ok?(r, Casts.handled(r, r.handled + 1)),
      proof: ~LEAN"exact t_handled_next r requires"
    )

    # S1
    law(acked_total(s, x),
      requires: sender?(s),
      ensures: acked_result?(Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_total s x requires"
    )

    # S2, and the sender it returns is well-formed: its bytes are those
    # still unacknowledged.
    law(acked_range(s, x),
      requires: sender?(s) and ok?(Casts.acked(s, x)),
      ensures: acked_ok?(s, x, Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_range s x requires"
    )

    # S3
    law(next_busy(s, size),
      requires: counts?(s) and is_integer(size) and size >= 0,
      ensures: next_ok?(s, size, Casts.next(s, size)),
      proof: ~LEAN"exact t_next_busy s size requires"
    )

    # S4, acked/2: what is left unacknowledged is the messages numbered above n.
    law(acked_unacknowledged(s, x),
      requires: sender?(s) and ok?(Casts.acked(s, x)),
      ensures: unacked_ok?(s, x, Casts.acked(s, x)),
      proof: ~LEAN"exact t_acked_unacknowledged s x requires"
    )

    # S4, sent/4 as next/2 allows: the message goes on the end, and the
    # sender stays well-formed, its bytes still within the byte window.
    law(sent_appends(s, m, size),
      requires: sender?(s) and is_integer(size) and size >= 0 and ok?(Casts.next(s, size)),
      ensures:
        Casts.unacknowledged(Casts.sent(s, s.next + 1, m, size)) ===
          Casts.unacknowledged(s) ++ [m] and sender?(Casts.sent(s, s.next + 1, m, size)),
      proof: ~LEAN"exact t_sent_appends s m size requires"
    )
  end
end
