defmodule Hermetic.Round2ProtocolTest do
  @moduledoc """
  Round 2 of the handshake review (at af64406): every claim in
  docs/security.md and docs/spec.md (S1-S8) tried against the code by an
  attacker who is a stranger without the secret, a fake server, someone
  in the middle of plain TCP or of TLS the client doesn't verify, a
  replayer, or a client that holds the secret.

  The tests under "decoded before proof" and "over TLS 1.2" were red
  against af64406, each code that contradicted a documented claim; they
  now hold the fix. The tests under "held up" are attacks that failed,
  kept so they stay failed.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Hermetic.Test.{Greeter, ServerHandler, Wire}

  @secret :crypto.strong_rand_bytes(32)
  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @tls Path.expand("support/tls", __DIR__)

  defp listen(opts) do
    defaults = [protocol: "demo", handler: ServerHandler, transport: :tcp, anyone: true, port: 0]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [protocol: "demo", transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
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
    # Were red: fixed by reading the handshake frames as bytes
    # (Hermetic.Frame) until the other side has proven itself.
    test "a server decodes a stranger's first frame, whole, before anything is proven" do
      # BUG (claim vs. code). docs/spec.md S2: "nothing from an unproven
      # peer decoded at all"; S3: a stranger "can't make either side
      # decode anything". docs/security.md, "Make a peer do work before it
      # has proven anything", says only hellos travel as bytes checked
      # before decoding, and that frames are capped at max_hello.
      #
      # Attack: a stranger who knows nothing (no secret, not even the
      # protocol's name) connects and sends one frame of max_hello bytes
      # that is a list of 65,400 `[]`. `welcome/1` runs
      # `Codec.decode(frame)` (binary_to_term) on it before looking at
      # it. The same holds for the second frame: `{:proof, mac, theirs}`
      # is decoded whole before the proof is checked, and `mac` may be any
      # term, so a stranger with the protocol's name gets a second one.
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
      {:ok, {:hello, <<5::32>>, _name, versions, <<1_048_576::32>>, _nonce}} = Wire.recv_term(s)

      welcome =
        {:welcome, 5, <<5::32>>, 1, versions, <<1_048_576::32>>, :erlang.term_to_binary(%{}),
         :crypto.strong_rand_bytes(32), junk(65_000)}

      frame = :erlang.term_to_binary(welcome)
      assert byte_size(frame) <= 65_536
      :ok = :gen_tcp.send(s, frame)
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 2_000)

      blown_up =
        for {:welcome, 5, <<5::32>>, _, _, <<1_048_576::32>>, _, _, mac} <- decoded(),
            is_list(mac),
            do: bytes_in_memory(mac)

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
          protocol: "greeting",
          handler: Greeter,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("greeting"))

      {:ok,
       {:welcome, 5, <<5::32>>, 1, _versions, <<1_048_576::32>>, server_hello, _nonce, server_mac}} =
        Wire.recv_term(s)

      # The server's proof over its own hello, as is; and over the bytes a
      # client would send, which it never made a proof of.
      :ok = Wire.send_term(s, {:proof, server_mac, server_hello})
      assert {:ok, {:refused, :not_allowed}} = Wire.recv_term(s)
    end

    test "a stranger learns the server's hello, its versions, and whether a protocol name is right" do
      # Conceded in effect, not in words: the server proves itself first,
      # so its welcome (its versions, its hello, and a proof anyone can
      # test secret guesses against) goes to anyone who names the
      # protocol, and a wrong name is told `:wrong_protocol`. security.md
      # says the client's hello is kept from a fake server; it says
      # nothing of the server's. Worth a line in "What it doesn't do".
      {_listener, port} =
        listen(
          protocol: "greeting",
          versions: [1, 3],
          handler: Greeter,
          secret: @secret,
          hello: %{site: "secret-site"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("guess"))
      assert {:ok, {:refused, :wrong_protocol}} = Wire.recv_term(s)

      s = Wire.open(port)
      :ok = Wire.send_term(s, Wire.hello("greeting"))

      assert {:ok, {:welcome, 5, <<5::32>>, 1, versions, <<1_048_576::32>>, hello, _nonce, _mac}} =
               Wire.recv_term(s)

      assert Wire.unpack(versions) == [1, 3]
      assert :erlang.binary_to_term(hello) == %{site: "secret-site"}
    end
  end

  # ------------------------------------------------------------------
  # RED 3: TLS 1.2 crashes the handshake on both sides.
  # ------------------------------------------------------------------

  describe "over TLS 1.2" do
    # Was red: `Transport.binding/1` matched `{:ok, [material]}`, and on a
    # TLS 1.2 session OTP gives a bare binary, so a stranger offering 1.2
    # made the server peer raise. Accepting the bare binary would not do:
    # OTP's ssl has no extended master secret, so a TLS 1.2 exporter is
    # not tied to the handshake, and the relay protection would fail.
    # Fixed by speaking TLS 1.3 only, on both sides.
    test "a stranger offering only TLS 1.2 is turned away by TLS, and nothing raises" do
      server_tls = [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

      {_listener, port} =
        listen(
          protocol: "greeting",
          handler: Greeter,
          transport: :tls,
          socket: server_tls,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn h -> {:ok, h.id, %{tier: :free}} end
        )

      log =
        capture_log(fn ->
          result =
            :ssl.connect(~c"127.0.0.1", port, [
              :binary,
              packet: 4,
              active: false,
              verify: :verify_none,
              versions: [:"tlsv1.2"]
            ])

          send(self(), {:result, result})
          Process.sleep(200)
        end)

      assert_received {:result, {:error, {:tls_alert, {:protocol_version, _}}}}
      refute log =~ "MatchError"
    end

    test "a client asking for TLS 1.2 is refused at start, with a reason" do
      assert_raise ArgumentError, ~r/TLS 1.3 only/, fn ->
        Hermetic.Transport.private!(
          :tls,
          "example.com",
          [socket: [verify: :verify_none, versions: [:"tlsv1.2"]]],
          :client
        )
      end

      assert :ok =
               Hermetic.Transport.private!(
                 :tls,
                 "example.com",
                 [secret: String.duplicate("s", 32), socket: [versions: [:"tlsv1.3"]]],
                 :client
               )
    end
  end
end
