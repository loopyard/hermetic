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
end
