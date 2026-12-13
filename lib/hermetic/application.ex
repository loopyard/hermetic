defmodule Hermetic.Application do
  @moduledoc false
  use Application

  # Where `transport: :memory` listeners are found by their address.
  @impl true
  def start(_type, _args) do
    Supervisor.start_link([{Registry, keys: :unique, name: Hermetic.Memory}],
      strategy: :one_for_one,
      name: Hermetic.Supervisor
    )
  end
end
