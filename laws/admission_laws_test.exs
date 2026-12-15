# Laws for Hermetic.Listener.Admission: admit/1, admitted/2, arriving/3 and
# settled/2,
# over well-formed states: handshaking a map, limit an integer above 0,
# and no more than limit in handshaking. The pid is any term.
#
# Covered:
#   * admit_exact: admit/1 is :ok exactly when fewer than limit are in
#     their handshake, else {:error, :too_many_handshakes}.
#   * admitted_bounded: admitted/2 either raises function_clause, which it
#     does exactly at the limit, or gives a well-formed state (so never
#     more than limit) in which pid is in its handshake, every other entry
#     is as before, the count grew by at most one, and limit and any other
#     field are unchanged.
#   * settled_removes: settled/2 gives a well-formed state in which pid is
#     not in its handshake, every other entry is as before, the count did
#     not grow, and limit and any other field are unchanged.
#   * arriving_keeps: arriving/3 changes nothing for a pid that is not
#     in its handshake or was overtaken; for any other it gives a
#     well-formed state in which pid is {:arriving, id}, every other
#     entry is as before and the count is the same: one arriving is
#     still counted, and takes no slot of its own.
#
# Left out:
#   * overtaken/3 has no law: it sorts the handshakes (:lists.sort/1) to
#     give the overtaken in one order, and the sort is not modelled.
#     test/admission_test.exs holds it over random runs: exactly the
#     others arriving under the id are marked, and nothing else changes.
#     overtaken?/2 is one lookup.
#   * new/1 and size/1 have no laws of their own.
#   * Each law is about one call from a well-formed state; that every call
#     keeps the state well-formed is what admitted_bounded and
#     settled_removes say, but no law follows a whole sequence of calls.
defmodule Hermetic.AdmissionLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Listener.Admission

  @moduletag timeout: :infinity

  def state?(%{handshaking: handshaking, limit: limit})
      when is_map(handshaking) and is_integer(limit) and limit > 0,
      do: map_size(handshaking) <= limit

  def state?(_), do: false

  def admit_ok?(a, result) do
    if map_size(a.handshaking) < a.limit,
      do: result === :ok,
      else: result === {:error, :too_many_handshakes}
  end

  # t is well-formed, its handshakes other than pid are exactly a's, and
  # every field other than handshaking is a's.
  def only_pid?(a, pid, t),
    do:
      state?(t) and Map.delete(t.handshaking, pid) === Map.delete(a.handshaking, pid) and
        Map.delete(t, :handshaking) === Map.delete(a, :handshaking)

  def admitted_ok?(a, pid) do
    try do
      t = Admission.admitted(a, pid)

      map_size(a.handshaking) < a.limit and only_pid?(a, pid, t) and
        :maps.find(pid, t.handshaking) === {:ok, true} and
        map_size(t.handshaking) <= map_size(a.handshaking) + 1
    catch
      :error, :function_clause -> map_size(a.handshaking) >= a.limit
    end
  end

  def settled_ok?(a, pid, t),
    do:
      only_pid?(a, pid, t) and not is_map_key(t.handshaking, pid) and
        map_size(t.handshaking) <= map_size(a.handshaking)

  def arriving_ok?(a, pid, id, t) do
    case :maps.find(pid, a.handshaking) do
      :error ->
        t === a

      {:ok, :overtaken} ->
        t === a

      {:ok, _} ->
        only_pid?(a, pid, t) and :maps.find(pid, t.handshaking) === {:ok, {:arriving, id}} and
          map_size(t.handshaking) === map_size(a.handshaking)
    end
  end

  laws "admission" do
    postlude("admission_lean")

    law(admit_exact(a),
      requires: state?(a),
      ensures: admit_ok?(a, Admission.admit(a)),
      proof: ~LEAN"exact t_admit_exact a canonical_a requires"
    )

    law(admitted_bounded(a, pid),
      requires: state?(a),
      ensures: admitted_ok?(a, pid),
      proof: ~LEAN"exact t_admitted_bounded a pid canonical_a requires"
    )

    law(arriving_keeps(a, pid, id),
      requires: state?(a),
      ensures: arriving_ok?(a, pid, id, Admission.arriving(a, pid, id)),
      proof: ~LEAN"exact t_arriving_keeps a pid id canonical_a requires"
    )

    law(settled_removes(a, pid),
      requires: state?(a),
      ensures: settled_ok?(a, pid, Admission.settled(a, pid)),
      proof: ~LEAN"exact t_settled_removes a pid canonical_a requires"
    )
  end
end
