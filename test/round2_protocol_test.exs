defmodule Hermetic.Round2ProtocolTest do
  @moduledoc """
  Round 2 of the handshake review (at af64406): every claim in
  docs/security.md and docs/spec.md (S1-S8) tried against the code by an
  attacker who is a stranger without the secret, a fake server, someone
  in the middle of plain TCP or of TLS the client doesn't verify, a
  replayer, or a client that holds the secret.

  Tests tagged `@tag :red` fail against af64406: each is code that
  contradicts a documented claim, with the attack, impact, severity and
  a suggested fix beside it. The tests under "held up" pass: they are
  attacks that failed, kept so they stay failed.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Test.{Greeting, GreetingRouter, V1, ServerRouter, Wire}

  @secret :crypto.strong_rand_bytes(32)
  @fast [heartbeat: 100, dead_after: 2_000, backoff: {20, 100}]
  @tls Path.expand("support/tls", __DIR__)

  defp listen(opts) do
    defaults = [contract: V1, router: ServerRouter, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast, opts)},
        id: make_ref()
      )

    {listener, Hermetic.port(listener)}
  end

  defp dial(port, opts) do
    defaults = [contract: V1, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp fake_server do
    {:ok, fake} = :gen_tcp.listen(0, [:binary, packet: 4, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(fake)
    {fake, port}
  end

  # Every `Hermetic.Codec.decode/1` that returns, in any process started
  # from here on (the listener's server peers, a client's connector), is
  # sent to this test as `{:decoded, pid, term}`.
  defp watch_decodes do
    test = self()

    tracer =
      spawn(fn ->
        relay = fn relay ->
          receive do
            {:trace, pid, :return_from, {Hermetic.Codec, :decode, 1}, {:ok, term}} ->
              send(test, {:decoded, pid, term})

            _ ->
              :ok
          end

          relay.(relay)
        end

        relay.(relay)
      end)

    Code.ensure_loaded!(Hermetic.Codec)

    1 =
      :erlang.trace_pattern({Hermetic.Codec, :decode, 1}, [{:_, [], [{:return_trace}]}], [:local])

    :erlang.trace(:new_processes, true, [:call, {:tracer, tracer}])

    on_exit(fn ->
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({Hermetic.Codec, :decode, 1}, false, [:local])
      Process.exit(tracer, :kill)
    end)
  end

  defp decoded(acc \\ []) do
    receive do
      {:decoded, _pid, term} -> decoded([term | acc])
    after
      300 -> acc
    end
  end

  defp bytes_in_memory(term), do: :erts_debug.flat_size(term) * :erlang.system_info(:wordsize)

  # 64 KB of `[]`: one byte each on the wire, a two-word cons cell each
  # once decoded, so 16 times larger in memory than on the wire. The most
  # a frame of `max_hello` can grow by under binary_to_term.
  defp junk(n \\ 65_400), do: List.duplicate([], n)

  # ------------------------------------------------------------------
  # RED 1 and 2: a stranger's bytes are decoded before anything is proven.
  # ------------------------------------------------------------------

  describe "decoded before proof" do
    @tag :red
    test "a server decodes a stranger's first frame, whole, before anything is proven" do
      # BUG (claim vs. code). docs/spec.md S2: "nothing from an unproven
      # peer decoded at all"; S3: a stranger "can't make either side
      # decode anything". docs/security.md, "Make a peer do work before it
      # has proven anything", says only hellos travel as bytes checked
      # before decoding, and that frames are capped at max_hello.
      #
      # Attack: a stranger who knows nothing (no secret, not even the
      # contract's name) connects and sends one frame of max_hello bytes
      # that is a list of 65,400 `[]`. `welcome/1` runs
      # `Codec.decode(frame)` (binary_to_term) on it before looking at
      # it. The same holds for the second frame: `{:proof, mac, theirs}`
      # is decoded whole before the proof is checked, and `mac` may be any
      # term, so a stranger with the contract's name gets a second one.
      #
      # Impact: each frame of 64 KB becomes ~1 MB on the server peer's
      # heap (16x), from someone who proved nothing; times max_peers
      # (1,000) connections, ~1 GB at once, and the CPU to build it. It is
      # transient (the peer refuses and exits), so severity LOW; the
      # finding is that the max_hello cap is not the bound the docs say it
      # is, and S2/S3 are not true as written.
      #
      # Fix: don't binary_to_term the handshake frames. They have fixed
      # shapes, so match them as bytes, e.g. the proof as
      # `<<131, 104, 3, 119, 5, "proof", 109, 32::32, mac::binary-32,
      # 109, len::32, theirs::binary-size(len)>>`, the hello likewise
      # (name, print and nonce are binaries of bounded size), and refuse
      # anything else unread. Or say in S2/S3 that the envelope (at most
      # max_hello, up to 16x that in memory) is decoded.
      {_listener, port} = listen(secret: @secret)
      watch_decodes()

      frame = :erlang.term_to_binary(junk())
      assert byte_size(frame) <= 65_536

      s = Wire.open(port)
      :ok = :gen_tcp.send(s, frame)
      assert {:ok, {:refused, _}} = Wire.recv_term(s)

      blown_up = for term <- decoded(), is_list(term), do: bytes_in_memory(term)

      assert blown_up == [],
             "the server decoded a stranger's #{byte_size(frame)}-byte frame into " <>
               "#{inspect(blown_up)} bytes before anything was proven"
    end

    @tag :red
    test "a client decodes a fake server's whole welcome before the server has proven itself" do
      # BUG (claim vs. code), the client's side of the one above. S3: a
      # server that can't prove the secret "can't make either side decode
      # anything". (Peer's moduledoc concedes the welcome's envelope is
      # decoded; spec.md and security.md don't.)
      #
      # Attack: a fake server, holding no secret, answers the client's
      # hello with a welcome whose `mac` is 65,000 `[]`. The client's
      # connector decodes the whole frame before it checks the proof, so
      # it holds ~1 MB built from the fake server's bytes, every time it
      # reconnects.
      #
      # Impact: 16x of max_hello per dial from someone unproven. A client
      # dials one server at a time with backoff, so severity LOW.
      #
      # Fix: as above; match the welcome as bytes
      # (`{:welcome, print <= 64, hello, nonce::32, mac::32}`) and check
      # the proof over `hello` before decoding anything.
      {fake, port} = fake_server()
      watch_decodes()
      _client = dial(port, secret: @secret)

      {:ok, s} = :gen_tcp.accept(fake, 2_000)
      {:ok, {:hello, 2, _name, print, _nonce}} = Wire.recv_term(s)

      welcome =
        {:welcome, print, :erlang.term_to_binary(%{}), :crypto.strong_rand_bytes(32),
         junk(65_000)}

      frame = :erlang.term_to_binary(welcome)
      assert byte_size(frame) <= 65_536
      :ok = :gen_tcp.send(s, frame)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 2_000)

      blown_up =
        for {:welcome, _, _, _, mac} <- decoded(), is_list(mac), do: bytes_in_memory(mac)

      assert blown_up == [],
             "the client decoded an unproven server's #{byte_size(frame)}-byte welcome, " <>
               "#{inspect(blown_up)} bytes of it its junk proof"
    end
  end

  # ------------------------------------------------------------------
  # Held up, or conceded by the docs. These pass.
  # ------------------------------------------------------------------

  describe "held up" do
    test "reflection: the server's own proof, sent back as the client's, is refused" do
      # The labels ("hermetic server\\0", "hermetic client\\0", "hermetic
      # ready\\0", then a 32-bit length of the transcript) keep the three
      # proofs apart, though all three cover the same transcript.
      {_listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("greeting", Wire.print(Greeting)))
      {:ok, {:welcome, _print, server_hello, _nonce, server_mac}} = Wire.recv_term(s)

      # The server's proof over its own hello, as is; and over the bytes a
      # client would send, which it never made a proof of.
      :ok = Wire.send_term(s, {:proof, server_mac, server_hello})
      assert {:ok, {:refused, :not_allowed}} = Wire.recv_term(s)
    end

    test "a stranger learns the server's hello, its fingerprint, and whether a contract name is right" do
      # Conceded in effect, not in words: the server proves itself first,
      # so its welcome (its fingerprint, its hello, and a proof anyone can
      # test secret guesses against) goes to anyone who names the
      # contract, and a wrong name is told `:wrong_contract`. security.md
      # says the client's hello is kept from a fake server; it says
      # nothing of the server's. Worth a line in "What it doesn't do".
      {_listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          secret: @secret,
          hello: %{site: "secret-site"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("guess", "x"))
      assert {:ok, {:refused, :wrong_contract}} = Wire.recv_term(s)

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("greeting", "x"))
      assert {:ok, {:welcome, print, hello, _nonce, _mac}} = Wire.recv_term(s)
      assert print == Wire.print(Greeting)
      assert :erlang.binary_to_term(hello) == %{site: "secret-site"}
    end
  end

  # ------------------------------------------------------------------
  # RED 3: TLS 1.2 crashes the handshake on both sides.
  # ------------------------------------------------------------------

  describe "over TLS 1.2" do
    @tag :red
    test "a stranger's hello crashes the server peer instead of being answered" do
      # BUG. `Transport.binding/1` matches `{:ok, [material]}` from
      # `:ssl.export_key_materials/4`. On a TLS 1.2 session OTP's ssl
      # (11.7.3) gives `{:ok, material}`, a bare binary, so the match
      # raises. Neither Hermetic nor the docs say TLS 1.3 only: both sides
      # default to offering 1.3 and 1.2, and `socket:` may narrow it.
      #
      # Attack: a stranger with no secret offers only TLS 1.2 and sends a
      # hello naming the contract. The server peer raises a MatchError in
      # `welcome/1` (via `transcript/6`) and dies with an error-level
      # crash report: one per connection, as fast as the stranger can
      # connect. The listener survives (peers are :temporary), so S4
      # holds, but this is a stranger making Hermetic raise, not refuse.
      # A client configured for TLS 1.2 (or talking to a server that is)
      # never connects: the server peer dies before it answers, and the
      # client's connector computes its binding with the same match, so
      # it would raise too. It retries forever.
      #
      # Impact: unbounded error-level crash reports from a stranger; TLS
      # 1.2 peers can't interoperate at all. Severity LOW (log flood,
      # availability for 1.2-only deployments).
      #
      # Fix: don't just accept `{:ok, material}`. OTP's ssl has no
      # extended master secret (RFC 7627; there is no
      # `extended_master_secret` anywhere in ssl-11.7.3), so a TLS 1.2
      # exporter is PRF(master_secret, client_random <> server_random),
      # not tied to the certificates or the handshake; with a client
      # that doesn't verify certificates and RSA or bad-group DHE key
      # exchange, triple-handshake style attacks make two sessions share
      # it, and the relay protection docs/security.md promises "over TLS"
      # would fail. Pin `versions: [:"tlsv1.3"]` in `Transport` for both
      # sides (or check `:ssl.connection_information(s, [:protocol])`
      # after the TLS handshake and refuse anything else with a reason),
      # and say "TLS 1.3" in the docs.
      server_tls = [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

      {_listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          transport: :ssl,
          socket: server_tls,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      log =
        capture_log(fn ->
          {:ok, s} =
            :ssl.connect(~c"127.0.0.1", port, [
              :binary,
              packet: 4,
              active: false,
              verify: :verify_none,
              versions: [:"tlsv1.2"]
            ])

          hello = Wire.hello("greeting", Wire.print(Greeting))
          :ok = :ssl.send(s, :erlang.term_to_binary(hello))
          answer = :ssl.recv(s, 0, 2_000)
          send(self(), {:answer, answer})
          Process.sleep(200)
        end)

      assert_received {:answer, answer}

      refute log =~ "MatchError",
             "a stranger's TLS 1.2 hello made the server peer raise:\n" <>
               String.slice(log, 0, 600)

      assert {:ok, frame} = answer, "the server closed instead of answering: #{inspect(answer)}"
      assert {:welcome, _, _, _, _} = :erlang.binary_to_term(frame)
    end

    @tag :red
    test "a client that offers only TLS 1.2 never connects" do
      # The same bug, from a legitimate client: see the test above.
      server_tls = [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

      {_listener, port} =
        listen(
          contract: Greeting,
          router: GreetingRouter,
          transport: :ssl,
          socket: server_tls,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      capture_log(fn ->
        client =
          dial(port,
            contract: Greeting,
            transport: :ssl,
            socket: [verify: :verify_none, versions: [:"tlsv1.2"]],
            secret: @secret,
            hello: %{id: "node-1"}
          )

        send(self(), {:up, eventually(fn -> Hermetic.info(client).status == :up end, 50)})
      end)

      assert_received {:up, true}
    end
  end
end
