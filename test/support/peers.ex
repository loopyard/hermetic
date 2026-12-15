defmodule Hermetic.Test.Peers do
  @moduledoc false
  # What tests ask of a peer, short.

  # Its info, or a status for one that isn't running (`:down`) or is too
  # busy to answer (`:unresponsive`), so a test can poll `.status`.
  def info(peer) do
    case Hermetic.info(peer) do
      {:ok, info} -> info
      {:error, :disconnected} -> %{status: :down}
      {:error, :timeout} -> %{status: :unresponsive}
    end
  end
end
