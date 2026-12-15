defmodule Hermetic.SecurityTest do
  @moduledoc """
  Attacks from a security review, each tried for real against a live
  listener or client, each failing. Every one of them worked before the
  handshake was changed (see docs/security.md for what is and isn't
  promised).
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Codec
  alias Hermetic.Test.{Greeting, GreetingRouter, V1, V2, ServerRouter, Wire}

  @secret "correct horse battery staple 42!"
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @tcp [:binary, packet: 4, active: false]
  @tls Path.expand("support/tls", __DIR__)

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp listen(opts) do
    defaults = [contract: V1, router: ServerRouter, transport: :tcp, anyone: true, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [contract: V1, transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp server_peers(listener) do
    sup = Hermetic.Test.Listening.peer_sup(listener)
    for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), do: pid
  end

  defp fake_server do
    {:ok, fake} = :gen_tcp.listen(0, [{:reuseaddr, true} | @tcp])
    {:ok, port} = :inet.port(fake)
    {fake, port}
  end

  defmodule Sink do
    @moduledoc false
    # Every log event, as a structured log shipper would see it.
    def log(event, %{config: %{test: pid}}), do: send(pid, {:log_event, event})
  end

  defp collect_events(acc) do
    receive do
      {:log_event, e} -> collect_events([e | acc])
    after
      0 -> acc
    end
  end

  describe "a proof of the wrong size (F1)" do
    test "is refused, not raised on, and the secret reaches no log" do
      {_listener, port} = listen(secret: @secret)
      :ok = :logger.add_handler(:security_sink, Sink, %{level: :all, config: %{test: self()}})
      on_exit(fn -> :logger.remove_handler(:security_sink) end)

      capture_log(fn ->
        assert {_, {:refused, :not_allowed}} =
                 Wire.handshake(port, contract: V1, proof: <<1, 2, 3>>)

        Process.sleep(200)
      end)

      seen = Enum.map_join(collect_events([]), "\n", &inspect(&1, limit: :infinity))
      refute seen =~ @secret
    end

    test "from a fake server is refused by the client, which carries on" do
      {fake, port} = fake_server()
      client = dial(port, secret: @secret)
      {:ok, s} = :gen_tcp.accept(fake, 2_000)
      {:ok, {:hello, 4, _, print, _}} = Wire.recv_term(s)

      welcome =
        {:welcome, print, :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32), <<1>>}

      :ok = Wire.send_term(s, welcome)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000)
      assert Process.alive?(client)
    end

    test "never shows the secret in a peer's status or crash report" do
      {_listener, port} = listen(secret: @secret)
      client = dial(port, secret: @secret)
      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
      refute inspect(:sys.get_status(client), limit: :infinity) =~ @secret
    end
  end

  describe "an expensive hello from a stranger (F3, F4)" do
    test "with a secret, is never decoded: refused at once" do
      {_listener, port} = listen(secret: @secret)
      big = :binary.decode_unsigned(:crypto.strong_rand_bytes(50_000))
      started = System.monotonic_time(:millisecond)
      assert {_, {:refused, :not_allowed}} = Wire.handshake(port, contract: V1, hello: %{n: big})
      assert System.monotonic_time(:millisecond) - started < 500
    end

    test "without one, a big integer is refused at once: integers are 64 bits unless said" do
      {_listener, port} = listen([])
      big = :binary.decode_unsigned(:crypto.strong_rand_bytes(50_000))
      started = System.monotonic_time(:millisecond)

      assert {_, {:refused, :bad_hello}} =
               Wire.handshake(port, contract: V1, hello: %{id: "x", region: big})

      assert System.monotonic_time(:millisecond) - started < 500
      refute Codec.valid?({:integer, []}, Bitwise.bsl(1, 63))
      assert Codec.valid?({:integer, []}, Bitwise.bsl(1, 63) - 1)
      assert Codec.valid?({:integer, max: Bitwise.bsl(1, 80)}, Bitwise.bsl(1, 70))
    end

    test "can't be bigger than max_hello, so it can't be held in memory" do
      {listener, port} = listen(secret: @secret)
      their = List.duplicate([], 130_000) |> List.duplicate(7)
      assert byte_size(:erlang.term_to_binary(their)) > 65_536

      # The server closes as soon as it reads the length, so the write may
      # be cut short, and the close may come as a reset.
      s = Wire.open(port)
      _ = Wire.send_term(s, {:hello, 4, "demo", their, :crypto.strong_rand_bytes(32)})
      assert {:error, reason} = :gen_tcp.recv(s, 0, 2_000)
      assert reason in [:closed, :econnreset]
      assert eventually(fn -> server_peers(listener) == [] end)
    end
  end

  describe "a fake server (F5, F6, F7)" do
    test "learns nothing of the client's hello, and is never sent it" do
      {fake, port} = fake_server()

      _client =
        dial(port,
          contract: Greeting,
          secret: @secret,
          hello: %{id: "relay-sjc-7", region: "sjc"}
        )

      {:ok, s} = :gen_tcp.accept(fake, 2_000)
      {:ok, frame} = :gen_tcp.recv(s, 0, 2_000)
      refute frame =~ "relay-sjc-7"
      assert {:hello, 4, "greeting", print, _nonce} = :erlang.binary_to_term(frame)

      welcome =
        {:welcome, print, :erlang.term_to_binary(%{site: "x"}), :crypto.strong_rand_bytes(32),
         :crypto.strong_rand_bytes(32)}

      :ok = Wire.send_term(s, welcome)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 1_000)
    end

    test "that relays to the real server can't swap the client's fingerprint" do
      # Swapping it would make the server think the client's contract
      # differs, and the two sides speak less than they share.
      {_listener, real} = listen(contract: V1, secret: @secret)
      {fake, port} = fake_server()
      client = dial(port, contract: V1, secret: @secret)

      {:ok, c} = :gen_tcp.accept(fake, 2_000)
      up = Wire.open(real)
      {:ok, {:hello, 4, name, _print, nonce}} = Wire.recv_term(c)
      :ok = Wire.send_term(up, {:hello, 4, name, Wire.print(V2), nonce})

      # The real server's welcome, passed on: its proof covers the
      # fingerprint it saw, which isn't the one the client sent.
      {:ok, welcome} = :gen_tcp.recv(up, 0, 2_000)
      :ok = :gen_tcp.send(c, welcome)
      assert {:error, :closed} = :gen_tcp.recv(c, 0, 1_000)
      refute Hermetic.Test.Peers.info(client).status == :up
    end

    test "over TLS, one in the middle can't use a handshake it relays" do
      # The client doesn't check certificates, so the one in the middle
      # can end its TLS. What it can't do is carry the client's proofs
      # into its own TLS session with the real server.
      server_tls = [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

      {_listener, real} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          transport: :tls,
          socket: server_tls,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :paid}} end
        )

      {:ok, fake} =
        :ssl.listen(0, [:binary, packet: 4, active: false, reuseaddr: true] ++ server_tls)

      {:ok, {_, port}} = :ssl.sockname(fake)
      test = self()

      spawn_link(fn ->
        {:ok, c} = :ssl.transport_accept(fake, 5_000)
        {:ok, c} = :ssl.handshake(c, 5_000)

        {:ok, up} =
          :ssl.connect(~c"127.0.0.1", real, [
            :binary,
            packet: 4,
            active: false,
            verify: :verify_none
          ])

        relay = fn from, to ->
          case :ssl.recv(from, 0, 2_000) do
            {:ok, f} -> :ssl.send(to, f) && {:ok, :erlang.binary_to_term(f)}
            error -> error
          end
        end

        hello = relay.(c, up)
        welcome = relay.(up, c)
        proof = relay.(c, up)
        send(test, {:relayed, hello, welcome, proof})
      end)

      client =
        dial(port,
          contract: Greeting,
          transport: :tls,
          host: "127.0.0.1",
          socket: [verify: :verify_none],
          secret: @secret,
          hello: %{id: "node-1"}
        )

      assert_receive {:relayed, {:ok, {:hello, 4, _, _, _}}, {:ok, {:welcome, _, _, _, _}},
                      proof},
                     3_000

      # The client found the server's proof didn't hold for its own TLS
      # session, and closed without sending its hello or a proof.
      assert {:error, _} = proof
      refute Hermetic.Test.Peers.info(client).status == :up
    end
  end

  describe "a weak secret (F8)" do
    test "is refused: a secret is at least 32 random bytes" do
      assert_raise ArgumentError, ~r/at least 32/, fn ->
        Hermetic.Peer.init(
          contract: V1,
          transport: :tcp,
          anyone: true,
          host: "x",
          port: 1,
          secret: "passwordpassword"
        )
      end
    end
  end
end
