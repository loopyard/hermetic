defmodule Hermetic.Callback do
  @moduledoc false
  # Your function, run in a process of its own with a time limit: an
  # `authenticate:` that is slow, raises or exits fails the handshake it
  # was part of, and is stopped, instead of holding the connection.

  require Logger

  @doc "The time limit `opts` gives `authenticate:` (`authenticate_timeout:`)."
  @spec timeout(Hermetic.Options.t() | keyword()) :: pos_integer()
  def timeout(opts), do: Hermetic.Options.get(opts, :authenticate_timeout)

  @doc """
  `fun.(arg)`: `{:ok, result}`, or `{:error, :timeout}` past `timeout`
  (the process running it killed), or `{:error, :raised}` when it raised,
  threw or exited. Each failure is logged, naming the function `what`.
  """
  @spec run((term() -> term()), term(), timeout(), String.t()) ::
          {:ok, term()} | {:error, :timeout | :raised}
  def run(fun, arg, timeout, what) do
    me = self()
    tag = make_ref()
    {pid, mref} = spawn_monitor(fn -> send(me, {tag, checked(fun, arg, what)}) end)

    receive do
      {^tag, result} ->
        Process.demonitor(mref, [:flush])
        result

      {:DOWN, ^mref, :process, ^pid, reason} ->
        Logger.error("hermetic: #{what} failed: #{inspect({:exit, reason})}")
        {:error, :raised}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(mref, [:flush])

        # It may have answered as it was killed.
        receive do
          {^tag, _} -> :ok
        after
          0 -> :ok
        end

        Logger.warning("hermetic: #{what} took longer than #{timeout} ms, and was stopped")
        {:error, :timeout}
    end
  end

  @doc """
  `fun` as a function of the hello alone: one that also takes who the
  link says the other end is (`Hermetic.Transport.identity/1`) is given
  it, and with it `name:`, the name in the other end's certificate, and
  `fingerprint:`, which tells one certificate from another of the same
  name. Both are there only over TLS when this side has an `identity:`,
  since only then was the certificate checked against a root; otherwise
  they are nil.
  """
  @spec identified(
          (term() -> term()) | (term(), map() -> term()),
          Hermetic.Transport.t(),
          Hermetic.Options.t() | keyword()
        ) :: (term() -> term())
  def identified(fun, transport, opts) when is_function(fun, 2) do
    identity = Hermetic.Transport.identity(transport)

    # Only over TLS with an identity of our own was the certificate checked
    # against a root: anything else, and its name is only what it says.
    checked? =
      identity.link == :tls and Hermetic.Options.get(opts, :identity) != nil and
        identity.certificate != nil

    identity =
      Map.merge(identity, %{
        name: if(checked?, do: Hermetic.Authority.name(identity.certificate)),
        fingerprint: if(checked?, do: Hermetic.Authority.fingerprint(identity.certificate))
      })

    fn hello -> fun.(hello, identity) end
  end

  def identified(fun, _transport, _opts), do: fun

  defp checked(fun, arg, what) do
    {:ok, fun.(arg)}
  rescue
    error ->
      Logger.error(
        "hermetic: #{what} raised: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, :raised}
  catch
    kind, reason ->
      Logger.error("hermetic: #{what} failed: #{inspect({kind, reason})}")
      {:error, :raised}
  end
end
