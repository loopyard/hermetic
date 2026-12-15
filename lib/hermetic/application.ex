defmodule Hermetic.Application do
  @moduledoc false
  use Application

  # Hermetic.Memory: where `transport: :memory` listeners are found by
  # their address. Hermetic.Local: which socket files `transport: :local`
  # listeners in this BEAM hold, by path, with the file's inode.
  # Hermetic.Listening: which listeners in this BEAM hold what they were
  # asked to listen at, each with its supervisor, so one started again
  # can tell an address its own predecessor has yet to let go from one
  # that is taken. Hermetic.Listeners: each listener's registrar and
  # peers' supervisor, by name, and its peers under `{listener, id}`
  # (Hermetic.Listener). Hermetic.Watchers: each Hermetic.watch/1 (a
  # Hermetic.Watch), by its reference and by the name it watches, so a
  # peer started under that name is watched too. Hermetic.Transport.Lock: one `:local` listener at a
  # time works out whether a path is free.
  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        Hermetic.Transport.Lock,
        {Registry, keys: :unique, name: Hermetic.Memory},
        {Registry, keys: :duplicate, name: Hermetic.Local},
        {Registry, keys: :duplicate, name: Hermetic.Listening},
        {Registry, keys: :unique, name: Hermetic.Listeners},
        {Registry, keys: :duplicate, name: Hermetic.Watchers}
      ],
      strategy: :one_for_one,
      name: Hermetic.Supervisor
    )
  end
end
