defmodule Hermetic.Conformance.Mutants do
  @moduledoc """
  Copies of `Hermetic.Casts` and `Hermetic.Calls` with one deliberate
  mistake each, for test/conformance_mutants_test.exs: the replay of the
  model's traces must catch every one, or it is not tying the model to
  the code.
  """

  defmodule CastsDue do
    @moduledoc "Acknowledges at more than half a window handled, not at half (an off-by-one)."
    defdelegate sender(w, b), to: Hermetic.Casts
    defdelegate next(s, size), to: Hermetic.Casts
    defdelegate sent(s, seq, m, size), to: Hermetic.Casts
    defdelegate acked(s, n), to: Hermetic.Casts
    defdelegate unacknowledged(s), to: Hermetic.Casts
    defdelegate settled?(s, seq), to: Hermetic.Casts
    defdelegate receiver(w, b), to: Hermetic.Casts
    defdelegate arrived(r, seq, size), to: Hermetic.Casts
    defdelegate check(r, sent), to: Hermetic.Casts
    defdelegate handled(r, seq), to: Hermetic.Casts
    defdelegate heartbeat(r), to: Hermetic.Casts

    def due(%{handled: handled, told: told, received: received, window: window} = r) do
      if handled > told and (handled == received or handled - told > max(div(window, 2), 1)),
        do: {:ack, handled, %{r | told: handled}},
        else: nil
    end
  end

  defmodule CastsWindow do
    @moduledoc "Busy only past a whole window, one cast late (an off-by-one)."
    defdelegate sender(w, b), to: Hermetic.Casts
    defdelegate sent(s, seq, m, size), to: Hermetic.Casts
    defdelegate acked(s, n), to: Hermetic.Casts
    defdelegate unacknowledged(s), to: Hermetic.Casts
    defdelegate settled?(s, seq), to: Hermetic.Casts
    defdelegate receiver(w, b), to: Hermetic.Casts
    defdelegate arrived(r, seq, size), to: Hermetic.Casts
    defdelegate check(r, sent), to: Hermetic.Casts
    defdelegate handled(r, seq), to: Hermetic.Casts
    defdelegate due(r), to: Hermetic.Casts
    defdelegate heartbeat(r), to: Hermetic.Casts

    def next(%{next: next, acked: acked, window: window, bytes: bytes, used: used}, size) do
      cond do
        size > bytes -> {:error, :too_big}
        next - acked > window or used + size > bytes -> {:error, :busy}
        true -> {:ok, next + 1}
      end
    end
  end

  defmodule CastsAckBytes do
    @moduledoc "Lets the casts acknowledged go, but not their bytes: the byte window never drains."
    defdelegate sender(w, b), to: Hermetic.Casts
    defdelegate next(s, size), to: Hermetic.Casts
    defdelegate sent(s, seq, m, size), to: Hermetic.Casts
    defdelegate unacknowledged(s), to: Hermetic.Casts
    defdelegate settled?(s, seq), to: Hermetic.Casts
    defdelegate receiver(w, b), to: Hermetic.Casts
    defdelegate arrived(r, seq, size), to: Hermetic.Casts
    defdelegate check(r, sent), to: Hermetic.Casts
    defdelegate handled(r, seq), to: Hermetic.Casts
    defdelegate due(r), to: Hermetic.Casts
    defdelegate heartbeat(r), to: Hermetic.Casts

    def acked(s, n) do
      with {:ok, acked} <- Hermetic.Casts.acked(s, n), do: {:ok, %{acked | used: s.used}}
    end
  end

  defmodule CastsArrivedBytes do
    @moduledoc "Weighs a cast's bytes only once it is past the window: one too many is taken."
    defdelegate sender(w, b), to: Hermetic.Casts
    defdelegate next(s, size), to: Hermetic.Casts
    defdelegate sent(s, seq, m, size), to: Hermetic.Casts
    defdelegate acked(s, n), to: Hermetic.Casts
    defdelegate unacknowledged(s), to: Hermetic.Casts
    defdelegate settled?(s, seq), to: Hermetic.Casts
    defdelegate receiver(w, b), to: Hermetic.Casts
    defdelegate check(r, sent), to: Hermetic.Casts
    defdelegate handled(r, seq), to: Hermetic.Casts
    defdelegate due(r), to: Hermetic.Casts
    defdelegate heartbeat(r), to: Hermetic.Casts

    def arrived(r, seq, size) do
      if seq === r.received + 1 and r.received - r.handled < r.window and r.used < r.bytes,
        do: {:ok, %{r | received: seq, used: r.used + size, sizes: :queue.in(size, r.sizes)}},
        else: Hermetic.Casts.arrived(r, seq, size)
    end
  end

  defmodule CastsCheck do
    @moduledoc "Trusts a heartbeat's count without looking: a lost last cast is never found."
    defdelegate sender(w, b), to: Hermetic.Casts
    defdelegate next(s, size), to: Hermetic.Casts
    defdelegate sent(s, seq, m, size), to: Hermetic.Casts
    defdelegate acked(s, n), to: Hermetic.Casts
    defdelegate unacknowledged(s), to: Hermetic.Casts
    defdelegate settled?(s, seq), to: Hermetic.Casts
    defdelegate receiver(w, b), to: Hermetic.Casts
    defdelegate arrived(r, seq, size), to: Hermetic.Casts
    defdelegate handled(r, seq), to: Hermetic.Casts
    defdelegate due(r), to: Hermetic.Casts
    defdelegate heartbeat(r), to: Hermetic.Casts

    def check(_r, _sent), do: :ok
  end

  defmodule CallsLimit do
    @moduledoc "Lets one more than the limit wait (an off-by-one)."
    defdelegate new(limit), to: Hermetic.Calls
    defdelegate answered(c, ref), to: Hermetic.Calls
    defdelegate gone(c, who), to: Hermetic.Calls
    defdelegate ended(c), to: Hermetic.Calls
    defdelegate size(c), to: Hermetic.Calls

    def next(%{next: next, waiting: waiting, limit: limit}),
      do: if(map_size(waiting) <= limit, do: {:ok, next}, else: {:error, :busy})

    def asked(%{next: ref, waiting: waiting} = calls, ref, who, kept),
      do: %{calls | next: ref + 1, waiting: Map.put(waiting, ref, {who, kept})}
  end

  defmodule CallsEnded do
    @moduledoc "Starts numbering again from 0 when a connection ends: refs reused."
    defdelegate new(limit), to: Hermetic.Calls
    defdelegate next(c), to: Hermetic.Calls
    defdelegate asked(c, ref, who, kept), to: Hermetic.Calls
    defdelegate answered(c, ref), to: Hermetic.Calls
    defdelegate gone(c, who), to: Hermetic.Calls
    defdelegate size(c), to: Hermetic.Calls

    def ended(calls) do
      {taken, calls} = Hermetic.Calls.ended(calls)
      {taken, %{calls | next: 0}}
    end
  end

  defmodule CoreForgetsCall do
    @moduledoc "When a connection ends, one of the calls waiting on it is told nothing."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(core, event) do
      {next, effects} = Hermetic.Peer.Core.handle(core, event)

      case Enum.find_index(effects, &match?({:reply, _, {:error, :interrupted}}, &1)) do
        nil -> {next, effects}
        i -> {next, List.delete_at(effects, i)}
      end
    end
  end

  defmodule CoreCallsWhileDown do
    @moduledoc "Takes a call while there is no connection, to send on the next: a call that left, told as nothing."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(%{status: :down} = core, {:request, {caller, _} = from, {:call, _, _}, now}) do
      ref = core.calls.next
      who = {:call, ref}
      kept = {from, %{name: :ask}, false, now}

      {%{core | calls: Hermetic.Calls.asked(core.calls, ref, who, kept)},
       [{:monitor, who, caller}]}
    end

    def handle(core, event), do: Hermetic.Peer.Core.handle(core, event)
  end

  defmodule CoreKeepsHandlers do
    @moduledoc "Keeps the handlers of a connection that ended, as the peer once did."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(core, event) do
      {next, effects} = Hermetic.Peer.Core.handle(core, event)

      if core.status == :up and next.status != :up and not next.stopped,
        do:
          {%{next | running: core.running}, Enum.reject(effects, &match?({:kill_handler, _}, &1))},
        else: {next, effects}
    end
  end

  defmodule CoreRegistersAtReady do
    @moduledoc "Asks the listener for the id as the handshake ends, before the client has said :here: the bug of revision 3."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(core, {:handshaken, {:ok, _}} = event) do
      {next, effects} = Hermetic.Peer.Core.handle(core, event)
      {next, effects ++ [:register]}
    end

    def handle(core, event), do: Hermetic.Peer.Core.handle(core, event)
  end

  defmodule CoreUpAtReady do
    @moduledoc "Is up as soon as its handshake is done, without waiting for :here."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(%{arriving: true, status: :down} = core, {:armed, now}) do
      {core, asks} = Hermetic.Peer.Core.handle(core, {:data, Hermetic.Codec.encode(:here), now})
      {core, up} = Hermetic.Peer.Core.handle(core, {:registered, :ok, now})
      {core, (asks -- [:register]) ++ up}
    end

    def handle(core, event), do: Hermetic.Peer.Core.handle(core, event)
  end

  defmodule CoreSilentClient do
    @moduledoc "A client that is up and never says :here."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(core, event) do
      {next, effects} = Hermetic.Peer.Core.handle(core, event)
      {next, Enum.reject(effects, &match?({:send, :here, _}, &1))}
    end
  end

  defmodule CoreAnswersLate do
    @moduledoc "Sends a handler's answer even when its call was cancelled or its connection is gone."
    defdelegate new(config), to: Hermetic.Peer.Core
    defdelegate phase(core), to: Hermetic.Peer.Core

    def handle(%{status: :up, running: running} = core, {:answer, handler, frame, _} = event)
        when not is_map_key(running.handlers, handler) do
      {next, effects} = Hermetic.Peer.Core.handle(core, event)
      {next, effects ++ [{:send, frame, Hermetic.Codec.encode(frame)}]}
    end

    def handle(core, event), do: Hermetic.Peer.Core.handle(core, event)
  end
end
