defmodule Hermetic.Application do
  @moduledoc false
  use Application

  # Hermetic.Memory: where `transport: :memory` listeners are found by
  # their address. Hermetic.Local: which socket files `transport: :local`
  # listeners in this BEAM hold, by path, with the file's inode.
  # Hermetic.Listening: which listeners in this BEAM hold what they were
  # asked to listen at, each with its supervisor, so one started again
  # can tell an address its own predecessor has yet to let go from one
  # that is taken.
  @impl true
  def start(_type, _args) do
    Hermetic.Sealed.start()

    Supervisor.start_link(
      [
        {Registry, keys: :unique, name: Hermetic.Memory},
        {Registry, keys: :duplicate, name: Hermetic.Local},
        {Registry, keys: :duplicate, name: Hermetic.Listening}
      ],
      strategy: :one_for_one,
      name: Hermetic.Supervisor
    )
  end
end
