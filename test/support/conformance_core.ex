defmodule Hermetic.Conformance.Core do
  @moduledoc """
  Replays one trace of formal/tla/Peer.tla (through PeerTrace.tla)
  through `Hermetic.Peer.Core.handle/2`, or a module with its functions:
  the whole life of the model's connections, not only their call tables.

  There is one core for the client (process 0) and one for each server
  peer (process e, made when connection e is). Each action of the model
  that a peer decides is one event, or a few, for that peer's core:

      Connect           the client's `:connect` (after a drop), and for the
                        new server `:start`, `{:accepted, _}`
      Abandon           the client's `{:not_connected, :timeout}`
      ServerReady       `{:handshaken, {:ok, _}}`, `{:armed, _}`; the
                        `:ready` on the wire is the handshake's, and the
                        replay's to put there
      ClientUp          `{:connected, _}`, `{:armed, _}`: it sends `:here`
      ServerHere        `{:data, bytes, now}` (that `:here`), which asks
                        `:register`, answered `{:registered, :ok, now}`
      Overtaken         `:overtaken`, then `:stop`, `{:terminate, :normal}`
      HandshakeEnd      `:handshake_timeout`, `{:terminate, :normal}`
      Replaced          `:replaced`, `{:replaced_proof, frame}`
      ClientReplaced    `{:data, bytes, now}` (that frame),
                        `{:replaced_verified, true}`
      Down, Notice      `{:link_down, :closed}`
      Stop              `:stop`, then `{:terminate, :normal}`
      Request*          `{:request, from, {:call, message, by}, now}`
      Timeout           `{:call_timeout, ref}`
      CallerGone        `{:gone, {:call, ref}}`
      Deliver*          `{:data, bytes, now}`, the frame at the head of
                        what the other core sent
      HandlerDeadline   `{:handler_timeout, handler}`
      HandleAnswer      `{:answer, handler, frame, complaint}`
      HandleDown        `{:handler_down, handler}`

  The network, the callers and the handlers' own ends (Drop, Issue,
  Expire, GiveUp, CallerExit, CallerDie, HandlerFinish, HandlerDie) are
  the replay's: they change only what later events say.

  After every step the code must have done what the model did:

    * every frame a core sent (`{:send, envelope, _}`) is on the model's
      connection, in order, and nothing else is (`net`): a call, a cancel
      or an answer, under the same number, for the same reason;
    * every caller the core answered (`{:reply, from, _}`) is one the
      model answered in that step, with the same answer, made for the
      same call (`peerAns`): so an answer never reaches another call's
      caller, and no caller is answered twice or not at all;
    * and the abstraction of each core equals the model's state:

          status, phase   = st[p]       ("dialing" is the replay's: the
                                         dial has succeeded, and the
                                         client has not heard yet)
          who asked to    = holder      (the last server peer whose core
          register                       said `:register`: the listener
                                         takes each that asks, in the
                                         model as in the replay)
          calls.next      = nextRef[p]
          calls.waiting   = pending[p]  (ref and caller)
          running         = running[p]  (each handler's call, under the
                                         number the model has for it)
  """

  import Hermetic.Conformance, only: [walk: 3, same: 4, at: 2]

  # This side's limit on a handler: a call that waits longer than this
  # is told `:timeout` when its handler is stopped at it (the model's
  # `own`), and one that waits less is told nothing.
  @call_timeout 5_000
  @sooner 1_000
  @later 10_000

  @doc "What a core for process `p` of a trace is made with."
  def config(p, constants) do
    %{
      role: if(p == "0", do: :client, else: :server),
      name: :trace,
      handler: :a_handler,
      assigns: %{},
      now: 0,
      rand: :rand.seed_s(:exsss, {1, 2, 3}),
      max_waiting: constants["MaxWaiting"],
      max_calls: constants["MaxCalls"],
      max_call_bytes: 1_000_000,
      max_casts: 1_000,
      max_cast_bytes: 1_000_000,
      max_send_queue: 1_000_000,
      call_timeout: @call_timeout,
      cast_timeout: 60_000,
      heartbeat: 15_000,
      dead_after: 45_000,
      backoff: {100, 30_000},
      shutdown_grace: 5_000,
      handshake_timeout: 10_000,
      linger: 1_000,
      flush: 500,
      big_frame: 65_536,
      max_frame: 1_048_576
    }
  end

  def replay(trace, constants, impl) do
    acc = %{
      impl: impl,
      constants: constants,
      # Whether each call's handler, if it is stopped at its deadline,
      # is stopped at this side's (the model's `own`): read ahead, since
      # in the code that is settled when the call is made.
      own: own(trace),
      cores: %{},
      # What each core sent and the other has not read: {envelope, bytes,
      # the call it is about}, by connection and direction.
      wire: %{},
      # The handler each call was given, and by which core.
      handlers: %{},
      # The dial succeeded, and the client has not heard so yet.
      flight: false,
      # The last server peer whose core asked the listener for the id.
      holder: 0,
      # What the cores did in this step.
      sent: [],
      replies: []
    }

    walk(trace, acc, fn action, before, now, acc ->
      with {:ok, acc} <- act(action, before, now, %{acc | sent: [], replies: []}),
           {:ok, acc} <- wire(before, now, acc),
           {:ok, acc} <- answers(before, now, acc),
           do: check(now, acc)
    end)
  end

  # ---- the actions ----

  defp act(%{"a" => "Init"}, nil, _now, acc) do
    acc = create(acc, "0")
    {acc, effects} = step(acc, "0", :start, nil)
    expect(":start dials", :dial in effects, acc)
  end

  # The dial and the handshake succeed: the server peer for the new
  # connection goes up. A client that had lost a connection dials when
  # its wait is over.
  defp act(%{"a" => "Connect"}, _before, now, acc) do
    e = Integer.to_string(now["cEp"])

    {acc, dialed} =
      if acc.impl.phase(acc.cores["0"]) == :backing_off,
        do: step(acc, "0", :connect, nil),
        else: {acc, [:dial]}

    acc = create(acc, e)
    {acc, _} = step(acc, e, :start, nil)
    {acc, shake} = step(acc, e, {:accepted, :link}, nil)

    with {:ok, acc} <- expect("the client dials", :dial in dialed, acc),
         {:ok, acc} <-
           same("the client's phase", :connecting, acc.impl.phase(acc.cores["0"]), acc),
         {:ok, acc} <- expect("the server shakes hands", {:handshake, :link} in shake, acc),
         do: {:ok, %{acc | flight: true}}
  end

  # The client gives up on its dial: it will dial again.
  defp act(%{"a" => "Abandon"}, _before, _now, acc) do
    {acc, effects} = step(acc, "0", {:not_connected, :timeout}, nil)

    expect(
      "a client whose dial failed dials again later",
      match?({:start_timer, :connect, _}, List.last(effects)),
      %{acc | flight: false}
    )
  end

  # The server's handshake is done. Its :ready is the handshake's to
  # send, not the core's: the replay puts it on the wire.
  defp act(%{"a" => "ServerReady", "p" => p}, _before, _now, acc) do
    p = key(p)
    {acc, arm} = step(acc, p, {:handshaken, {:ok, done()}}, nil)
    {acc, armed} = step(acc, p, {:armed, 0}, nil)
    acc = %{acc | sent: acc.sent ++ [{p, :ready, Hermetic.Codec.encode(:ready), nil}]}

    with {:ok, acc} <- expect("the server arms its link", :arm in arm, acc),
         do: same("an arriving server does nothing more", [], armed, acc)
  end

  # The client reads :ready: it is up, and has said :here.
  defp act(%{"a" => "ClientUp"}, before, _now, acc) do
    queue = {before["cEp"], "toC"}

    case Map.get(acc.wire, queue, []) do
      [{:ready, _bytes, _} | rest] ->
        acc = %{acc | wire: Map.put(acc.wire, queue, rest)}
        {acc, arm} = step(acc, "0", {:connected, done()}, nil)
        {acc, _} = step(acc, "0", {:armed, 0}, nil)
        expect("the client arms its link", :arm in arm, %{acc | flight: false})

      other ->
        {:error, "the frame the client reads", ":ready", other}
    end
  end

  # The arriving server reads :here, and the listener takes it.
  defp act(%{"a" => "ServerHere", "p" => p}, _before, _now, acc) do
    p = key(p)
    queue = {String.to_integer(p), "toS"}

    case Map.get(acc.wire, queue, []) do
      [{:here, bytes, _} | rest] ->
        acc = %{acc | wire: Map.put(acc.wire, queue, rest)}
        {acc, asks} = step(acc, p, {:data, bytes, 0}, nil)
        {acc, up} = step(acc, p, {:registered, :ok, 0}, nil)

        with {:ok, acc} <- same("a server that reads :here", [:register], asks, acc),
             {:ok, acc} <- expect("registered, it opens", :open in up, acc),
             do: expect("and reads on", List.last(up) == {:read_next, false}, acc)

      other ->
        {:error, "the frame the arriving server reads", ":here", other}
    end
  end

  defp act(%{"a" => "Overtaken", "p" => p}, _before, _now, acc) do
    p = key(p)
    {acc, effects} = step(acc, p, :overtaken, nil)
    {acc, _} = step(acc, p, :stop, nil)
    {acc, _} = step(acc, p, {:terminate, :normal}, nil)

    with {:ok, acc} <- expect("the link is closed", :close in effects, acc),
         do: expect("and it stops", :stop_soon in effects, acc)
  end

  defp act(%{"a" => "HandshakeEnd", "p" => p}, _before, _now, acc) do
    p = key(p)
    {acc, effects} = step(acc, p, :handshake_timeout, nil)
    {acc, _} = step(acc, p, {:terminate, :normal}, nil)
    expect("past its deadline, it stops", {:stop, :normal} in effects, acc)
  end

  # Told by the listener that another connection has its id: it says so
  # to its client under proof, and lingers.
  defp act(%{"a" => "Replaced", "p" => p}, _before, _now, acc) do
    p = key(p)
    {acc, prove} = step(acc, p, :replaced, nil)
    {acc, _} = step(acc, p, {:replaced_proof, {:replaced, "proof"}}, nil)
    expect("it asks for the proof", :prove_replaced in prove, acc)
  end

  defp act(%{"a" => "ClientReplaced"}, before, _now, acc) do
    queue = {before["cEp"], "toC"}

    case Map.get(acc.wire, queue, []) do
      [{{:replaced, mac}, bytes, _} | _] ->
        {acc, verify} = step(acc, "0", {:data, bytes, 0}, nil)
        {acc, _} = step(acc, "0", {:replaced_verified, true}, nil)

        same("the proof is checked first", [{:verify_replaced, mac}], verify, %{
          acc
          | wire: Map.put(acc.wire, queue, [])
        })

      other ->
        {:error, "the frame the client reads", "{:replaced, proof}", other}
    end
  end

  # The peer's link is gone. What was written to it and not read is lost.
  defp act(%{"a" => "Down", "p" => p}, before, _now, acc) do
    p = key(p)
    {acc, effects} = step(acc, p, {:link_down, :closed}, nil)
    acc = %{acc | wire: Map.put(acc.wire, {ep(before, p), in_dir(p)}, [])}

    after_down =
      if p == "0",
        do: match?({:start_timer, :connect, _}, List.last(effects)),
        else: :stop_soon in effects

    with {:ok, acc} <- expect("the link is closed", :close in effects, acc),
         do: expect("a client dials again later, a server stops", after_down, acc)
  end

  defp act(%{"a" => "Stop", "p" => p}, _before, _now, acc) do
    p = key(p)
    {acc, effects} = step(acc, p, :stop, nil)
    {acc, _} = step(acc, p, {:terminate, :normal}, nil)
    same(":stop", [{:stop, :normal}], effects, acc)
  end

  defp act(%{"a" => a, "c" => c}, before, _now, acc)
       when a in ~w(RequestDown RequestLate RequestBusy RequestSend) do
    p = key(before["target"][c])

    by =
      cond do
        c in acc.constants["Infinite"] -> :infinity
        Map.get(acc.own, c, true) -> @later
        true -> @sooner
      end

    time = if before["expired"][c], do: @later + 1, else: 0
    {acc, _} = step(acc, p, {:request, {c, :tag}, {:call, bytes({ask(p), n(c)}), by}, time}, c)
    {:ok, acc}
  end

  defp act(%{"a" => "Timeout", "c" => c}, before, _now, acc) do
    {p, ref} = waiting(before, c)
    {acc, _} = step(acc, p, {:call_timeout, ref}, c)
    {:ok, acc}
  end

  defp act(%{"a" => "CallerGone", "c" => c}, before, _now, acc) do
    {p, ref} = waiting(before, c)
    {acc, _} = step(acc, p, {:gone, {:call, ref}}, c)
    {:ok, acc}
  end

  defp act(%{"a" => a, "p" => p}, before, _now, acc)
       when a in ~w(DeliverRun DeliverBusy DeliverAnswer DeliverLate DeliverCancel) do
    p = key(p)
    queue = {ep(before, p), in_dir(p)}

    case Map.get(acc.wire, queue, []) do
      [{_envelope, bytes, about} | rest] ->
        acc = %{acc | wire: Map.put(acc.wire, queue, rest)}
        {acc, effects} = step(acc, p, {:data, bytes, 0}, about)

        acc =
          Enum.reduce(effects, acc, fn
            {:start_handler, handler, _ref, _name, bytes}, acc ->
              {_ask, n} = :erlang.binary_to_term(bytes)

              %{acc | handlers: Map.put(acc.handlers, "c#{n}", {p, handler})}

            _, acc ->
              acc
          end)

        expect("the next frame is asked for", List.last(effects) == {:read_next, false}, acc)

      [] ->
        {:error, "a frame to deliver to #{p}", "one the code sent", "none"}
    end
  end

  defp act(%{"a" => "HandlerDeadline", "c" => c}, _before, _now, acc),
    do: handler(acc, c, fn handler -> {:handler_timeout, handler} end)

  defp act(%{"a" => "HandleAnswer", "c" => c}, before, _now, acc) do
    ref = before["hRef"][c]

    handler(acc, c, fn handler ->
      case before["hRes"][c] do
        "reply" ->
          {:answer, handler, {:reply, ref, bytes({:ok, n(c)})}, nil}

        "raised" ->
          complaint = {:call, :ask, :raised, {:error, %RuntimeError{message: "no"}, []}}
          {:answer, handler, {:fail, ref, :raised}, complaint}
      end
    end)
  end

  defp act(%{"a" => "HandleDown", "c" => c}, _before, _now, acc),
    do: handler(acc, c, fn handler -> {:handler_down, handler} end)

  # The replay's own: the network, the callers, and how a handler ends.
  defp act(%{"a" => a}, _before, _now, acc)
       when a in ~w(Drop Issue Expire GiveUp CallerExit CallerDie HandlerFinish HandlerDie),
       do: {:ok, acc}

  defp act(action, _before, _now, _acc),
    do: {:error, "an action this replay does not know", "a known action", action}

  defp handler(acc, c, event) do
    case acc.handlers do
      %{^c => {p, handler}} ->
        {acc, _} = step(acc, p, event.(handler), c)
        {:ok, acc}

      _ ->
        {:error, "a handler for #{c}", "one the code started", "none"}
    end
  end

  # ---- the cores ----

  defp create(acc, p),
    do: %{acc | cores: Map.put(acc.cores, p, acc.impl.new(config(p, acc.constants)))}

  # One event for the core of `p`. What it sent and whom it answered are
  # kept for the step's checks; `about` is the call a frame with no call
  # in it (a cancel, a failure) is about.
  defp step(acc, p, event, about) do
    {core, effects} = acc.impl.handle(Map.fetch!(acc.cores, p), event)
    sent = for {:send, envelope, bytes} <- effects, do: {p, envelope, bytes, about}
    replies = for {:reply, {c, _tag}, answer} <- effects, do: {c, answer, about}
    # Whoever asks the listener for the id is given it.
    holder = if :register in effects, do: String.to_integer(p), else: acc.holder

    {%{
       acc
       | holder: holder,
         cores: Map.put(acc.cores, p, core),
         sent: acc.sent ++ sent,
         replies: acc.replies ++ replies
     }, effects}
  end

  defp done,
    do: %{
      version: 1,
      their_hello: %{},
      window: {1_000, 1_000_000},
      revision: 5,
      max_frame_bytes: 1_048_576,
      id: :an_id,
      assigns: %{}
    }

  # ---- what a step must have done ----

  # What was sent is on the wire if its connection still carries bytes
  # (the model's SendOn), and the wire is the model's `net`.
  defp wire(nil, _now, acc), do: {:ok, acc}

  defp wire(before, now, acc) do
    wire =
      Enum.reduce(acc.sent, acc.wire, fn {p, envelope, bytes, about}, wire ->
        e = ep(before, p)

        if e > 0 and at(before["alive"], e),
          do:
            Map.update(
              wire,
              {e, out_dir(p)},
              [{envelope, bytes, about}],
              &(&1 ++ [{envelope, bytes, about}])
            ),
          else: wire
      end)

    code =
      for e <- 1..acc.constants["MaxEpoch"] do
        Map.new(["toC", "toS"], fn dir ->
          {dir,
           for(
             {envelope, _bytes, about} <- Map.get(wire, {e, dir}, []),
             do: frame(envelope, about)
           )}
        end)
      end

    same("the frames on each connection", now["net"], code, %{acc | wire: wire})
  end

  defp frame(:ready, _about), do: %{"t" => "ready"}
  defp frame(:here, _about), do: %{"t" => "here"}
  defp frame({:replaced, _proof}, _about), do: %{"t" => "replaced"}

  defp frame({:call, ref, bytes, _left}, _about) do
    {_ask, n} = :erlang.binary_to_term(bytes)
    frame("call", ref, "c#{n}", "none")
  end

  defp frame({:cancel, ref}, about), do: frame("cancel", ref, about, "none")

  defp frame({:reply, ref, bytes}, _about) do
    {:ok, n} = :erlang.binary_to_term(bytes)
    frame("ans", ref, "c#{n}", "reply")
  end

  defp frame({:fail, ref, why}, about), do: frame("ans", ref, about, Atom.to_string(why))
  defp frame(t, ref, g, why), do: %{"t" => t, "ref" => ref, "g" => g, "why" => why}

  # Every caller answered in this step, with what, and for which call the
  # answer was made: the model's `peerAns`.
  defp answers(nil, _now, acc), do: {:ok, acc}

  defp answers(before, now, acc) do
    model =
      for {c, said} <- now["peerAns"],
          %{"v" => v, "for" => made_for} <- Enum.drop(said, length(before["peerAns"][c])),
          do: {c, answer(v), made_for}

    code =
      for {c, answer, about} <- acc.replies do
        case answer do
          # A reply goes to its caller as its bytes.
          {:reply, bytes} -> {c, :ok, "c#{elem(:erlang.binary_to_term(bytes), 1)}"}
          # The model has one busy: the code tells the other side's apart
          # from its own, which is what a caller is given, not the wire.
          {:error, {:remote, :busy}} -> {c, {:error, :busy}, about || c}
          {:error, reason} -> {c, {:error, reason}, about || c}
        end
      end

    same("the callers answered", Enum.sort(model), Enum.sort(code), acc)
  end

  # A message or reply as the bytes it is handed over and sent as
  # (`Hermetic.Codec.say/1`).
  defp bytes(term), do: :erlang.term_to_binary(term)

  defp answer("reply"), do: :ok
  defp answer("timeout_unsent"), do: {:error, :timeout}
  defp answer(v), do: {:error, String.to_existing_atom(v)}

  # ---- the abstraction ----

  defp check(now, acc) do
    procs = Map.keys(now["st"])

    model =
      Map.new(procs, fn p ->
        {p,
         %{
           st: now["st"][p],
           next: now["nextRef"][p],
           pending:
             Enum.sort(for(%{"ref" => ref, "call" => c} <- now["pending"][p], do: {ref, c})),
           running: Enum.sort(for(c <- now["running"][p], do: {c, now["hRef"][c]}))
         }}
      end)

    code =
      Map.new(procs, fn p ->
        case acc.cores do
          %{^p => core} ->
            calls = %{}
            calls = for {c, {^p, handler}} <- acc.handlers, into: calls, do: {handler, c}

            {p,
             %{
               st: st(p, core, acc),
               next: core.calls.next,
               pending:
                 Enum.sort(
                   for {ref, {{:call, ref}, {{c, _tag}, _name, _timed?, _started}}} <-
                         core.calls.waiting,
                       do: {ref, c}
                 ),
               running:
                 Enum.sort(
                   for {handler, {ref, _kept}} <- core.running.handlers,
                       do: {Map.get(calls, handler), ref}
                 )
             }}

          _ ->
            {p, %{st: "idle", next: 0, pending: [], running: []}}
        end
      end)

    with {:ok, acc} <- same("the peers, abstracted", model, code, acc),
         do:
           same("who holds the id (the last to ask the listener)", now["holder"], acc.holder, acc)
  end

  defp st("0", core, acc) do
    case {core.status, acc.impl.phase(core)} do
      {:up, :up} ->
        "up"

      {:down, phase} when phase in [:connecting, :backing_off] ->
        if acc.flight, do: "dialing", else: "down"

      {:replaced, :replaced} ->
        "replaced"

      other ->
        inspect(other)
    end
  end

  defp st(_server, core, acc) do
    case {core.status, acc.impl.phase(core)} do
      {:up, :up} -> "up"
      {:down, :handshaking} -> "shaking"
      {:down, :arriving} -> "arriving"
      {:down, :stopping} -> "down"
      # Replaced: it has said so, and waits for its client to close.
      {:down, :lingering} -> "down"
      {_, :stopped} -> "gone"
      other -> inspect(other)
    end
  end

  # ---- reading the model ----

  # For each call whose handler is stopped at its deadline: whether its
  # caller is told (the deadline was this side's). When the connection
  # no longer carries bytes the model shows no difference, and neither
  # does the replay.
  defp own(trace) do
    trace
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(%{}, fn
      [{_, before}, {%{"a" => "HandlerDeadline", "c" => c}, now}], own ->
        p = key(before["hOwner"][c])
        e = ep(before, p)
        sent = fn state -> length(at(state["net"], e)[out_dir(p)]) end
        Map.put(own, c, not at(before["alive"], e) or sent.(now) > sent.(before))

      _, own ->
        own
    end)
  end

  # The peer process call c waits on, and its ref.
  defp waiting(state, c) do
    hd(
      for {p, pending} <- state["pending"], %{"ref" => ref, "call" => ^c} <- pending, do: {p, ref}
    )
  end

  defp ep(state, "0"), do: state["cEp"]
  defp ep(_state, p), do: String.to_integer(p)

  defp out_dir("0"), do: "toS"
  defp out_dir(_), do: "toC"
  defp in_dir("0"), do: "toC"
  defp in_dir(_), do: "toS"

  defp n("c" <> n), do: String.to_integer(n)

  defp ask("0"), do: :ask
  defp ask(_server), do: :ask_back

  defp key(p) when is_integer(p), do: Integer.to_string(p)
  defp key(p) when is_binary(p), do: p

  defp expect(_what, true, acc), do: {:ok, acc}
  defp expect(what, false, _acc), do: {:error, what, true, false}
end
