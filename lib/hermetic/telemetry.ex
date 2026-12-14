defmodule Hermetic.Telemetry do
  @moduledoc """
  What Hermetic tells `:telemetry`, for watching it in production.

    * `[:hermetic, :connection, :up | :down | :replaced]`: a peer
      connected or disconnected. Measurements: `%{}`. Metadata: `:name`
      (the contract's), `:role`, `:id`, `:shared` (`:all`, or the names of the
      messages both sides share), `:reason` (for down).
    * `[:hermetic, :call, :stop]`: a call this side made was answered,
      failed, timed out or was cut off. Measurements: `:duration` (native
      time units). Metadata: `:name`, `:role`, `:message`, `:result`
      (`:ok` or the error reason).
    * `[:hermetic, :cast, :unacknowledged]`: a connection ended with casts
      sent on it and not acknowledged. Measurements: `%{count: n}`.
      Metadata: `:name`, `:role`, `:id`.
    * `[:hermetic, :refused]`: something the other side sent was refused.
      Measurements: `%{count: 1}`. Metadata: `:name`, `:role`, `:what`
      (`:hello`, `:call` or `:cast`), `:reason`.
  """

  @doc false
  @spec connection(map(), :up | :down | :replaced, term()) :: :ok
  def connection(state, status, reason) do
    :telemetry.execute([:hermetic, :connection, status], %{}, meta(state, %{reason: reason}))
  end

  @doc false
  @spec call(map(), atom(), integer(), {:ok, term()} | {:error, term()}) :: :ok
  def call(state, message, started, answer) do
    result =
      case answer do
        {:ok, _} -> :ok
        {:error, reason} -> reason
      end

    duration =
      System.convert_time_unit(
        System.monotonic_time(:millisecond) - started,
        :millisecond,
        :native
      )

    :telemetry.execute(
      [:hermetic, :call, :stop],
      %{duration: duration},
      meta(state, %{message: message, result: result})
    )
  end

  @doc false
  @spec unacknowledged(map(), pos_integer()) :: :ok
  def unacknowledged(state, count) do
    :telemetry.execute([:hermetic, :cast, :unacknowledged], %{count: count}, meta(state, %{}))
  end

  @doc false
  @spec refused(map(), :hello | :call | :cast, term()) :: :ok
  def refused(state, what, reason) do
    :telemetry.execute(
      [:hermetic, :refused],
      %{count: 1},
      meta(state, %{what: what, reason: reason})
    )
  end

  defp meta(state, extra) do
    Map.merge(
      %{
        name: state.name,
        role: state.role,
        id: state.id,
        shared:
          case state.shared do
            %MapSet{} = shared -> shared |> MapSet.to_list() |> Enum.sort()
            other -> other
          end
      },
      extra
    )
  end
end
