defmodule Hermetic.Conformance.Calls do
  @moduledoc """
  Replays one trace of formal/tla/Peer.tla (through PeerTrace.tla)
  through `Hermetic.Calls`, or a module with its functions: each asking
  peer process's call table. Peer.tla touches `nextRef` and `pending`
  only through its Calls* operators, one per function here.

  After every step, for each asking peer process p, the abstraction
  must equal the model's state:

      table.next    = nextRef[p]
      table.waiting = pending[p]   (ref => {call, call}: the call is both
                                    who waits and what is kept)

  The rest of Peer.tla (connections, handlers, timers, callers) is
  replayed through `Hermetic.Peer.Core` by `Hermetic.Conformance.Core`.
  """

  import Hermetic.Conformance, only: [walk: 3, same: 4, at: 2]

  def replay(trace, constants, impl) do
    askers =
      if constants["AskerIsClient"],
        do: ["0"],
        else: Enum.map(1..constants["MaxEpoch"], &Integer.to_string/1)

    limit = constants["MaxWaiting"]

    walk(trace, %{}, fn action, before, now, tables ->
      with {:ok, tables} <- act(impl, limit, askers, action, before, now, tables) do
        check(impl, askers, now, tables)
      end
    end)
  end

  # ---- the actions ----

  # Every peer process starts with an empty table (Calls.new/1 in init).
  defp act(impl, limit, askers, %{"a" => "Init"}, nil, _now, _tables),
    do: {:ok, Map.new(askers, &{&1, impl.new(limit)})}

  defp act(impl, _, _, %{"a" => "RequestSend", "c" => c}, before, now, tables) do
    p = key(before["target"][c])
    ref = before["nextRef"][p]
    [%{"ref" => sent}] = Enum.filter(now["pending"][p], &(&1["call"] == c))

    with {:ok, tables} <- same("Calls.next/1", {:ok, sent}, impl.next(tables[p]), tables),
         {:ok, tables} <- same("the ref the model sent under", ref, sent, tables),
         do: {:ok, Map.put(tables, p, impl.asked(tables[p], sent, c, c))}
  end

  defp act(impl, _, _, %{"a" => "RequestBusy", "c" => c}, before, _now, tables) do
    p = key(before["target"][c])
    same("Calls.next/1 at the limit", {:error, :busy}, impl.next(tables[p]), tables)
  end

  defp act(impl, _, askers, %{"a" => "Timeout", "c" => c}, before, _now, tables) do
    {p, ref} = waiting(askers, before, c)
    take(impl, "Calls.answered/2 of the call that timed out", p, ref, {c, c}, tables)
  end

  defp act(impl, _, _, %{"a" => a, "p" => p}, before, now, tables)
       when a in ["DeliverAnswer", "DeliverLate"] do
    p = key(p)
    f = hd(incoming(before, p))

    expected =
      case before["pending"][p] -- now["pending"][p] do
        [%{"call" => c}] -> {c, c}
        [] -> nil
      end

    take(impl, "Calls.answered/2 of ref #{f["ref"]}", p, f["ref"], expected, tables)
  end

  defp act(impl, _, askers, %{"a" => "CallerGone", "c" => c}, before, _now, tables) do
    {p, ref} = waiting(askers, before, c)
    {taken, table} = impl.gone(tables[p], c)
    same("Calls.gone/2 of the caller of #{c}", [{ref, c}], taken, Map.put(tables, p, table))
  end

  # The client, told :replaced: its calls end as at any other end.
  defp act(impl, limit, askers, %{"a" => "ClientReplaced"}, before, now, tables),
    do: act(impl, limit, askers, %{"a" => "Down", "p" => 0}, before, now, tables)

  defp act(impl, _, askers, %{"a" => a, "p" => p}, before, _now, tables)
       when a in ~w(Down Replaced) do
    p = key(p)

    if p in askers do
      {taken, table} = impl.ended(tables[p])

      expected =
        before["pending"][p]
        |> Enum.sort_by(& &1["ref"])
        |> Enum.map(&{&1["ref"], &1["call"], &1["call"]})

      same("Calls.ended/1", expected, taken, Map.put(tables, p, table))
    else
      {:ok, tables}
    end
  end

  # Not the call table's: nothing to call.
  defp act(_, _, _, %{"a" => a}, _before, _now, tables)
       when a in ~w(Connect ClientUp Drop Stop Issue Expire GiveUp CallerExit RequestDown
                    RequestLate CallerDie DeliverRun DeliverBusy HandlerFinish HandlerDie
                    HandleAnswer HandleDown DeliverCancel HandlerDeadline Abandon
                    ServerReady ServerHere Overtaken HandshakeEnd),
       do: {:ok, tables}

  defp act(_, _, _, action, _before, _now, _tables),
    do: {:error, "an action this replay does not know", "a known action", action}

  defp take(impl, what, p, ref, expected, tables) do
    {taken, table} = impl.answered(tables[p], ref)
    same(what, expected, taken, Map.put(tables, p, table))
  end

  # The peer process call c waits on, and its ref.
  defp waiting(askers, state, c) do
    hd(for p <- askers, %{"ref" => ref, "call" => ^c} <- state["pending"][p], do: {p, ref})
  end

  # What p has yet to read: Ep(p) and InDir(p) of the model.
  defp incoming(state, "0"), do: at(state["net"], state["cEp"])["toC"]
  defp incoming(state, p), do: at(state["net"], String.to_integer(p))["toS"]

  defp key(p) when is_integer(p), do: Integer.to_string(p)
  defp key(p) when is_binary(p), do: p

  # ---- the abstraction ----

  defp check(impl, askers, now, tables) do
    model =
      Map.new(askers, fn p ->
        waiting = Map.new(now["pending"][p], &{&1["ref"], {&1["call"], &1["call"]}})
        {p, %{next: now["nextRef"][p], waiting: waiting, size: map_size(waiting)}}
      end)

    code =
      Map.new(askers, fn p ->
        t = tables[p]
        {p, %{next: t.next, waiting: t.waiting, size: impl.size(t)}}
      end)

    same("the call tables, abstracted", model, code, tables)
  end
end
