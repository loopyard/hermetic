defmodule Hermetic.Conformance.Casts do
  @moduledoc """
  Replays one trace of formal/tla/Casts.tla (through CastsTrace.tla)
  through `Hermetic.Casts`, or a module with its functions.

  The sender is the model's S on its current connection; there is one
  receiver for each connection whose R is up. Each action of the model
  is the call below; the code must answer as the model did, and after
  every step the abstraction (`check/3`) must equal the model's state:

      sender.next     = next          sender.acked = lastAcked
      sender.unacked  = unacked       (as [{n, c, sz}], oldest first)
      sender.used     = Bytes(unacked)
      sender.window   = SW            sender.bytes = SB
      receiver[e].received = received[e]
      receiver[e].handled  = handledSeq[e]
      receiver[e].told     = lastAckSent[e]
      receiver[e].sizes    = the sizes of inbox[e], oldest first
      receiver[e].used     = Bytes(inbox[e])
  """

  import Hermetic.Conformance, only: [walk: 3, same: 4, at: 2]

  def replay(trace, constants, impl) do
    # The window as each side holds it: the receiver its own, the sender
    # the smaller of that and its own limits.
    w = %{
      w: constants["W"],
      wb: constants["WB"],
      sw: min(constants["W"], constants["OwnW"]),
      sb: min(constants["WB"], constants["OwnWB"])
    }

    honest = constants["Honest"] and constants["HonestBytes"]

    walk(trace, %{s: nil, r: %{}}, fn action, before, now, acc ->
      with {:ok, acc} <- act(impl, w, honest, action, before, now, acc) do
        check(impl, w, now, acc)
      end
    end)
  end

  # ---- the actions ----

  defp act(_impl, _w, _honest, %{"a" => "Init"}, nil, _now, acc), do: {:ok, acc}

  # Dial and handshake: both sides start again.
  defp act(impl, w, _, %{"a" => "Connect"}, _before, now, acc) do
    e = now["sEp"]
    {:ok, %{acc | s: impl.sender(w.sw, w.sb), r: Map.put(acc.r, e, impl.receiver(w.w, w.wb))}}
  end

  # The peer answers :disconnected before Hermetic.Casts is asked.
  defp act(_, _, _, %{"a" => "CastDown"}, before, _now, acc),
    do: same("cast while down", "down", before["sSt"], acc)

  defp act(impl, _, _, %{"a" => "CastBusy", "sz" => sz}, _before, _now, acc),
    do: same("Casts.next/2 of #{sz} at a full window", {:error, :busy}, impl.next(acc.s, sz), acc)

  defp act(impl, _, _, %{"a" => "CastTooBig", "sz" => sz}, _before, _now, acc),
    do: same("Casts.next/2 of #{sz}", {:error, :too_big}, impl.next(acc.s, sz), acc)

  # A sender that ignores the window (Honest = FALSE) sends anyway; the
  # code must still say whether it would have been busy or too big.
  defp act(impl, w, honest, %{"a" => "CastSend", "sz" => sz}, before, now, acc) do
    %{"n" => n, "c" => c, "sz" => ^sz} = List.last(now["unacked"])
    held = bytes(before["unacked"])

    expected =
      cond do
        honest -> {:ok, n}
        sz > w.sb -> {:error, :too_big}
        length(before["unacked"]) >= w.sw or held + sz > w.sb -> {:error, :busy}
        true -> {:ok, n}
      end

    with {:ok, acc} <- same("Casts.next/2 of #{sz}", expected, impl.next(acc.s, sz), acc) do
      {:ok, %{acc | s: impl.sent(acc.s, n, c, sz)}}
    end
  end

  # The heartbeat carries how many were sent: the sender's own count.
  defp act(_impl, _, _, %{"a" => "SBeat"}, _before, now, acc) do
    beat = List.last(at(now["toR"], now["sEp"]))
    same("the count a heartbeat carries", beat["n"], acc.s.next, acc)
  end

  defp act(impl, _, _, %{"a" => "SAckOk"}, before, _now, acc) do
    n = hd(at(before["toS"], before["sEp"]))

    case impl.acked(acc.s, n) do
      {:ok, s} -> {:ok, %{acc | s: s}}
      other -> {:error, "Casts.acked/2 of #{n}", {:ok, :_}, other}
    end
  end

  defp act(impl, _, _, %{"a" => "SAckBad"}, before, now, acc) do
    n = hd(at(before["toS"], before["sEp"]))

    with {:ok, acc} <-
           same("Casts.acked/2 of #{n}", {:error, :bad_ack}, impl.acked(acc.s, n), acc) do
      hand_back(impl, before, now, acc)
    end
  end

  defp act(impl, _, _, %{"a" => a}, before, now, acc) when a in ["SNotice", "SStop"],
    do: hand_back(impl, before, now, acc)

  defp act(_, _, _, %{"a" => "SyncCall"}, _before, _now, acc), do: {:ok, acc}

  defp act(impl, _, _, %{"a" => "SyncDone"}, before, _now, acc) do
    upto = before["sync"]["upto"]
    same("Casts.settled?/2 up to #{upto}", true, impl.settled?(acc.s, upto), acc)
  end

  defp act(_, _, _, %{"a" => a}, _before, _now, acc) when a in ["Drop", "LoseFrame"],
    do: {:ok, acc}

  defp act(_, _, _, %{"a" => a, "e" => e}, _before, _now, acc) when a in ["RNotice", "RStop"],
    do: {:ok, %{acc | r: Map.delete(acc.r, e)}}

  defp act(impl, _, _, %{"a" => "RTake", "e" => e}, before, _now, acc) do
    %{"n" => n, "sz" => sz} = hd(at(before["toR"], e))

    case impl.arrived(Map.fetch!(acc.r, e), n, sz) do
      {:ok, r} -> {:ok, %{acc | r: Map.put(acc.r, e, r)}}
      other -> {:error, "Casts.arrived/3 of #{n}, #{sz} bytes", {:ok, :_}, other}
    end
  end

  defp act(impl, _, _, %{"a" => a, "e" => e}, before, _now, acc)
       when a in ["RGap", "ROverloaded"] do
    %{"n" => n, "sz" => sz} = hd(at(before["toR"], e))
    expected = {:error, if(a == "RGap", do: :gap, else: :overloaded)}
    actual = impl.arrived(Map.fetch!(acc.r, e), n, sz)

    with {:ok, acc} <- same("Casts.arrived/3 of #{n}, #{sz} bytes", expected, actual, acc),
         do: {:ok, %{acc | r: Map.delete(acc.r, e)}}
  end

  defp act(impl, _, _, %{"a" => a, "e" => e}, before, _now, acc)
       when a in ["RBeatOk", "RBeatGap"] do
    n = hd(at(before["toR"], e))["n"]
    expected = if a == "RBeatOk", do: :ok, else: {:error, :gap}
    actual = impl.check(Map.fetch!(acc.r, e), n)

    with {:ok, acc} <-
           same("Casts.check/2 of a heartbeat saying #{n} sent", expected, actual, acc) do
      if a == "RBeatOk", do: {:ok, acc}, else: {:ok, %{acc | r: Map.delete(acc.r, e)}}
    end
  end

  # Handled, then an acknowledgement if one is due (the model sends it in
  # the same step, as the peer does on {:handled, ...}).
  defp act(impl, _, _, %{"a" => "RHandle", "e" => e}, before, now, acc) do
    n = hd(at(before["inbox"], e))["n"]
    r = impl.handled(Map.fetch!(acc.r, e), n)
    told_before = at(before["lastAckSent"], e)
    told_now = at(now["lastAckSent"], e)

    expected = if told_now != told_before, do: {:ack, told_now}, else: nil

    case impl.due(r) do
      {:ack, k, r} ->
        same("Casts.due/1 after handling #{n}", expected, {:ack, k}, put_r(acc, e, r))

      nil ->
        same("Casts.due/1 after handling #{n}", expected, nil, put_r(acc, e, r))
    end
  end

  defp act(impl, _, _, %{"a" => "RBeat", "e" => e}, _before, now, acc) do
    {handled, r} = impl.heartbeat(Map.fetch!(acc.r, e))
    same("what Casts.heartbeat/1 says", List.last(at(now["toS"], e)), handled, put_r(acc, e, r))
  end

  defp act(_, _, _, action, _before, _now, _acc),
    do: {:error, "an action this replay does not know", "a known action", action}

  defp put_r(acc, e, r), do: %{acc | r: Map.put(acc.r, e, r)}

  # The connection ended: what the sender hands back is what the model
  # reports unacknowledged, in order.
  defp hand_back(impl, before, now, acc) do
    e = before["sEp"]
    reported = at(now["reported"], e)

    with {:ok, acc} <-
           same(
             "Casts.unacknowledged/1 when the connection ends",
             reported,
             impl.unacknowledged(acc.s),
             acc
           ),
         do: {:ok, %{acc | s: nil}}
  end

  # ---- the abstraction ----

  # The bytes of a sequence of the model's [n, c, sz].
  defp bytes(q), do: Enum.sum(for %{"sz" => sz} <- q, do: sz)

  defp check(impl, w, now, acc) do
    with {:ok, acc} <- check_sender(impl, w, now, acc) do
      check_receivers(now, acc)
    end
  end

  defp check_sender(_impl, _w, %{"sSt" => "down"}, %{s: nil} = acc), do: {:ok, acc}

  defp check_sender(impl, w, %{"sSt" => "up"} = now, %{s: s} = acc) when s != nil do
    model = %{
      next: now["next"],
      acked: now["lastAcked"],
      unacked: for(%{"n" => n, "c" => c, "sz" => sz} <- now["unacked"], do: {n, c, sz}),
      used: bytes(now["unacked"]),
      window: w.sw,
      bytes: w.sb
    }

    code = %{
      next: s.next,
      acked: s.acked,
      unacked: :queue.to_list(s.unacked),
      used: s.used,
      window: s.window,
      bytes: s.bytes
    }

    with {:ok, acc} <- same("the sender, abstracted", model, code, acc),
         do: sync(impl, now, acc)
  end

  defp check_sender(_impl, _w, now, acc),
    do: {:error, "whether the sender is up", now["sSt"], if(acc.s, do: "up", else: "down")}

  # A sync the model holds waiting is one Casts.settled?/2 says is not yet
  # settled, and the other way round.
  defp sync(impl, now, acc) do
    s_ep = now["sEp"]

    case now["sync"] do
      %{"st" => "waiting", "ep" => ^s_ep, "upto" => upto} ->
        same(
          "Casts.settled?/2 of a waiting sync up to #{upto}",
          now["lastAcked"] >= upto,
          impl.settled?(acc.s, upto),
          acc
        )

      _ ->
        {:ok, acc}
    end
  end

  defp check_receivers(now, acc) do
    up = for {"up", i} <- Enum.with_index(now["rSt"], 1), into: MapSet.new(), do: i

    model =
      Map.new(up, fn e ->
        {e,
         %{
           received: at(now["received"], e),
           handled: at(now["handledSeq"], e),
           told: at(now["lastAckSent"], e),
           sizes: for(%{"sz" => sz} <- at(now["inbox"], e), do: sz),
           used: bytes(at(now["inbox"], e))
         }}
      end)

    code =
      Map.new(acc.r, fn {e, r} ->
        {e,
         %{
           received: r.received,
           handled: r.handled,
           told: r.told,
           sizes: :queue.to_list(r.sizes),
           used: r.used
         }}
      end)

    same("the receivers, abstracted", model, code, acc)
  end
end
