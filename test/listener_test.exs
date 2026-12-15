defmodule Hermetic.ListenerTest do
  @moduledoc """
  What a listener promises while strangers do what they like to it: it
  keeps accepting. Over TLS too, where accepting means a handshake that a
  stranger can start and never finish.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.{Greeting, GreetingRouter}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @tls Path.expand("support/tls", __DIR__)

  defp server_tls, do: [certfile: ~c"#{@tls}/cert.pem", keyfile: ~c"#{@tls}/key.pem"]

  defp client_tls,
    do: [verify: :verify_peer, cacertfile: ~c"#{@tls}/ca.pem"]

  defp listen(opts) do
    defaults = [
      contract: Greeting,
      router: GreetingRouter,
      transport: :tcp,
      anyone: true,
      port: 0,
      hello: %{site: "here"},
      authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
    ]

    listener =
      start_supervised!({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
        id: make_ref()
      )

    {listener, Hermetic.address(listener)}
  end

  defp dial(port, opts) do
    defaults = [
      contract: Greeting,
      transport: :tcp,
      anyone: true,
      host: "localhost",
      port: port,
      hello: %{id: "honest"}
    ]

    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp served?(port, opts) do
    peer = dial(port, opts)

    eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end) and
      Hermetic.call(peer, :me) == {:ok, {:you, "honest", :paid}}
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  describe "over TLS" do
    test "a client that checks the certificate is served" do
      {_listener, port} = listen(transport: :tls, socket: server_tls())
      assert served?(port, transport: :tls, socket: client_tls())
    end

    test "a client that does not trust the certificate is not" do
      {_listener, port} = listen(transport: :tls, socket: server_tls())
      peer = dial(port, transport: :tls, socket: [verify: :verify_peer, cacerts: []])
      Process.sleep(300)
      assert Hermetic.Test.Peers.info(peer).status == :down
    end

    test "a port scan (connect, then close) does not stop it accepting" do
      {listener, port} = listen(transport: :tls, socket: server_tls())

      for _ <- 1..5 do
        {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary])
        :gen_tcp.close(s)
      end

      Process.sleep(100)
      assert Process.alive?(listener)
      assert served?(port, transport: :tls, socket: client_tls())
    end

    test "connections that never start TLS do not hold up anyone else" do
      {_listener, port} = listen(transport: :tls, socket: server_tls())

      idle =
        for _ <- 1..20 do
          {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary])
          s
        end

      assert served?(port, transport: :tls, socket: client_tls())
      Enum.each(idle, &:gen_tcp.close/1)
    end

    test "a connection that never starts TLS is closed after the hello timeout" do
      {_listener, port} = listen(transport: :tls, socket: server_tls())
      {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      assert {:error, :closed} = :gen_tcp.recv(s, 0, 7_000)
    end
  end

  describe "a burst" do
    test "a hundred clients at once are all served" do
      {listener, port} = listen([])
      test = self()

      results =
        1..100
        |> Task.async_stream(
          fn i ->
            {s, ready} =
              Hermetic.Test.Wire.handshake(port, contract: Greeting, hello: %{id: "c#{i}"})

            # Keep it open once this task is done.
            :ok = :gen_tcp.controlling_process(s, test)
            {s, ready}
          end,
          max_concurrency: 100,
          timeout: 10_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, fn {_s, answer} -> answer == {:ready, nil} end)
      # Each is the listener's once its :here is read.
      assert length(Hermetic.Test.Listening.peers(listener, 100)) == 100
      Enum.each(results, fn {s, _} -> :gen_tcp.close(s) end)
    end
  end
end
