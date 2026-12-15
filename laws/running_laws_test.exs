defmodule Hermetic.RunningLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Running

  @moduletag timeout: :infinity

  # What these laws cover: Hermetic.Running's seen/2, start/4, finish/2,
  # expire/2, cancel/2 and full?/1, on every well-formed state (wf?/1
  # below), with any term as a handler, a call number or what is kept.
  # Handlers are pids in a real peer; the laws hold for any term.
  #
  # What they leave out: new/1 (so not that the first state is
  # well-formed), handlers/1 and size/1, and running?/2 except as start/4's
  # result is checked with it; and how Hermetic.Peer uses these functions
  # (that seen/2 comes before start/4, and that the handler is a live
  # process).

  # A well-formed state: integer highest >= -1, integer limit > 0, at most
  # limit handlers, and handlers and refs inverse of each other: each
  # handler's entry {ref, kept} has an integer 0 <= ref <= highest whose
  # refs entry is that handler, each refs entry's handler has that ref,
  # and both maps have the same size.
  def wf?(%{handlers: handlers, refs: refs, highest: highest, limit: limit})
      when is_integer(highest) and highest >= -1 and is_integer(limit) and limit > 0 and
             is_map(handlers) and is_map(refs) and map_size(handlers) <= limit and
             map_size(refs) === map_size(handlers),
      do: runs?(:maps.to_list(handlers), refs, highest) and back?(:maps.to_list(refs), handlers)

  def wf?(_), do: false

  def runs?([], _refs, _highest), do: true

  def runs?([{handler, {ref, _kept}} | rest], refs, highest)
      when is_integer(ref) and ref >= 0 and ref <= highest do
    case :maps.find(ref, refs) do
      {:ok, found} -> found === handler and runs?(rest, refs, highest)
      _ -> false
    end
  end

  def runs?(_, _refs, _highest), do: false

  def back?([], _handlers), do: true

  def back?([{ref, handler} | rest], handlers) do
    case :maps.find(handler, handlers) do
      {:ok, {found, _kept}} -> found === ref and back?(rest, handlers)
      _ -> false
    end
  end

  def back?(_, _handlers), do: false

  # seen/2: accepts exactly an integer above highest, changing only
  # highest; and a number it accepted it refuses after.
  def seen_ok?(s, ref, {:ok, t}),
    do:
      is_integer(ref) and ref > s.highest and t === %{s | highest: ref} and wf?(t) and
        Running.seen(t, ref) === {:error, :again}

  def seen_ok?(s, ref, {:error, :again}), do: not (is_integer(ref) and ref > s.highest)
  def seen_ok?(_s, _ref, _), do: false

  # start/4, for any terms: no clause, or one more handler, still within
  # the limit, in a well-formed state.
  def start_safe?(s, ref, handler, kept) do
    try do
      t = Running.start(s, ref, handler, kept)

      map_size(t.handlers) === map_size(s.handlers) + 1 and t.limit === s.limit and
        map_size(t.handlers) <= t.limit and Running.running?(t, handler) and wf?(t)
    catch
      :error, :function_clause -> true
    end
  end

  # finish/2 (and expire/2): a handler that runs is taken out with its
  # number, exactly its slot, and is found no more; any other is nothing.
  def finish_ok?(s, h, {nil, t}), do: t === s and not is_map_key(s.handlers, h)

  def finish_ok?(s, h, {{ref, kept}, t}) do
    case :maps.find(h, s.handlers) do
      {:ok, found} ->
        found === {ref, kept} and wf?(t) and t.highest === s.highest and t.limit === s.limit and
          map_size(t.handlers) === map_size(s.handlers) - 1 and
          map_size(t.refs) === map_size(s.refs) - 1 and
          not is_map_key(t.handlers, h) and not is_map_key(t.refs, ref) and
          kept?(:maps.to_list(s.handlers), t.handlers, h) and Running.finish(t, h) === {nil, t}

      _ ->
        false
    end
  end

  def finish_ok?(_s, _h, _), do: false

  # Every other handler keeps its entry.
  def kept?([], _handlers, _h), do: true

  def kept?([{other, entry} | rest], handlers, h),
    do: (other === h or :maps.find(other, handlers) === {:ok, entry}) and kept?(rest, handlers, h)

  def kept?(_, _handlers, _h), do: false

  # cancel/2, for any term ref: a number that runs gives its handler, taken
  # out as finish/2 takes it, and a second cancel finds nothing.
  def cancel_ok?(s, ref, {nil, t}), do: t === s and not is_map_key(s.refs, ref)

  def cancel_ok?(s, ref, {{h, kept}, t}) do
    case :maps.find(ref, s.refs) do
      {:ok, found} ->
        found === h and finish_ok?(s, h, {{ref, kept}, t}) and Running.cancel(t, ref) === {nil, t}

      _ ->
        false
    end
  end

  def cancel_ok?(_s, _ref, _), do: false

  laws "running" do
    postlude("running_lean")

    law(seen_once(s, ref),
      requires: wf?(s),
      ensures: seen_ok?(s, ref, Running.seen(s, ref)),
      proof: ~LEAN"exact t_seen_once s ref canonical_s requires"
    )

    law(start_bounded(s, ref, handler, kept),
      requires: wf?(s),
      ensures: start_safe?(s, ref, handler, kept),
      proof: ~LEAN"exact t_start_bounded s ref handler kept canonical_s requires"
    )

    law(finish_once(s, h),
      requires: wf?(s),
      ensures: finish_ok?(s, h, Running.finish(s, h)),
      proof: ~LEAN"exact t_finish_once s h canonical_s requires"
    )

    law(expire_once(s, h),
      requires: wf?(s),
      ensures: finish_ok?(s, h, Running.expire(s, h)),
      proof: ~LEAN"exact t_expire_once s h canonical_s requires"
    )

    law(cancel_once(s, ref),
      requires: wf?(s),
      ensures: cancel_ok?(s, ref, Running.cancel(s, ref)),
      proof: ~LEAN"exact t_cancel_once s ref canonical_s requires"
    )

    law(full_exact(s),
      requires: wf?(s),
      ensures: Running.full?(s) === map_size(s.handlers) >= s.limit,
      proof: ~LEAN"exact t_full_exact s canonical_s requires"
    )
  end
end
