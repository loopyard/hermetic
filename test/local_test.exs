defmodule Hermetic.LocalTest do
  @moduledoc """
  Two programs on one machine talking over a Unix socket (`transport:
  :local`). The socket lives in a folder only its owner can open, so it
  goes unencrypted. A path is held by one listener at a time, however it
  is spelled; a listener removes only its own socket file, never a file
  that isn't a socket and never a newer listener's; a busy listener is
  never taken for a stale one; and a client never dials into a folder
  others can write to.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Hermetic.Test.Helpers

  alias Hermetic.Test.{Greeter, Listening}
  alias Hermetic.Transport

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @secret :crypto.strong_rand_bytes(32)

  # Listener options; the caller's win.
  defp server(opts) do
    Keyword.merge(
      [
        transport: :local,
        protocol: "greeting",
        handler: Greeter,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      ] ++ @fast_listener,
      opts
    )
  end

  # Client options; the caller's win.
  defp client(opts) do
    Keyword.merge(
      [transport: :local, protocol: "greeting", hello: %{id: "runner"}] ++ @fast,
      opts
    )
  end

  defp listen(opts), do: start_supervised({Hermetic.Listener, server(opts)}, id: make_ref())

  defp dial(opts), do: start_supervised!({Hermetic.Peer, client(opts)}, id: make_ref())

  defp reachable?(path) do
    case :gen_tcp.connect({:local, path}, 0, [], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)
        true

      _ ->
        false
    end
  end

  # Runs `fun` `n` times; gives how many runs returned something other
  # than :ok, and the first few of those.
  defp trials(n, fun) do
    bad = for i <- 1..n, (r = fun.(i)) != :ok, do: r
    {length(bad), Enum.take(bad, 3)}
  end

  # Connects that nobody accepts, to fill a listener's backlog.
  defp fill_backlog(path) do
    for _ <- 1..8 do
      case :gen_tcp.connect({:local, path}, 0, [], 200) do
        {:ok, s} -> s
        _ -> nil
      end
    end
  end

  describe "a Unix socket" do
    test "carries calls between two programs on one machine" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, listener} = listen(transport: :local, path: path)
      assert Hermetic.address(listener) == path

      peer = dial(transport: :local, path: path)
      assert eventually(fn -> up?(peer) end, 2_000)
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)
    end

    test "is only its owner's, and goes when its listener does" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, listener} = listen(transport: :local, path: path)
      assert {:ok, %{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o077) == 0

      GenServer.stop(listener)
      refute File.exists?(path)
    end

    test "isn't opened in a folder anyone else can open" do
      dir = private_dir()
      File.chmod!(dir, 0o755)

      assert {:error, {{:not_private, ^dir, _}, _}} =
               listen(transport: :local, path: Path.join(dir, "hermetic.sock"))
    end

    test "ifaddr: in socket: can't move a :local listener out of its private folder" do
      base = private_dir()
      private = Path.join(base, "private")
      open = Path.join(base, "open")
      File.mkdir_p!(private)
      File.mkdir_p!(open)
      File.chmod!(private, 0o700)
      File.chmod!(open, 0o777)
      Process.flag(:trap_exit, true)

      result =
        Hermetic.listen(
          server(
            transport: :local,
            path: Path.join(private, "s"),
            socket: [ifaddr: {:local, Path.join(open, "s")}]
          )
        )

      case result do
        {:ok, listener} ->
          path = Hermetic.address(listener)
          GenServer.stop(listener)
          assert Path.dirname(path) == private

        {:error, _} ->
          :ok
      end

      # Nothing listens in the open folder.
      assert {:error, _} =
               :gen_tcp.connect({:local, Path.join(open, "s")}, 0, [active: false], 200)
    end

    test "left behind by a listener that is gone is replaced; one in use is not" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, stale} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}])
      :gen_tcp.close(stale)
      assert File.exists?(path)

      {:ok, _listener} = listen(transport: :local, path: path)
      assert {:error, {{:in_use, ^path}, _}} = listen(transport: :local, path: path)
    end

    test "still proves a secret when there is one" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, _} = listen(transport: :local, path: path, secret: @secret)
      right = dial(transport: :local, path: path, secret: @secret)
      wrong = dial(transport: :local, path: path, secret: :crypto.strong_rand_bytes(32))
      assert eventually(fn -> up?(right) end, 2_000)
      refute up?(wrong)
    end
  end

  describe "a :local client" do
    test "never dials a socket in a folder others can write to" do
      dir = private_dir()
      File.chmod!(dir, 0o777)
      path = Path.join(dir, "app.sock")

      # Someone else's listener, where the client was told to dial.
      {:ok, ls} =
        :gen_tcp.listen(0, [:binary, packet: 4, active: false, ifaddr: {:local, path}])

      c = dial(transport: :local, path: path)
      assert {:error, :timeout} = :gen_tcp.accept(ls, 1_000)
      assert Hermetic.Test.Peers.info(c).status == :down
      :gen_tcp.close(ls)
    end
  end

  describe "the socket file" do
    test "a regular file at the path is not deleted" do
      path = Path.join(private_dir(), "notes.txt")
      File.write!(path, "precious")

      result = Listening.start(server(transport: :local, path: path))

      case result do
        {:ok, pid} -> GenServer.stop(pid)
        _ -> :ok
      end

      assert File.read(path) == {:ok, "precious"},
             "starting a listener (#{inspect(result)}) deleted the regular file at #{path}"
    end

    test "a socket file swapped for a regular file: the next listener refuses it, never removes it" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")
      {:ok, l} = Transport.listen(:local, 0, path: path)
      File.rm!(path)
      File.write!(path, "precious")

      assert {:error, {:not_a_socket, _}} = Transport.listen(:local, 0, path: path)
      Transport.unlisten(l)
      assert File.read!(path) == "precious"
    end

    # The path is taken over (here by hand, as a stale-file clear would).
    test "a listener that stops removes only its own socket file" do
      dir = private_dir()
      path = Path.join(dir, "mine.sock")
      base = server(transport: :local, path: path)
      {:ok, first} = Listening.start(base)
      File.rm!(path)
      {:ok, second} = Listening.start(base)
      GenServer.stop(first)

      reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
      GenServer.stop(second)
      assert reachable, "the first listener's terminate removed the second's socket file"
    end

    # On a filesystem that reuses inode numbers soon (tmpfs, ext4), the new
    # file can get the old one's inode; this is here to catch that where
    # it can.
    test "a folder replaced under a listener: its stop leaves its successor's file" do
      dir = private_dir()
      path = Path.join(dir, "r.sock")
      {:ok, first} = Listening.start(server(transport: :local, path: path))
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      {:ok, second} = Listening.start(server(transport: :local, path: path))
      GenServer.stop(first)
      reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
      GenServer.stop(second)
      assert reachable
    end

    test "a folder renamed while listening: the path under its new name is still held" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")
      {:ok, first} = Listening.start(server(transport: :local, path: path))
      moved = dir <> "-moved"
      File.rename!(dir, moved)
      on_exit(fn -> File.rm_rf(moved) end)

      assert {:error, {:in_use, _}} =
               Listening.start(server(transport: :local, path: Path.join(moved, "s.sock")))

      assert reachable?(Path.join(moved, "s.sock"))
      GenServer.stop(first)
    end

    # Registry.keys/2 reads the claims this process holds; nothing public
    # lists them.
    test "a folder that doesn't exist yet: refused, nothing held; once made, the path is free" do
      dir =
        Path.join(System.tmp_dir!(), "hermetic-later-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "s.sock")

      assert {:error, {:enoent, _}} = Transport.listen(:local, 0, path: path)
      assert Registry.keys(Hermetic.Local, self()) == []

      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      assert {:ok, t} = Transport.listen(:local, 0, path: path)
      assert reachable?(path)
      Transport.unlisten(t)
      refute File.exists?(path)
    end

    # Registry.keys/2 reads the claims this process holds; nothing public
    # lists them.
    test "two listeners in one process: stopping one leaves the other's socket" do
      dir = private_dir()
      a = Path.join(dir, "a.sock")
      b = Path.join(dir, "b.sock")
      {:ok, ta} = Transport.listen(:local, 0, path: a)
      {:ok, tb} = Transport.listen(:local, 0, path: b)

      :ok = Transport.unlisten(ta)
      kept = File.exists?(b) and reachable?(b)
      held = Registry.keys(Hermetic.Local, self()) != []
      Transport.unlisten(tb)

      assert kept and held,
             "b's socket file kept: #{kept}; b still registered as held: #{held}"
    end

    test "unlisten twice: the second leaves a newer socket at the same path alone" do
      path = Path.join(private_dir(), "s.sock")
      {:ok, t1} = Transport.listen(:local, 0, path: path)
      :ok = Transport.unlisten(t1)
      {:ok, t2} = Transport.listen(:local, 0, path: path)

      :ok = Transport.unlisten(t1)
      kept = reachable?(path)
      Transport.unlisten(t2)

      assert kept, "a second unlisten of a stopped listener removed its successor's socket"
    end

    test "unlisten racing a new claim of the same path: the newcomer's socket survives" do
      dir = private_dir()
      path = Path.join(dir, "s.sock")

      for _ <- 1..30 do
        {:ok, a} = Transport.listen(:local, 0, path: path)
        test = self()

        claimer =
          spawn(fn ->
            result = retry_listen(path, 50)
            send(test, {:claimed, result})
            receive do: (:stop -> :ok)
          end)

        Transport.unlisten(a)
        assert_receive {:claimed, {:ok, _b}}, 2_000
        assert File.exists?(path), "the newcomer's socket file was removed"
        send(claimer, :stop)
        gone(claimer)
        File.rm(path)
      end
    end
  end

  defp retry_listen(path, 0), do: Transport.listen(:local, 0, path: path)

  defp retry_listen(path, n) do
    case Transport.listen(:local, 0, path: path) do
      {:ok, _} = ok ->
        ok

      _ ->
        # A tight retry, so the claim races the unlisten as closely as it can.
        Process.sleep(1)
        retry_listen(path, n - 1)
    end
  end

  describe "claiming a path" do
    test "two listeners starting at one path: exactly one starts, and it is reachable" do
      {bad, examples} =
        trials(30, fn i ->
          path = Path.join(private_dir(), "race-#{i}.sock")
          opts = server(transport: :local, path: path)
          Process.flag(:trap_exit, true)

          results =
            [1, 2]
            |> Enum.map(fn _ ->
              Task.async(fn -> Listening.start(opts) end)
            end)
            |> Enum.map(&Task.await/1)

          started = for {:ok, pid} <- results, do: pid
          reachable = match?({:ok, _}, :gen_tcp.connect({:local, path}, 0, [], 500))
          for pid <- started, do: GenServer.stop(pid)

          if length(started) == 1 and reachable, do: :ok, else: {started, reachable, results}
        end)

      assert bad == 0, "#{bad}/30: #{inspect(examples)}"
    end

    # Registry.lookup/2 reads the claims on the path; nothing public lists
    # them.
    test "listeners starting and stopping at one path from 16 processes: one at a time, each reachable, nothing left" do
      path = Path.join(private_dir(), "churn.sock")
      holders = :atomics.new(1, [])
      me = self()

      for w <- 1..16 do
        spawn_link(fn ->
          r =
            for _ <- 1..30, reduce: %{ok: 0, overlap: 0, unreachable: 0, other: []} do
              acc ->
                case Transport.listen(:local, 0, path: path, backlog: 64) do
                  {:ok, t} ->
                    acc =
                      if :atomics.add_get(holders, 1, 1) > 1,
                        do: %{acc | overlap: acc.overlap + 1},
                        else: acc

                    reached =
                      with {:ok, c} <- :gen_tcp.connect({:local, path}, 0, [active: false], 200) do
                        got = match?({:ok, _}, :gen_tcp.accept(t.socket, 200))
                        :gen_tcp.close(c)
                        got
                      end

                    acc =
                      if reached == true, do: acc, else: %{acc | unreachable: acc.unreachable + 1}

                    # Holds the path a random moment, so the workers interleave differently.
                    Process.sleep(:rand.uniform(3))
                    :atomics.sub(holders, 1, 1)
                    Transport.unlisten(t)
                    %{acc | ok: acc.ok + 1}

                  {:error, {:in_use, _}} ->
                    acc

                  {:error, e} ->
                    %{acc | other: [e | acc.other]}
                end
            end

          send(me, {:done, w, r})
        end)
      end

      rs = for w <- 1..16, do: receive(do: ({:done, ^w, r} -> r))
      assert Enum.sum(Enum.map(rs, & &1.ok)) > 0
      assert Enum.sum(Enum.map(rs, & &1.overlap)) == 0
      assert Enum.sum(Enum.map(rs, & &1.unreachable)) == 0
      assert Enum.flat_map(rs, & &1.other) == []
      refute File.exists?(path)
      assert Registry.lookup(Hermetic.Local, path) == []
    end

    # A live listener whose backlog is full refuses connects with the same
    # answer a socket file with nothing behind it gives.
    test "a busy listener's socket is not taken for a stale one" do
      {bad, examples} =
        trials(10, fn i ->
          path = Path.join(private_dir(), "busy-#{i}.sock")
          base = server(transport: :local, path: path)
          {:ok, first} = Listening.start(base ++ [backlog: 1])
          acceptor = Listening.acceptor(first)
          :erlang.suspend_process(acceptor)
          held = fill_backlog(path)

          # What a stale-file check will see.
          probe = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 500)
          second = Listening.start(base)
          :erlang.resume_process(acceptor)
          for s <- held, s, do: :gen_tcp.close(s)
          GenServer.stop(first)

          case second do
            {:ok, pid} ->
              exists? = File.exists?(path)
              GenServer.stop(pid)
              {:taken_over, probe: probe, second_file_left_after_first_stopped: exists?}

            {:error, {:in_use, ^path}} ->
              :ok
          end
        end)

      assert bad == 0, "a live listener's path was taken in #{bad}/10 runs: #{inspect(examples)}"
    end

    test "a busy listener's socket is not taken through another spelling of its path" do
      {bad, examples} =
        trials(5, fn i ->
          dir = private_dir()
          link = dir <> "-link"
          File.ln_s!(dir, link)
          on_exit(fn -> File.rm(link) end)
          path = Path.join(dir, "b#{i}.sock")

          {:ok, first} = Listening.start(server(transport: :local, path: path, backlog: 1))

          acceptor = Listening.acceptor(first)
          :erlang.suspend_process(acceptor)
          held = fill_backlog(path)

          second =
            Listening.start(server(transport: :local, path: Path.join(link, "b#{i}.sock")))

          :erlang.resume_process(acceptor)
          for s <- held, s, do: :gen_tcp.close(s)
          GenServer.stop(first)

          case second do
            {:ok, pid} ->
              GenServer.stop(pid)
              :taken_over

            {:error, {:in_use, _}} ->
              :ok

            other ->
              other
          end
        end)

      assert bad == 0,
             "the live listener's socket was taken in #{bad}/5 runs: #{inspect(examples)}"
    end

    # macOS volumes are case-insensitive by default: dir/BUSY.SOCK is
    # dir/busy.sock there.
    test "a busy listener's socket is not taken through another case of its name" do
      dir = private_dir()
      path = Path.join(dir, "busy.sock")
      File.write!(Path.join(dir, "probe"), "")
      insensitive = File.exists?(Path.join(dir, "PROBE"))
      File.rm!(Path.join(dir, "probe"))

      if insensitive do
        {:ok, first} = Listening.start(server(transport: :local, path: path, backlog: 1))

        acceptor = Listening.acceptor(first)
        :erlang.suspend_process(acceptor)
        held = fill_backlog(path)

        second = Listening.start(server(transport: :local, path: Path.join(dir, "BUSY.SOCK")))

        :erlang.resume_process(acceptor)
        for s <- held, s, do: :gen_tcp.close(s)
        GenServer.stop(first)
        with {:ok, pid} <- second, do: GenServer.stop(pid)

        assert match?({:error, {:in_use, _}}, second),
               "the live listener's socket was taken: #{inspect(second)}"
      end
    end
  end

  describe "a listener restarted" do
    # Each kill logs its listener's parts going.
    @tag :capture_log
    test "a listener killed outright, leaving its file and registration, is started again at once" do
      Process.flag(:trap_exit, true)

      {bad, examples} =
        trials(30, fn _ ->
          path = Path.join(private_dir(), "k.sock")

          {:ok, sup} =
            Supervisor.start_link([{Hermetic.Listener, server(transport: :local, path: path)}],
              strategy: :one_for_one
            )

          [{_, l, _, _}] = Supervisor.which_children(sup)
          Process.exit(l, :kill)

          ok =
            eventually(
              fn ->
                Process.alive?(sup) and
                  match?([{_, p, _, _}] when is_pid(p) and p != l, Supervisor.which_children(sup)) and
                  match?(
                    {:ok, _},
                    :gen_tcp.connect({:local, path}, 0, [], 100)
                    |> tap(&with({:ok, s} <- &1, do: :gen_tcp.close(s)))
                  )
              end,
              200
            )

          if Process.alive?(sup), do: Supervisor.stop(sup)
          if ok, do: :ok, else: :not_restarted
        end)

      assert bad == 0, "#{bad}/30: #{inspect(examples)}"
    end

    test "a listener killed outright is restarted by its supervisor at the same path" do
      Process.flag(:trap_exit, true)
      path = Path.join(private_dir(), "s.sock")

      {:ok, sup} =
        Supervisor.start_link(
          [{Hermetic.Listener, server(transport: :local, path: path, secret: @secret)}],
          strategy: :one_for_one,
          max_restarts: 3,
          max_seconds: 5
        )

      capture_log(fn ->
        for _ <- 1..3 do
          [{_, l, _, _}] = Supervisor.which_children(sup)
          Process.exit(l, :kill)

          assert eventually(
                   fn ->
                     Process.alive?(sup) and
                       match?(
                         [{_, p, _, _}] when is_pid(p) and p != l,
                         Supervisor.which_children(sup)
                       )
                   end,
                   3_000
                 )
        end
      end)

      {:ok, c} =
        Hermetic.Peer.start_link(client(transport: :local, path: path, secret: @secret))

      assert eventually(fn -> up?(c) end, 3_000)
      Supervisor.stop(sup)
    end
  end

  describe "the lock a :local listener takes" do
    alias Hermetic.Transport.Lock

    # :sys.get_state reads the lock's holders; nothing public lists them.
    test "is held by one at a time, and let go by a holder that dies" do
      me = self()
      key = {__MODULE__, make_ref()}

      holder =
        spawn(fn ->
          Lock.hold(key, fn ->
            send(me, :held)
            # Holds the lock until it is killed.
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :held

      waiters =
        for n <- 1..3 do
          spawn(fn ->
            Lock.hold(key, fn ->
              send(me, {:got, n, self()})

              receive do
                :go -> :ok
              end
            end)

            send(me, {:done, n})
          end)
          |> tap(fn _ -> assert eventually(fn -> waiting(key) >= n end) end)
        end

      refute_receive {:got, _, _}, 50
      # A waiter that dies waiting is passed over.
      Process.exit(Enum.at(waiters, 0), :kill)
      Process.exit(holder, :kill)

      assert_receive {:got, 2, pid}
      refute_receive {:got, 3, _}, 50
      send(pid, :go)
      assert_receive {:done, 2}
      assert_receive {:got, 3, pid}
      send(pid, :go)
      assert_receive {:done, 3}

      # Free again: nothing is left of the key.
      assert Lock.hold(key, fn -> :mine end) == :mine
      refute Map.has_key?(:sys.get_state(Lock), key)
    end

    test "gives what the function gives, and lets go when it raises" do
      key = {__MODULE__, make_ref()}
      assert_raise RuntimeError, fn -> Lock.hold(key, fn -> raise "no" end) end
      assert Lock.hold(key, fn -> {:ok, 1} end) == {:ok, 1}
    end
  end

  # How many processes wait on `key`, so the waiters are queued in the
  # order they were spawned. :sys.get_state reads the lock's queue;
  # nothing public says it.
  defp waiting(key) do
    case :sys.get_state(Hermetic.Transport.Lock) do
      %{^key => {_holder, waiting}} -> :queue.len(waiting)
      _ -> 0
    end
  end
end
