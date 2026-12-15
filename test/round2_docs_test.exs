# Contracts and routers copied from the docs, so the samples themselves
# are what is compiled and run. Module names are prefixed so nothing else
# in the suite sees them.

defmodule Round2Docs.Coffee.Protocol do
  @moduledoc false
  # README.md:9-19, as written.
  use Hermetic.Contract

  hello([shop: {:string, max: 32}], from: :client)

  call(:charge, [card: {:string, max: 19}, cents: {:integer, min: 1, max: 50_000}],
    from: :client,
    reply: [
      approved: [balance: :integer],
      declined: [reason: {:one_of, [:no_such_card, :not_enough]}]
    ]
  )

  cast(:price, [item: {:string, max: 32}, cents: {:integer, min: 0, max: 10_000}], from: :server)
end

defmodule Round2Docs.Coffee.Menu do
  @moduledoc false
  def price(_item, _cents), do: :ok
end

defmodule Round2Docs.Coffee.Shop do
  @moduledoc false
  use Hermetic.Router, contract: Round2Docs.Coffee.Protocol, role: :client
  cast(:price, Round2Docs.Coffee.Menu, :price)
end

defmodule Round2Docs.Relay.Protocol do
  @moduledoc false
  # docs/guide.md:17-32, as written.
  use Hermetic.Contract

  hello([node: {:string, max: 64}, region: {:optional, {:string, max: 32}}], from: :client)

  call(:grant, [key: {:string, max: 64}],
    from: :client,
    reply: [granted: [expires_at: :integer], refused: []]
  )

  call(:refresh, [keys: {:list, {:string, max: 64}, max: 10_000}],
    from: :client,
    reply: [
      grants: [
        grants: {:list, {:map, [key: {:string, max: 64}, expires_at: :integer]}, max: 10_000}
      ]
    ]
  )

  cast(:revoke, [key: {:string, max: 64}], from: :server)
end

defmodule Round2Docs.Mothership.Grants do
  @moduledoc false
  def grant(_key), do: :refused
  def refresh(_keys), do: {:grants, []}
end

defmodule Round2Docs.Mothership.Router do
  @moduledoc false
  # docs/guide.md:46-51.
  use Hermetic.Router, contract: Round2Docs.Relay.Protocol, role: :server
  call(:grant, Round2Docs.Mothership.Grants, :grant)
  call(:refresh, Round2Docs.Mothership.Grants, :refresh)
end

defmodule Round2Docs.Relay.Revokes do
  @moduledoc false
  def revoke(_key), do: :ok
end

defmodule Round2Docs.Relay.Router do
  @moduledoc false
  # Not in the guide; the guide's client child spec names one.
  use Hermetic.Router, contract: Round2Docs.Relay.Protocol, role: :client
  cast(:revoke, Round2Docs.Relay.Revokes, :revoke)
end

defmodule Round2Docs.Moduledoc.Protocol do
  @moduledoc false
  # lib/hermetic.ex, as written.
  use Hermetic.Contract
  hello([region: {:string, max: 32}], from: :client)
  call(:grant, [host: :string], from: :client, reply: [granted: [until: :integer], refused: []])
  cast(:revoke, [host: :string], from: :server)
end

defmodule Round2Docs.Moduledoc.Revokes do
  @moduledoc false
  def revoke(_host), do: :ok
end

defmodule Round2Docs.Moduledoc.RelayRouter do
  @moduledoc false
  use Hermetic.Router, contract: Round2Docs.Moduledoc.Protocol, role: :client
  cast(:revoke, Round2Docs.Moduledoc.Revokes, :revoke)
end

defmodule Round2Docs.Plain do
  @moduledoc false
  use Hermetic.Contract, name: "round2.plain"
  cast(:report, [data: :plain], from: :client)
end

defmodule Round2Docs.Hold do
  @moduledoc false
  use Hermetic.Contract, name: "round2.hold"
  call(:hold, [], from: :client, reply: [done: []])
end

defmodule Round2Docs.Holder do
  @moduledoc false
  def hold(peer) do
    send(peer.assigns.test, {:handler, self()})
    Process.sleep(5_000)
    :done
  end
end

defmodule Round2Docs.HoldRouter do
  @moduledoc false
  use Hermetic.Router, contract: Round2Docs.Hold, role: :server
  call(:hold, Round2Docs.Holder, :hold, peer: true)
end

defmodule Hermetic.Round2DocsTest do
  @moduledoc """
  Claims in Hermetic's documentation, held to the code.

  Tests under "was false" each failed at af64406, where the docs said
  one thing and the code did another; each now holds whichever was
  corrected, the code or the docs. Tests under "true but untested"
  cover claims about security or failure that no other test did.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Test.{V1, V2, ServerRouter, ClientRouter, Greeting, GreetingRouter, Wire}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @secret :crypto.strong_rand_bytes(32)
  @tls Path.expand("support/tls", __DIR__)

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp up?(peer), do: Hermetic.info(peer).status == :up

  defp listen(opts) do
    defaults = [contract: V1, router: ServerRouter, transport: :tcp, anyone: true, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.port(listener)}
  end

  defp dial(port, opts) do
    defaults = [contract: V1, transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp memory_pair(opts \\ []) do
    at = {:round2, make_ref()}
    test = self()

    listener =
      start_supervised!(
        {Hermetic.Listener,
         [
           transport: :memory,
           address: at,
           contract: Keyword.get(opts, :contract, Greeting),
           router: Keyword.get(opts, :router, GreetingRouter),
           hello: Keyword.get(opts, :server_hello, %{site: "here"}),
           authenticate: fn hello ->
             {:ok, hello[:id] || make_ref(), %{tier: :paid, test: test}}
           end
         ] ++ @fast_listener},
        id: make_ref()
      )

    peer =
      start_supervised!(
        {Hermetic.Peer,
         [
           transport: :memory,
           address: at,
           contract: Keyword.get(opts, :contract, Greeting),
           hello: Keyword.get(opts, :hello, %{id: "runner"})
         ] ++ @fast},
        id: make_ref()
      )

    assert eventually(fn -> up?(peer) end)
    {listener, peer}
  end

  defp start_quietly(module, opts) do
    {result, _log} = with_log(fn -> start_unlinked(module, opts) end)

    case result do
      {:ok, pid} ->
        GenServer.stop(pid)
        :started

      other ->
        other
    end
  end

  # ==================================================================
  # FALSE: the docs say one thing, the code does another.
  # ==================================================================

  describe "was false: doc samples that don't run as written" do
    # README.md:40-41
    #   {:ok, hq} =
    #     Hermetic.connect(contract: Coffee.Protocol, router: Coffee.Shop,
    #       host: "hq.example", port: 4100, secret: secret, hello: %{shop: "Main Street"})
    # The default transport is :tcp, and "hq.example" isn't loopback, so
    # the plaintext rule (README.md:126) refuses it at start. (The listener
    # at README.md:31 binds loopback only, so no shop could reach it
    # either.)
    test "README: the shop dials headquarters as written" do
      result =
        start_quietly(Hermetic.Peer,
          contract: Round2Docs.Coffee.Protocol,
          router: Round2Docs.Coffee.Shop,
          host: "hq.example",
          port: 4100,
          transport: :tls,
          socket: [cacertfile: "ca.pem"],
          secret: @secret,
          hello: %{shop: "Main Street"}
        )

      assert result == :started, "README's connect is refused: #{why(result)}"
    end

    # lib/hermetic.ex:12-30 (Hermetic moduledoc)
    #   use Hermetic.Contract  (no hello)
    #   {:ok, mothership} = Hermetic.connect(contract: Relay.Protocol, router: Relay.Router,
    #     host: "mothership.example", port: 4100, hello: %{token: "...", region: "sjc"})
    # A contract that describes no hello takes only %{} (lib/hermetic/contract.ex:56),
    # so this hello raises; and "mothership.example" over :tcp is refused
    # as plaintext. The sample also puts a token in a hello, which
    # contract.ex:60 says secrets don't belong in.
    test "Hermetic moduledoc: the client dials as written" do
      result =
        start_quietly(Hermetic.Peer,
          contract: Round2Docs.Moduledoc.Protocol,
          router: Round2Docs.Moduledoc.RelayRouter,
          host: "mothership.example",
          port: 4100,
          transport: :tls,
          socket: [cacertfile: "ca.pem"],
          secret: @secret,
          hello: %{region: "sjc"}
        )

      assert result == :started, "the moduledoc's connect raises: #{why(result)}"
    end

    # docs/guide.md:90-97, "the shape is the one in production" (guide.md:3-4)
    #   {Hermetic.Peer, name: Relay.Mothership, contract: Relay.Protocol, router: Relay.Router,
    #    host: "mothership.internal", port: 4900, secret: ..., hello: %{node: ..., region: ...}}
    # No transport: and no unencrypted:, so plain TCP to a non-loopback
    # name: refused at start, before any DNS.
    test "guide: the relay's child spec starts as written" do
      result =
        start_quietly(Hermetic.Peer,
          contract: Round2Docs.Relay.Protocol,
          router: Round2Docs.Relay.Router,
          host: "mothership.internal",
          port: 4900,
          transport: :tcp,
          anyone: true,
          network_encrypts: true,
          secret: @secret,
          hello: %{node: "machine-1", region: "sjc"}
        )

      refute match?({:error, {%ArgumentError{message: "plain TCP" <> _}, _}}, result),
             "guide.md's dialing child spec is refused as plaintext"
    end

    # docs/guide.md:71-78
    #   {Hermetic.Listener, name: Mothership.Relays, contract: Relay.Protocol,
    #    router: Mothership.Router, port: 4900, ip: "fly-local-6pn", secret: ..., authenticate: ...}
    # Plain TCP bound to a non-loopback name without unencrypted:.
    test "guide: the mothership's listener starts as written" do
      result =
        start_quietly(Hermetic.Listener,
          contract: Round2Docs.Relay.Protocol,
          router: Round2Docs.Mothership.Router,
          port: 0,
          ip: "fly-local-6pn",
          transport: :tcp,
          anyone: true,
          network_encrypts: true,
          secret: @secret,
          authenticate: fn hello -> {:ok, hello.node} end
        )

      refute match?({:error, {%ArgumentError{message: "plain TCP" <> _}, _}}, result),
             "guide.md's listener child spec is refused as plaintext"
    end
  end

  describe "was false: the seal" do
    # README.md:108
    #   "A frame that isn't a term, or a message the contract doesn't
    #    describe, closes the connection."
    # A call the contract doesn't describe is answered {:fail, ref,
    # :refused} and the connection stays (peer.ex:35-36, and
    # hermetic_test "a call the contract does not allow is refused, and
    # the connection stays"); a cast is dropped and logged.
    test "README: a message the contract doesn't describe is refused, and the connection stays" do
      {_listener, port} = listen([])
      {s, {:ready, nil}} = Wire.handshake(port, contract: V1)

      capture_log(fn ->
        :ok = Wire.send_term(s, {:call, 0, {:launch, :missiles}, nil})
        :ok = Wire.send_term(s, {:cast, 1, {:launch, :missiles}})
        :ok = Wire.send_term(s, {:call, 1, {:grant, "a"}, nil})
        Process.sleep(100)
      end)

      # Ignoring heartbeats and acknowledgements (the dropped cast still
      # takes its number, and is acknowledged), what comes back is the
      # refusal and then the answer to the honest call that followed it,
      # on the same socket.
      assert {:ok, {:reply, 1, _}} = until_closed(s),
             "the connection closed after a message the contract doesn't describe"
    end

    # The other side decides how many messages are refused, so it must
    # not decide how many lines are logged (docs/operations.md).
    test "a peer that keeps sending what the contract refuses is logged once" do
      {_listener, port} = listen([])
      {s, {:ready, nil}} = Wire.handshake(port, contract: V1)

      log =
        capture_log(fn ->
          for n <- 1..50, do: :ok = Wire.send_term(s, {:call, n, {:launch, :missiles}, nil})
          for n <- 1..50, do: :ok = Wire.send_term(s, {:cast, n, {:launch, :missiles}})
          :ok = Wire.send_term(s, {:call, 51, {:grant, "a"}, nil})
          Process.sleep(300)
        end)

      assert length(String.split(log, "refused a")) == 2, log
    end

    # docs/spec.md:21 (S2)
    #   "no integer past 64 bits unless the contract says so"
    # docs/security.md:23
    #   "An integer is 64 bits unless the contract gives it a range, so a
    #    bignum of hundreds of kilobytes is refused, not computed on."
    # A :plain field takes any number (codec.ex:154), bignums included.
    test "S2: a bignum inside a :plain field is refused" do
      bignum = Integer.pow(2, 100_000)

      assert {:error, _} =
               Hermetic.Codec.message(Round2Docs.Plain, :cast, :client, {:report, bignum}),
             "a #{div(100_000, 8)}-byte integer passed as :plain"

      assert {:error, _} =
               Hermetic.Codec.message(
                 Round2Docs.Plain,
                 :cast,
                 :client,
                 {:report, %{"n" => [bignum]}}
               )
    end
  end

  describe "was false: the handshake" do
    # docs/spec.md:23 (S3)
    #   "No one without the secret ... can't make either side decode anything"
    # The server decodes a stranger's first frame (and its proof frame)
    # as a term before anything is proven (peer.ex:385-386, 395-396):
    # bounded by max_hello and [:safe], but decoded. The refusal it
    # sends back tells which: :not_a_hello for a term, :not_a_term for
    # bytes that aren't one. Only the hello bytes inside are held back.
    test "S3: a stranger can't make a server with a secret decode anything" do
      {_listener, port} = listen(secret: @secret)

      refusal = fn frame ->
        s = Wire.open(port)
        :ok = :gen_tcp.send(s, frame)
        {:ok, answer} = Wire.recv_term(s)
        :gen_tcp.close(s)
        answer
      end

      not_a_term = refusal.("\x00\x01 these are not a term")
      decoded = refusal.(:erlang.term_to_binary(List.duplicate(%{"k" => "v"}, 2_000)))

      assert decoded == not_a_term,
             "a stranger's 2,000-map term was decoded and told apart: #{inspect(decoded)} vs #{inspect(not_a_term)}"
    end

    # README.md:156
    #   "Both sides need the same contract, byte for byte. Hermetic tells
    #    you at connect when they differ (:contract_mismatch)."
    # Stale since shapes: contracts that differ connect and speak what
    # they share (README.md:116, docs/evolving.md).
    test "README: contracts that differ connect, and speak what they share" do
      {_listener, port} = listen([])
      client = dial(port, contract: V2)

      assert eventually(fn -> up?(client) end, 50)
      assert [_ | _] = Hermetic.info(client).shared
    end
  end

  describe "was false: failure is noticed, and told" do
    # docs/spec.md:37 (F1)
    #   "A connection that stops working is declared down within dead_after."
    # Also peer.ex:52-53: "nothing heard for dead_after (45 s) and the
    # connection is dead". The check runs on the heartbeat tick and asks
    # for strictly more than dead_after of silence (peer.ex:723), so down
    # comes after dead_after, up to dead_after + heartbeat_ms: 45 to 60 s
    # with the defaults.
    test "F1: a silent server is declared down within dead_after plus a heartbeat" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(l)

      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(l)
        :ok = Wire.welcome(s)
        :ok = Wire.send_term(s, Wire.ready())
        Process.sleep(:infinity)
      end)

      dead_after = 1_100

      peer =
        start_supervised!(
          {Hermetic.Peer,
           contract: V1,
           router: ClientRouter,
           transport: :tcp,
           anyone: true,
           host: "127.0.0.1",
           port: port,
           heartbeat_ms: 1_000,
           dead_after_ms: dead_after,
           backoff_ms: {5_000, 5_000}},
          id: make_ref()
        )

      Hermetic.monitor(peer)
      assert_receive {:hermetic, ^peer, now}
      if now == :down, do: assert_receive({:hermetic, ^peer, :up}, 2_000)
      up_at = System.monotonic_time(:millisecond)

      assert_receive {:hermetic, ^peer, :down}, 5_000
      silent_for = System.monotonic_time(:millisecond) - up_at

      assert silent_for <= dead_after + 1_000 + 250,
             "declared down after #{silent_for} ms of silence; dead_after is #{dead_after} ms"
    end

    # docs/spec.md:39 (F2)
    #   "Every watcher hears every change, including the peer itself ending."
    # monitor/1 adds the watcher to the peer's own state and the peer
    # tells it from terminate/2 (peer.ex:654-655). A peer that is killed
    # (a supervisor's brutal_kill, Process.exit(pid, :kill), an OOM kill)
    # runs no terminate, and its watchers hear nothing, ever: they still
    # think it :up.
    test "F2: a peer killed outright can't tell its watchers; Process.monitor can" do
      {_listener, peer} = memory_pair()
      :ok = Hermetic.monitor(peer)
      assert_receive {:hermetic, ^peer, :up}
      ref = Process.monitor(peer)

      Process.exit(peer, :kill)

      assert_receive {:DOWN, ^ref, :process, ^peer, :killed}, 1_000
      refute_received {:hermetic, ^peer, :down}
    end
  end

  describe "was false: under load, and strangers" do
    # docs/spec.md:25 (S4)
    #   "Nothing a stranger sends stops the listener serving others.
    #    Garbage at any step, idle connections, port scans, bursts."
    # Idle connections count against max_peers until their hello times
    # out (5 s a step), so a stranger holding max_peers of them stops
    # everyone else. docs/security.md:49 and README.md:158 say so; S4
    # says the opposite.
    test "S4: idle connections hold max_peers, as conceded, until they go" do
      {_listener, port} = listen(max_peers: 3)

      idle =
        for _ <- 1..3 do
          {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
          s
        end

      Process.sleep(100)

      {client, _log} = with_log(fn -> dial(port, []) end)
      refute eventually(fn -> up?(client) end, 10)

      Enum.each(idle, &:gen_tcp.close/1)
      {served, _log} = with_log(fn -> eventually(fn -> up?(client) end, 150) end)
      assert served, "the idle sockets went and the honest client still wasn't served"
    end

    # docs/spec.md:55 (L4)
    #   "Nothing is left behind. A connection that ends leaves no process,
    #    no registration and no socket."
    # A call's handler is spawn_monitor'ed, not linked (peer.ex:911), and
    # down/2 only forgets it (peer.ex:529-538): it runs on after its
    # connection, and its server peer, are gone.
    test "L4: a connection that ends leaves no handler process behind" do
      # Was red: handlers ran on after their connection. Now stopped.
      {listener, client} =
        memory_pair(
          contract: Round2Docs.Hold,
          router: Round2Docs.HoldRouter,
          server_hello: %{},
          hello: %{}
        )

      spawn(fn -> Hermetic.call(client, :hold, 10_000) end)
      assert_receive {:handler, handler}, 1_000

      [{_id, server}] = Hermetic.Test.Listening.peers(listener)
      ref = Process.monitor(server)
      GenServer.stop(client)
      assert_receive {:DOWN, ^ref, :process, ^server, _}, 2_000

      assert eventually(fn -> not Process.alive?(handler) end, 25),
             "the connection and its server peer are gone; its handler still runs"
    end
  end

  describe "was false: the plaintext rule" do
    # README.md:126
    #   "Plain :tcp: loopback only, which is where a TCP listener binds
    #    unless told otherwise. Off loopback it's refused unless you say
    #    network_encrypts: true ... Nobody ends up sending
    #    plaintext across a network by accident."
    # docs/security.md:43, docs/spec.md:27 (S5) say the same.
    # The rule checks ip: only. socket: options are appended after the
    # loopback bind (transport.ex:163), and gen_tcp takes the last ip:, so
    # socket: [ip: {0, 0, 0, 0}] listens on every address, in plaintext,
    # with no claim made.
    test "S5: a plain TCP listener can't be bound off loopback through socket:" do
      result =
        start_quietly_keep(Hermetic.Listener,
          contract: V1,
          router: ServerRouter,
          transport: :tcp,
          anyone: true,
          port: 0,
          socket: [ip: {0, 0, 0, 0}]
        )

      case result do
        {:ok, listener} ->
          {:ok, {ip, _}} = :inet.sockname(Hermetic.Test.Listening.state(listener).listen.socket)
          GenServer.stop(listener)

          assert Hermetic.Transport.loopback?(ip),
                 "plain TCP listening on #{:inet.ntoa(ip)} with no unencrypted: claim"

        {:error, {%ArgumentError{}, _}} ->
          :ok
      end
    end

    # lib/hermetic.ex:75-76 (connect/1 options)
    #   "`host:`, `port:`, `socket:` (...), `ip:` to bind"
    # Transport.connect/5 never reads ip: (transport.ex:68-81). Given an
    # address this machine doesn't have (192.0.2.1, TEST-NET-1), a client
    # that bound to it could not connect; this one does, so ip: was
    # ignored.
    test "connect: ip: binds the client's socket" do
      {_listener, port} = listen([])
      client = dial(port, ip: {192, 0, 2, 1})

      refute eventually(fn -> up?(client) end, 50),
             "connected from an address this machine doesn't have: ip: was ignored"
    end
  end

  describe "was false: limits" do
    # lib/hermetic/contract.ex:192-193 (the compile error)
    #   "too many messages to negotiate in a handshake; split it into
    #    contracts of a thousand messages or fewer"
    # The cap is 48,000 bytes of shape (contract.ex:188), and each message
    # costs its name's length plus ~26 bytes. With 40-byte names, 800
    # messages are already too many.
    test "a contract too big for a handshake says how big, and what the cap is" do
      names =
        for i <- 1..800,
            do:
              "cast :m#{String.pad_leading(Integer.to_string(i), 4, "0")}_#{String.duplicate("x", 34)}, [], from: :client"

      source = """
      defmodule Round2Docs.EightHundred do
        use Hermetic.Contract, name: "round2.eight_hundred"
        #{Enum.join(names, "\n")}
      end
      """

      result =
        try do
          Code.compile_string(source)
          :compiled
        rescue
          e in CompileError -> e.description
        end

      assert result =~ "more than the 48,000"
      assert result =~ "about 30 bytes plus its name"
    end
  end

  # ==================================================================
  # TRUE, and not tested elsewhere: security and failure behaviour.
  # ==================================================================

  describe "true but untested" do
    # lib/hermetic.ex:103-104
    #   "If it raises, the client is refused."
    test "an authenticate that raises refuses the client, and the listener goes on" do
      {_listener, port} =
        listen(
          authenticate: fn
            %{id: "bad"} -> raise "boom"
            %{id: "throws"} -> throw(:no)
            hello -> {:ok, hello[:id]}
          end
        )

      capture_log(fn ->
        assert {_, {:refused, :not_allowed}} =
                 Wire.handshake(port, contract: V1, hello: %{id: "bad"})

        assert {_, {:refused, :not_allowed}} =
                 Wire.handshake(port, contract: V1, hello: %{id: "throws"})
      end)

      assert {_, {:ready, nil}} = Wire.handshake(port, contract: V1, hello: %{id: "good"})
    end

    # docs/security.md:37
    #   "A failed call is one of the reasons Hermetic gives (...); anything
    #    else the other side sends is :failed. It can't make a call look as
    #    if it timed out or never left."
    # Since handshake revision 3 the other side may say :timeout (its
    # handler ran past its call_timeout and was stopped): that says what
    # a timeout here says, that the call may have run, so it is let
    # through; it still can't make a call look as if it never left.
    test "a server can't make a call look disconnected or unshared; :timeout says it may have run" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(l)

      spawn_link(fn ->
        {:ok, s} = :gen_tcp.accept(l)
        :ok = Wire.welcome(s)
        :ok = Wire.send_term(s, Wire.ready())
        :ok = :inet.setopts(s, active: true)
        fake(s, [:timeout, :disconnected, :not_shared, {:invalid, :x}, :raised])
      end)

      client = dial(port, router: ClientRouter, backoff_ms: {5_000, 5_000})
      assert eventually(fn -> up?(client) end)

      results = for _ <- 1..5, do: Hermetic.call(client, {:grant, "a"}, 2_000)

      assert results == [
               {:error, :timeout},
               {:error, :failed},
               {:error, :failed},
               {:error, :failed},
               {:error, :raised}
             ]
    end

    # docs/spec.md:21 (S2) "nothing over max_frame", over TLS: the cap is
    # a socket option (packet_size), and only tested over TCP and :memory.
    test "over TLS too, a frame over max_frame ends the connection" do
      {_listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          hello: %{site: "here"},
          authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end,
          transport: :tls,
          max_frame_bytes: 1_000,
          socket: [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]
        )

      client =
        dial(port,
          contract: Greeting,
          host: "localhost",
          hello: %{id: "honest"},
          transport: :tls,
          socket: [verify: :verify_peer, cacertfile: ~c"#{@tls}/ca.pem"],
          backoff_ms: {5_000, 5_000}
        )

      assert eventually(fn -> up?(client) end)
      :ok = Hermetic.monitor(client)
      assert_receive {:hermetic, ^client, :up}

      # Under the cap: fine. Over it, as one frame (written on the
      # client's socket by hand, past its own contract check): the server
      # closes the connection.
      assert {:ok, {:you, "honest", :paid}} = Hermetic.call(client, :me)

      capture_log(fn ->
        send_raw_over(client, {:cast, 1, {:shout, String.duplicate("x", 5_000)}})
      end)

      assert_receive {:hermetic, ^client, :down}, 2_000
    end

    # docs/evolving.md:61-75: the sample test, run.
    test "evolving.md's published-shape test runs as written" do
      path = Path.join(System.tmp_dir!(), "round2-#{System.unique_integer([:positive])}.etf")
      File.write!(path, :erlang.term_to_binary(V1.__hermetic__(:shape)))

      published = path |> File.read!() |> :erlang.binary_to_term()
      diff = Hermetic.Contract.diff(published, V1)
      assert diff.same?
      assert diff.changed == []
      assert diff.only_left == []

      diff = Hermetic.Contract.diff(published, V2)
      assert diff.changed == ["grant"]
      File.rm(path)
    end
  end

  # ---- helpers ----

  defp why({:error, {%{__exception__: true} = e, _}}), do: Exception.message(e)
  defp why(other), do: inspect(other)

  # A listener is a supervisor (Hermetic.Listener), started linked to
  # nothing as GenServer.start/2 starts a peer.
  defp start_unlinked(Hermetic.Listener, opts), do: Hermetic.Test.Listening.start(opts)
  defp start_unlinked(module, opts), do: GenServer.start(module, opts)

  defp start_quietly_keep(module, opts) do
    {result, _log} = with_log(fn -> start_unlinked(module, opts) end)
    result
  end

  # The connection closing, or the first answer to an honest call.
  defp until_closed(s) do
    case Wire.recv_term(s, 1_000) do
      {:ok, {:fail, 0, :refused}} -> until_closed(s)
      {:ok, term} -> if Wire.unasked?(term), do: until_closed(s), else: {:ok, term}
      other -> other
    end
  end

  # A fake server: answers each call with the next reason in `reasons`.
  defp fake(s, reasons) do
    receive do
      {:tcp, ^s, frame} ->
        case :erlang.binary_to_term(frame) do
          {:call, ref, _, _left} ->
            [reason | rest] = reasons
            :ok = Wire.send_term(s, {:fail, ref, reason})
            fake(s, rest)

          # It sends no casts and so handles none: 0, 0.
          {:ping, _sent, _handled} ->
            :ok = Wire.send_term(s, Wire.beat(:pong))
            fake(s, reasons)

          _ ->
            fake(s, reasons)
        end

      {:tcp_closed, ^s} ->
        :ok
    end
  end

  # Writes an envelope on the client's own socket, past its contract
  # check, as a client built from another contract would.
  defp send_raw_over(client, envelope) do
    %{transport: t} = :sys.get_state(client)
    :ok = Hermetic.Transport.send(t, :erlang.term_to_binary(envelope))
  end
end
