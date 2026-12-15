defmodule Hermetic.OutboxLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Outbox

  @moduletag timeout: :infinity

  # Hermetic.Outbox as data, from any well-formed outbox: a map with
  # integer queued, written and limit, 0 <= written <= queued and
  # limit > 0 (other keys allowed), which new/1 makes and queued/2 and
  # written/2 keep. Pending is queued - written.
  #
  # Proved: new/1 starts empty; queued/2 adds exactly what it is given;
  # written/2 takes away exactly what it is given, for any term, and
  # raises function_clause for anything that is not an integer from 0
  # to pending, so the count can never go negative; room?/2 is a boolean
  # and lets the count pass the limit only for one frame queued alone,
  # of at most twice the limit; so a frame room?/2 lets in never makes
  # the outbox over?/1; over?/1 is exactly pending > 2 * limit.
  #
  # Left out: Hermetic.Peer. That the peer asks room?/2 before every call
  # and cast, queues every frame it hands its writer, and reports only
  # what the writer wrote is held by tests, not proved here. queued/2 and
  # room?/2 are covered for integer byte counts >= 0 only.
  def outbox?(%{queued: queued, written: written, limit: limit})
      when is_integer(queued) and is_integer(written) and is_integer(limit) and
             0 <= written and written <= queued and limit > 0,
      do: true

  def outbox?(_), do: false

  def lim(%{limit: limit}), do: limit

  def new_ok?(o, limit), do: outbox?(o) and Outbox.pending(o) === 0 and lim(o) === limit

  def queued_ok?(o, bytes, t),
    do: outbox?(t) and Outbox.pending(t) === Outbox.pending(o) + bytes and lim(t) === lim(o)

  def written_safe?(o, bytes) do
    try do
      t = Outbox.written(o, bytes)

      fits?(o, bytes) and outbox?(t) and Outbox.pending(t) === Outbox.pending(o) - bytes and
        lim(t) === lim(o)
    catch
      :error, :function_clause -> not fits?(o, bytes)
    end
  end

  def fits?(o, bytes), do: is_integer(bytes) and bytes >= 0 and bytes <= Outbox.pending(o)

  def room_ok?(o, bytes, room) do
    t = Outbox.queued(o, bytes)

    is_boolean(room) and
      (not room or Outbox.pending(t) <= lim(o) or
         (Outbox.pending(o) === 0 and Outbox.pending(t) === bytes and bytes <= 2 * lim(o)))
  end

  def over_ok?(o, over), do: over === Outbox.pending(o) > 2 * lim(o)

  laws "outbox" do
    postlude("outbox_lean")

    # A new outbox is well-formed, empty, and keeps its limit.
    law(new_empty(limit),
      requires: is_integer(limit) and limit > 0,
      ensures: new_ok?(Outbox.new(limit), limit),
      proof: ~LEAN"exact t_new_empty limit requires"
    )

    # Queueing b >= 0 bytes keeps it well-formed and adds exactly b.
    law(queued_grows(o, bytes),
      requires: outbox?(o) and is_integer(bytes) and bytes >= 0,
      ensures: queued_ok?(o, bytes, Outbox.queued(o, bytes)),
      proof: ~LEAN"exact t_queued_grows o bytes canonical_o requires"
    )

    # For any term: an integer 0..pending is taken off exactly once;
    # anything else raises function_clause and changes nothing.
    law(written_exact(o, bytes),
      requires: outbox?(o),
      ensures: written_safe?(o, bytes),
      proof: ~LEAN"exact t_written_exact o bytes canonical_o requires"
    )

    # room?/2 is a boolean, and once it says yes, pending after queueing
    # is within the limit, or nothing was pending and it is the one frame,
    # at most twice the limit.
    law(room_bound(o, bytes),
      requires: outbox?(o) and is_integer(bytes) and bytes >= 0,
      ensures: room_ok?(o, bytes, Outbox.room?(o, bytes)),
      proof: ~LEAN"exact t_room_bound o bytes canonical_o requires"
    )

    # A frame room?/2 lets in never makes the outbox over?/1.
    law(room_never_over(o, bytes),
      requires: outbox?(o) and is_integer(bytes) and bytes >= 0 and Outbox.room?(o, bytes),
      ensures: Outbox.over?(Outbox.queued(o, bytes)) === false,
      proof: ~LEAN"exact t_room_never_over o bytes canonical_o requires"
    )

    # over?/1 is exactly pending > 2 * limit.
    law(over_exact(o),
      requires: outbox?(o),
      ensures: over_ok?(o, Outbox.over?(o)),
      proof: ~LEAN"exact t_over_exact o canonical_o requires"
    )
  end
end
