defmodule Hermetic.CastsTest do
  @moduledoc """
  L5, over real connections: a sender knows which casts were handled,
  is told it is ahead before anything is lost, and when a connection
  breaks is given back every cast not acknowledged.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.{Greeting, GreetingRouter}

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  # A server whose handler for :shout takes `ms`, and tells this test.
  defp listen(ms, opts \\ []) do
    test = self()

    {:ok, listener} =
      Hermetic.listen(
        opts ++
          [
            contract: Greeting,
            router: GreetingRouter,
            transport: :tcp,
            anyone: true,
            port: 0,
            hello: %{site: "here"},
            authenticate: fn hello ->
              {:ok, hello.id, %{tier: :paid, test: test, shout_ms: ms}}
            end
          ]
      )

    listener
  end

  defp dial(listener, opts \\ []) do
    {:ok, peer} =
      Hermetic.connect(
        opts ++
          [
            contract: Greeting,
            transport: :tcp,
            anyone: true,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            hello: %{id: "runner"},
            backoff_ms: {5_000, 5_000}
          ]
      )

    # Watched once it is up: monitor says how it is at once, and a :down
    # from before the first connection would pass for a later one.
    assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
    peer_ref = Hermetic.watch(peer)
    assert_receive {:hermetic, ^peer_ref, :up}, 2_000
    peer
  end

  # A socket that has shaken hands, to say what a real peer never would.
  defp raw(listener) do
    {:ok, s} =
      :gen_tcp.connect(~c"127.0.0.1", Hermetic.address(listener), [
        :binary,
        packet: 4,
        active: false
      ])

    print = Greeting.__hermetic__(:fingerprint)
    put(s, {:hello, 4, "greeting", print, :crypto.strong_rand_bytes(32)})
    {:welcome, _, _, _, _} = get(s)

    put(
      s,
      {:proof, nil,
       :erlang.term_to_binary({%{id: "raw"}, nil, "raw-run", Hermetic.Test.Wire.window()})}
    )

    {:ready, _, _} = get(s)
    # As a real client: it is there, and the server takes what follows.
    put(s, Hermetic.Test.Wire.here())
    s
  end

  defp put(s, term), do: :ok = :gen_tcp.send(s, :erlang.term_to_binary(term))

  defp get(s, timeout \\ 2_000) do
    case :gen_tcp.recv(s, 0, timeout) do
      {:ok, frame} -> :erlang.binary_to_term(frame)
      {:error, reason} -> {:error, reason}
    end
  end

  # The next frame that isn't a heartbeat.
  defp next(s) do
    case get(s) do
      {beat, _, _} when beat in [:ping, :pong] -> next(s)
      other -> other
    end
  end

  describe "a sender knows what was handled" do
    test "sync waits until the other side's handlers have run" do
      listener = listen(30)
      peer = dial(listener)

      for n <- 1..5, do: assert(:ok = Hermetic.cast(peer, {:shout, "#{n}"}))
      assert Hermetic.Test.Peers.info(peer).unacknowledged > 0
      assert :ok = Hermetic.sync(peer)

      # All five had been handled by the time sync said so.
      for text <- ~w(1 2 3 4 5), do: assert_received({:shouted, ^text})
      assert Hermetic.Test.Peers.info(peer).unacknowledged == 0
    end

    test "sync with nothing sent is :ok at once; to a peer that is down, :disconnected" do
      listener = listen(0)
      peer = dial(listener)
      assert :ok = Hermetic.sync(peer)

      GenServer.stop(listener)
      assert_receive {:hermetic, _, :down}, 2_000
      assert {:error, :disconnected} = Hermetic.sync(peer)
    end

    test "a cast is acknowledged without being asked: one alone, at once" do
      listener = listen(0)
      peer = dial(listener)
      assert :ok = Hermetic.cast(peer, {:shout, "one"})
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).unacknowledged == 0 end)
      assert_received {:shouted, "one"}
    end
  end

  describe "when a connection breaks" do
    test "every cast not acknowledged is handed back, oldest first, before :down; the rest were handled" do
      listener = listen(100)
      peer = dial(listener)

      sent = for n <- 1..8, do: {:shout, "#{n}"}
      for cast <- sent, do: assert(:ok = Hermetic.cast(peer, cast))

      # Two or three in, the server goes.
      assert_receive {:shouted, "2"}, 2_000
      [{"runner", server}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(server, :kill)

      assert_receive {:hermetic, _, {:unacknowledged, back}}, 2_000
      assert_receive {:hermetic, _, :down}, 2_000

      # Handed back: the end of what was sent, in order.
      assert back != []
      assert back == Enum.drop(sent, length(sent) - length(back))

      # Each one not handed back was acknowledged, so it was handled.
      for {:shout, text} <- sent -- back, do: assert_received({:shouted, ^text})

      # Nothing is resent: what was handed back and had not been handled
      # stays unhandled.
      Process.sleep(300)
      shouted = for {:shout, text} <- sent, do: text

      handled =
        Enum.filter(shouted, fn text ->
          receive do
            {:shouted, ^text} -> true
          after
            0 -> false
          end
        end)

      # (Those already taken from the mailbox above are not counted here;
      # at most one more was mid-handler when the server was killed.)
      assert length(handled) <= 1
    end

    test "a sync waiting on them is :interrupted" do
      listener = listen(200)
      peer = dial(listener)
      for n <- 1..3, do: :ok = Hermetic.cast(peer, {:shout, "#{n}"})

      waiting = Task.async(fn -> Hermetic.sync(peer, 5_000) end)
      Process.sleep(50)
      GenServer.stop(listener)
      assert {:error, :interrupted} = Task.await(waiting)
      assert_receive {:hermetic, _, {:unacknowledged, [_ | _]}}
    end

    test "a peer that stops says so too; with nothing unacknowledged, nothing is said" do
      listener = listen(200)
      peer = dial(listener)
      :ok = Hermetic.cast(peer, {:shout, "kept"})
      GenServer.stop(peer)
      assert_receive {:hermetic, _, {:unacknowledged, [{:shout, "kept"}]}}
      assert_receive {:hermetic, _, :down}

      quiet = dial(listen(0))
      :ok = Hermetic.cast(quiet, {:shout, "done"})
      :ok = Hermetic.sync(quiet)
      GenServer.stop(quiet)
      assert_receive {:hermetic, _, :down}
      refute_received {:hermetic, _, {:unacknowledged, _}}
    end

    test "the next connection starts again from one" do
      listener = listen(0)
      peer = dial(listener, backoff_ms: {10, 20})
      :ok = Hermetic.cast(peer, {:shout, "before"})
      :ok = Hermetic.sync(peer)

      [{"runner", server}] = Hermetic.Test.Listening.peers(listener)
      Process.exit(server, :kill)
      assert_receive {:hermetic, _, :down}, 2_000
      assert_receive {:hermetic, _, :up}, 2_000

      :ok = Hermetic.cast(peer, {:shout, "after"})
      assert :ok = Hermetic.sync(peer)
      assert_received {:shouted, "after"}
    end
  end

  describe "a sender is told it is ahead before anything is lost" do
    test "a whole window unhandled is :busy, nothing is sent, and it clears as the other side catches up" do
      listener = listen(150, max_casts: 3)
      peer = dial(listener)

      for n <- 1..3, do: assert(:ok = Hermetic.cast(peer, {:shout, "#{n}"}))
      assert {:error, :busy} = Hermetic.cast(peer, {:shout, "4"})
      assert {:error, :busy} = Hermetic.cast(peer, {:shout, "5"})

      # The connection is still up: nothing was closed, nothing lost.
      assert Hermetic.Test.Peers.info(peer).status == :up
      assert :ok = Hermetic.sync(peer)
      assert :ok = Hermetic.cast(peer, {:shout, "6"})
      assert :ok = Hermetic.sync(peer)

      for text <- ~w(1 2 3 6), do: assert_received({:shouted, ^text})
      refute_received {:shouted, "4"}
      refute_received {:shouted, "5"}
    end

    test "each side keeps to the other's window when it is smaller than its own" do
      # The server holds 2; the client, left at 1,000, is told at 2.
      listener = listen(150, max_casts: 2)
      peer = dial(listener)
      assert :ok = Hermetic.cast(peer, {:shout, "1"})
      assert :ok = Hermetic.cast(peer, {:shout, "2"})
      assert {:error, :busy} = Hermetic.cast(peer, {:shout, "3"})
    end
  end

  describe "what a real peer never says" do
    test "a cast out of order is a gap: the connection ends, and it is not handled" do
      listener = listen(0)
      s = raw(listener)
      put(s, {:cast, 2, {:shout, "skipped one"}})
      assert {:error, :closed} = next(s)
      refute_received {:shouted, _}
    end

    test "a cast said twice is a gap too" do
      listener = listen(0)
      s = raw(listener)
      put(s, {:cast, 1, {:shout, "once"}})
      assert {:ack, 1} = next(s)
      put(s, {:cast, 1, {:shout, "twice"}})
      assert {:error, :closed} = next(s)
      assert_received {:shouted, "once"}
      refute_received {:shouted, "twice"}
    end

    test "a heartbeat that claims a cast which never came is a gap" do
      listener = listen(0)
      s = raw(listener)
      put(s, {:ping, 1, 0})
      assert {:error, :closed} = next(s)
    end

    test "an acknowledgement of a cast never sent ends the connection" do
      listener = listen(0)
      s = raw(listener)
      put(s, {:ack, 1})
      assert {:error, :closed} = next(s)

      s = raw(listener)
      put(s, {:pong, 0, 7})
      assert {:error, :closed} = next(s)
    end

    test "a sender that ignores the window is closed at one past it, and memory holds no more" do
      listener = listen(1_000, max_casts: 5)
      s = raw(listener)
      for n <- 1..6, do: put(s, {:cast, n, {:shout, "#{n}"}})
      assert {:error, :closed} = next(s)
    end

    test "a cast the contract refuses takes its number, and is acknowledged in its turn" do
      listener = listen(0)
      s = raw(listener)
      put(s, {:cast, 1, {:shout, "fine"}})
      put(s, {:cast, 2, {:shout, String.duplicate("x", 17)}})
      put(s, {:cast, 3, {:shout, "after"}})

      acks =
        Stream.repeatedly(fn -> next(s) end)
        |> Enum.reduce_while([], fn
          {:ack, 3}, acc -> {:halt, [3 | acc]}
          {:ack, n}, acc -> {:cont, [n | acc]}
        end)

      assert hd(acks) == 3
      assert_received {:shouted, "fine"}
      assert_received {:shouted, "after"}
    end

    test "the old frames are no longer envelopes" do
      listener = listen(0)

      for frame <- [:ping, :pong, {:cast, {:shout, "unnumbered"}}] do
        s = raw(listener)
        put(s, frame)
        assert {:error, :closed} = next(s)
      end

      refute_received {:shouted, _}
    end
  end

  describe "both ways at once" do
    defmodule Both do
      use Hermetic.Contract, name: :both
      cast(:tell, [n: :integer], from: :either)
    end

    defmodule Sink do
      def tell(n, peer), do: send(peer.assigns.test, {:told, peer.assigns.side, n})
    end

    defmodule ServerSide do
      use Hermetic.Router, contract: Hermetic.CastsTest.Both, role: :server
      cast(:tell, Hermetic.CastsTest.Sink, :tell, peer: true)
    end

    defmodule ClientSide do
      use Hermetic.Router, contract: Hermetic.CastsTest.Both, role: :client
      cast(:tell, Hermetic.CastsTest.Sink, :tell, peer: true)
    end

    test "each direction is numbered and acknowledged on its own" do
      test = self()

      {:ok, listener} =
        Hermetic.listen(
          contract: Both,
          router: ServerSide,
          transport: :tcp,
          anyone: true,
          port: 0,
          authenticate: fn _ -> {:ok, "c", %{test: test, side: :server}} end
        )

      {:ok, client} =
        Hermetic.connect(
          contract: Both,
          router: ClientSide,
          transport: :tcp,
          anyone: true,
          host: "127.0.0.1",
          port: Hermetic.address(listener),
          assigns: %{test: test, side: :client}
        )

      assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
      server = Hermetic.Test.Listening.whereis(listener, "c")

      tasks =
        for {peer, range} <- [{client, 1..200}, {server, 1_001..1_150}] do
          Task.async(fn ->
            for n <- range, do: :ok = Hermetic.cast(peer, {:tell, n})
            Hermetic.sync(peer)
          end)
        end

      assert [:ok, :ok] = Task.await_many(tasks, 10_000)

      # Each side handled the other's, all of them, in order.
      messages = flush()
      assert for({:told, :server, n} <- messages, do: n) == Enum.to_list(1..200)
      assert for({:told, :client, n} <- messages, do: n) == Enum.to_list(1_001..1_150)
    end

    defp flush(acc \\ []) do
      receive do
        m -> flush([m | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
  end
end
