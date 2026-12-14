defmodule Hermetic.CallsLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Calls

  @moduletag timeout: :infinity

  # A well-formed table: integer next >= 0, integer limit > 0, and waiting a
  # map of at most limit entries, each keyed by an integer 0 <= key < next
  # and holding a pair {who, kept}, as asked/2 stores (extra keys allowed).
  # The pair is needed: with any other value ended/1 drops the entry from
  # its list and gone/2 raises, and a nil value would read as "no call".
  def calls?(%{next: next, limit: limit, waiting: waiting})
      when is_integer(next) and next >= 0 and is_integer(limit) and limit > 0 and
             is_map(waiting) and map_size(waiting) <= limit,
      do: entries?(:maps.to_list(waiting), next)

  def calls?(_), do: false

  def entries?([], _next), do: true

  def entries?([{key, {_who, _kept}} | rest], next)
      when is_integer(key) and key >= 0 and key < next,
      do: entries?(rest, next)

  def entries?(_, _next), do: false

  def ok?({:ok, _}), do: true
  def ok?(_), do: false

  # C1
  def next_ok?(c, {:ok, ref}), do: ref === c.next and map_size(c.waiting) < c.limit
  def next_ok?(c, {:error, :busy}), do: map_size(c.waiting) >= c.limit
  def next_ok?(_c, _), do: false

  # C2
  def asked_ok?(c, who, kept, t),
    do:
      calls?(t) and t.next === c.next + 1 and map_size(t.waiting) === map_size(c.waiting) + 1 and
        taken_back?(c, who, kept, Calls.answered(t, c.next))

  def taken_back?(c, who, kept, {{w, k}, t}),
    do: w === who and k === kept and t.waiting === c.waiting

  def taken_back?(_c, _who, _kept, _), do: false

  # C3, and C4 for answered/2
  def answered_ok?(c, ref, {nil, t}), do: t === c and not is_map_key(c.waiting, ref)

  def answered_ok?(c, ref, {taken, t}),
    do:
      is_map_key(c.waiting, ref) and taken === :maps.get(ref, c.waiting) and calls?(t) and
        t.next === c.next and map_size(t.waiting) === map_size(c.waiting) - 1 and
        elem(Calls.answered(t, ref), 0) === nil

  def answered_ok?(_c, _ref, _), do: false

  # C6, and C4 for gone/2
  def gone_ok?(c, who, {theirs, t}) when is_list(theirs),
    do:
      calls?(t) and t.next === c.next and map_size(t.waiting) <= map_size(c.waiting) and
        none_of?(:maps.to_list(t.waiting), who) and
        kept?(:maps.to_list(c.waiting), t.waiting, who)

  def gone_ok?(_c, _who, _), do: false

  def none_of?([], _who), do: true
  def none_of?([{_ref, {asker, _kept}} | rest], who), do: asker !== who and none_of?(rest, who)
  def none_of?(_, _who), do: false

  def kept?([], _waiting, _who), do: true

  def kept?([{ref, {asker, _kept} = call} | rest], waiting, who),
    do: (asker === who or :maps.find(ref, waiting) === {:ok, call}) and kept?(rest, waiting, who)

  def kept?(_, _waiting, _who), do: false

  # C7 for asked/2 on its own: whatever ref it is given, it either finds
  # no clause (a ref other than next, or a full table) or returns a
  # well-formed table, within its limit.
  def asked_safe?(c, ref, who, kept) do
    try do
      calls?(Calls.asked(c, ref, who, kept))
    catch
      :error, :function_clause -> true
    end
  end

  # C5, and C4 for ended/1
  def ended_ok?(c, {taken, t}),
    do:
      calls?(t) and map_size(t.waiting) === 0 and t.next === c.next and
        length(taken) === map_size(c.waiting) and found?(taken, c.waiting) and ascending?(taken)

  def ended_ok?(_c, _), do: false

  # Each {ref, who, kept} taken is what waited under ref.
  def found?([], _waiting), do: true

  def found?([{ref, who, kept} | rest], waiting),
    do: :maps.find(ref, waiting) === {:ok, {who, kept}} and found?(rest, waiting)

  def found?(_, _waiting), do: false

  # Refs strictly ascending: with found?/2 and the length, exactly the keys.
  def ascending?([]), do: true
  def ascending?([{_ref, _who, _kept}]), do: true

  def ascending?([{a, _, _}, {b, _, _} = next | rest]) when is_integer(a) and is_integer(b),
    do: a < b and ascending?([next | rest])

  def ascending?(_), do: false

  laws "calls" do
    cutoff_impls(Enumerable, except: [List, Map])
    # Ranges are never reached: waiting is always a map.
    cutoff(Range)
    postlude("calls_lean")

    # C1
    law(next_busy(c),
      requires: calls?(c),
      ensures: next_ok?(c, Calls.next(c)),
      proof: ~LEAN"exact t_next_busy c canonical_c requires"
    )

    # C2, C7 for asked/2
    law(asked_one(c, who, kept),
      requires: calls?(c) and ok?(Calls.next(c)),
      ensures: asked_ok?(c, who, kept, Calls.asked(c, c.next, who, kept)),
      proof: ~LEAN"exact t_asked_one c who kept canonical_c requires"
    )

    # C7 for asked/2, for any term ref, without consulting next/1
    law(asked_bounded(c, ref, who, kept),
      requires: calls?(c),
      ensures: asked_safe?(c, ref, who, kept),
      proof: ~LEAN"exact t_asked_bounded c ref who kept canonical_c requires"
    )

    # C5, C4 and C7 for ended/1
    law(ended_all(c),
      requires: calls?(c),
      ensures: ended_ok?(c, Calls.ended(c)),
      proof: ~LEAN"exact t_ended_all c canonical_c requires"
    )

    # C3, C4 and C7 for answered/2, for any term ref
    law(answered_once(c, ref),
      requires: calls?(c),
      ensures: answered_ok?(c, ref, Calls.answered(c, ref)),
      proof: ~LEAN"exact t_answered_once c ref canonical_c requires"
    )

    # C6, C4 and C7 for gone/2, for any term who
    law(gone_theirs(c, who),
      requires: calls?(c),
      ensures: gone_ok?(c, who, Calls.gone(c, who)),
      proof: ~LEAN"exact t_gone_theirs c who canonical_c requires"
    )
  end
end
