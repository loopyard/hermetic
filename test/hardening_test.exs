defmodule Hermetic.HardeningTest do
  @moduledoc """
  What a peer that is broken, hostile, or holds the wrong secret cannot
  do. Each was found by looking at Hermetic as an attacker on the same
  network would, and is pinned at the lowest layer that can show it.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Codec
  alias Hermetic.Test.{Greeting, GreetingRouter, V1, ServerRouter, Wire}

  @secret :crypto.strong_rand_bytes(32)
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp listen(opts) do
    test = self()

    defaults = [
      contract: Greeting,
      router: GreetingRouter,
      transport: :tcp,
      anyone: true,
      port: 0,
      hello: %{site: "here"},
      authenticate: fn hello -> {:ok, hello.id, %{tier: :paid, test: test}} end
    ]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)})

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [
      contract: Greeting,
      transport: :tcp,
      anyone: true,
      host: "127.0.0.1",
      port: port,
      hello: %{id: "node-1"}
    ]

    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  describe "frames" do
    test "a compressed frame is refused before it is inflated" do
      bomb = :erlang.term_to_binary(:binary.copy(<<0>>, 50_000_000), compressed: 9)
      assert byte_size(bomb) < 100_000
      assert {:error, :compressed} = Codec.decode(bomb)
    end

    test "a compressed hello is refused and the connection closed, uninflated" do
      {_listener, port} = listen([])
      {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])
      hello = {:hello, 4, "greeting", :binary.copy(<<0>>, 10_000_000), <<0::256>>}
      :ok = :gen_tcp.send(s, :erlang.term_to_binary(hello, compressed: 9))
      assert {:ok, frame} = :gen_tcp.recv(s, 0, 1_000)
      assert {:refused, :compressed} = :erlang.binary_to_term(frame)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000)
    end

    test "an improper list is refused, not raised on" do
      refute Codec.valid?({:list, {:integer, []}, []}, [1 | 2])
      refute Codec.valid?({:list, {:integer, []}, [max: 2]}, [1, 2, 3])
      refute Codec.plain?([1 | 2])
      refute Codec.plain?(Enum.reduce(1..100, :x, &[&2, &1]))
    end
  end

  describe "the hello the contract describes" do
    test "is checked before authenticate sees it" do
      assert :ok = Codec.hello(Greeting.__hermetic__(:hello).client, %{id: "a"})
      assert :ok = Codec.hello(Greeting.__hermetic__(:hello).client, %{id: "a", region: "sjc"})
      assert {:error, {:bad_hello, :id}} = Codec.hello(Greeting.__hermetic__(:hello).client, %{})

      assert {:error, :bad_hello} =
               Codec.hello(Greeting.__hermetic__(:hello).client, %{id: "a", x: 1})

      assert {:error, {:bad_hello, :id}} =
               Codec.hello(Greeting.__hermetic__(:hello).client, %{id: 7})

      assert {:error, :bad_hello} = Codec.hello(Greeting.__hermetic__(:hello).client, id: "a")
    end

    test "a hello that does not fit is never sent, and is refused if it comes" do
      too_long = %{id: "far too long for sixteen bytes"}

      assert_raise ArgumentError, ~r/doesn't fit/, fn ->
        Hermetic.Peer.init(
          contract: Greeting,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: 1,
          hello: too_long
        )
      end

      {_listener, port} = listen(authenticate: fn _ -> flunk("authenticate saw a bad hello") end)

      assert {_, {:refused, :bad_hello}} =
               Wire.handshake(port, contract: Greeting, hello: too_long)
    end

    test "is part of the fingerprint" do
      refute Greeting.__hermetic__(:fingerprint) == V1.__hermetic__(:fingerprint)

      messages = Map.values(Greeting.__hermetic__(:messages))
      hellos = Greeting.__hermetic__(:hello)

      shape = &Hermetic.Contract.shape("greeting", [], messages, &1)

      refute Hermetic.Contract.fingerprint(shape.(hellos)) ==
               Hermetic.Contract.fingerprint(shape.(%{hellos | server: nil}))
    end
  end

  describe "a shared secret" do
    test "both sides that hold it connect, and handlers get the assigns authenticate gave" do
      {_listener, port} = listen(secret: @secret)
      peer = dial(port, secret: @secret)
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      assert {:ok, {:you, "node-1", :paid}} = Hermetic.call(peer, :me)
    end

    test "a client with the wrong secret, or none, is refused" do
      {_listener, port} = listen(secret: @secret)
      wrong = dial(port, secret: :crypto.strong_rand_bytes(32))
      none = dial(port, [])
      refute eventually(fn -> Hermetic.Test.Peers.info(wrong).status == :up end, 15)
      refute Hermetic.Test.Peers.info(none).status == :up
    end

    test "a client never talks to a server that cannot prove it" do
      {_listener, port} =
        listen(authenticate: fn _ -> flunk("the client finished a handshake") end)

      peer = dial(port, secret: @secret)
      refute eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end, 15)
    end

    test "never crosses the wire, and a proof from one handshake is no use in another" do
      {_listener, port} = listen(secret: @secret)
      fingerprint = Greeting.__hermetic__(:fingerprint)

      # The handshake written out from the docs, independently of the
      # code: if they ever disagree, this fails.
      handshake = fn proof_for ->
        s = Wire.open(port)
        nonce = :crypto.strong_rand_bytes(32)
        hello = :erlang.term_to_binary(Wire.said(%{id: "node-1"}))
        :ok = Wire.send_term(s, {:hello, 4, "greeting", fingerprint, nonce})

        {:ok, frame} = :gen_tcp.recv(s, 0, 1_000)
        refute :binary.match(frame, @secret) != :nomatch
        {:welcome, ^fingerprint, theirs, server_nonce, server_mac} = :erlang.binary_to_term(frame)

        transcript =
          Hermetic.Canonical.encode(
            {4, "greeting", fingerprint, fingerprint, nonce, server_nonce, <<>>}
          )

        framed = [<<byte_size(transcript)::32>>, transcript]

        assert server_mac ==
                 :crypto.mac(:hmac, :sha256, @secret, ["hermetic server", 0, framed, theirs])

        proof = proof_for.([framed, hello])
        :ok = Wire.send_term(s, {:proof, proof, hello})
        {:ok, frame} = :gen_tcp.recv(s, 0, 1_000)
        {:erlang.binary_to_term(frame), proof}
      end

      honest = &:crypto.mac(:hmac, :sha256, @secret, ["hermetic client", 0, &1])
      assert {{:ready, _shape, _proof}, recorded} = handshake.(honest)
      assert {{:refused, :not_allowed}, _} = handshake.(fn _ -> recorded end)
    end
  end

  describe "the canonical encoding fingerprints and proofs hash" do
    test "is fixed bytes, so two OTP releases always agree" do
      # Written out by hand: if this changes, every fingerprint changes.
      assert Hermetic.Canonical.encode({:a, 1, "x", [], %{b: 2.0}}) ==
               <<?t, 5::32, ?a, 1::32, "a", ?i, 1::32, "1", ?b, 1::32, "x", ?l, 0::32, ?m, 1::32,
                 ?a, 1::32, "b", ?f, 2.0::float-64>>

      assert Hermetic.Canonical.encode(%{b: 1, a: 2}) == Hermetic.Canonical.encode(%{a: 2, b: 1})
      assert_raise ArgumentError, fn -> Hermetic.Canonical.encode(self()) end
    end

    test "a contract's fingerprint does not move" do
      # Pinned: a change here means peers built before and after it refuse each other.
      assert Hermetic.Test.V1.__hermetic__(:fingerprint) == "mNq45kA0IcVLWY-Y"
    end
  end

  describe "the API" do
    test "watch tells how it is now, as a message, then each change" do
      {_listener, port} = listen([])
      peer = dial(port, [])
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}
    end

    test "a peer that is not running is :disconnected, never an exit" do
      {_listener, port} = listen([])
      peer = dial(port, [])
      ref = Process.monitor(peer)
      GenServer.stop(peer)
      assert_receive {:DOWN, ^ref, _, _, _}

      assert {:error, :disconnected} = Hermetic.call(peer, :me)
      assert {:error, :disconnected} = Hermetic.cast(peer, {:shout, "hi"})
      assert {:error, :disconnected} = Hermetic.info(peer)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :down}
    end

    test "broadcast reaches every connected peer" do
      {listener, port} = listen(contract: V1, router: ServerRouter, hello: %{})
      test = self()

      for id <- ["a", "b"] do
        defmodule_router = Hermetic.Test.ClientRouter

        dial(port,
          contract: V1,
          router: defmodule_router,
          hello: %{id: id},
          assigns: %{test: test}
        )
      end

      assert eventually(fn -> length(Hermetic.peers(listener)) == 2 end)
      assert {:ok, 2} = Hermetic.broadcast(listener, {:revoke, "x.example"})
      assert_receive {:revoked, "x.example"}
      assert_receive {:revoked, "x.example"}
    end

    # Casts faster than they are handled once queued without bound on the
    # receiver, and then closed the connection at max_casts. Now the
    # receiver gives its max_casts as a window in the handshake: an honest
    # sender is told :busy at the window and nothing is lost or queued
    # past it; one that ignores the window (frames written by hand) is
    # still closed :overloaded rather than fill memory.
    test "an honest sender of casts faster than they are handled is told :busy, not queued" do
      test = self()

      {_listener, port} =
        listen(
          max_casts: 5,
          authenticate: fn hello -> {:ok, hello.id, %{tier: :free, shout_ms: 200, test: test}} end
        )

      peer = dial(port, [])
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      peer_ref = Hermetic.watch(peer)
      assert_receive {:hermetic, ^peer_ref, :up}

      results = for i <- 1..50, do: {i, Hermetic.cast(peer, {:shout, "#{i}"})}
      sent = for {i, :ok} <- results, do: "#{i}"

      assert {:error, :busy} in Enum.map(results, &elem(&1, 1))
      assert length(sent) >= 5 and length(sent) < 50
      assert Enum.all?(results, fn {_, r} -> r in [:ok, {:error, :busy}] end)

      # Every cast it was told :ok on is handled, in order, and the
      # connection stays up through it.
      for text <- sent, do: assert_receive({:shouted, ^text}, 3_000)
      refute_received {:hermetic, ^peer_ref, _}
      assert Hermetic.Test.Peers.info(peer).status == :up
    end

    test "a sender that ignores the window is closed :overloaded, not queued" do
      test = self()
      ref = make_ref()

      :telemetry.attach(
        "hardening-overloaded-#{inspect(ref)}",
        [:hermetic, :connection, :down],
        fn _event, _measurements, meta, _ -> send(test, {ref, meta.role, meta.reason}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("hardening-overloaded-#{inspect(ref)}") end)

      {_listener, port} =
        listen(
          max_casts: 5,
          authenticate: fn hello -> {:ok, hello.id, %{tier: :free, shout_ms: 200, test: test}} end
        )

      {s, {:ready, nil}} = Wire.handshake(port, contract: Greeting, hello: %{id: "flood"})

      ExUnit.CaptureLog.capture_log(fn ->
        for i <- 1..50, do: Wire.send_term(s, {:cast, i, {:shout, "#{i}"}})
        assert_receive {^ref, :server, :overloaded}, 2_000
      end)

      assert closed?(s)
    end
  end

  # Reads past heartbeats and acknowledgements until the socket closes.
  defp closed?(s) do
    case Wire.recv_term(s, 2_000) do
      {:ok, term} -> Wire.unasked?(term) and closed?(s)
      {:error, :closed} -> true
      _ -> false
    end
  end
end
