defmodule Hermetic.Listener.Registry do
  @moduledoc false
  # Which peer a listener holds under which id, and which runs of a client
  # it has replaced: data only, no processes, sends or timers.
  #
  # Each function gives the registry after, and the effects the listener
  # must carry out, in order:
  #
  #   * `{:replace, old_pid, old_reaper}`: tell `old_pid` it was replaced
  #     (`:replaced`), and `old_reaper` (when not nil) to stop its handlers
  #     now. `Hermetic.Listener` registers every peer with nil there: a
  #     peer stops its own handlers as it hears it was replaced, since it
  #     is never stuck in a write. The slot is kept because the laws in
  #     laws/registry_laws_test.exs are stated over it.
  #   * `{:monitor, pid}`: monitor `pid`, and call `down/2` when it goes
  #   * `{:forget_after, id, mark}`: call `forget(registry, id, mark)` once
  #     the id has been away for the grace
  #
  # The rules: an id maps to one peer, and the newest registration wins. A
  # peer registers only once its client has said `:here`, after the
  # handshake (`Hermetic.Peer.Core`): a handshake no one is on any more
  # registers nothing, and so replaces no one. Before that, `check/3` says
  # whether its run would be turned away, and changes nothing. A
  # run (an `instance`) that has been replaced under an id is remembered,
  # the last 16 of them per id, and turned away if it comes back, while
  # the id is connected and for the grace after it last went: it missed
  # being told, and would otherwise evict its replacement. A run
  # re-registering its own stale connection is not retired: it is the one
  # here.
  #
  # Each going is marked with a number from the registry itself, so only
  # the forget of an id's last going forgets.

  # The most runs of one id remembered as replaced.
  @retired 16

  defstruct ids: %{}, pids: %{}, retired: %{}, away: %{}, marks: 0

  @typedoc "A run of a client: random bytes, or nil from a client that sends none."
  @type instance :: binary() | nil
  @typedoc "What the listener must do; see the moduledoc."
  @type effect ::
          {:replace, pid(), pid() | nil}
          | {:monitor, pid()}
          | {:forget_after, term(), non_neg_integer()}
  @type t :: %__MODULE__{
          ids: %{optional(term()) => pid()},
          pids: %{optional(pid()) => {term(), pid() | nil, instance()}},
          retired: %{optional(term()) => [binary()]},
          away: %{optional(term()) => non_neg_integer()},
          marks: non_neg_integer()
        }

  @doc "An empty registry."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Whether a run may come in under `id`: `{:error, :replaced}` for one
  already replaced under it (what `register/5` would say), else `:ok`.
  It registers nothing, and so replaces no one.
  """
  @spec check(t(), term(), instance()) :: :ok | {:error, :replaced}
  def check(reg, id, instance) do
    if instance != nil and instance in Map.get(reg.retired, id, []),
      do: {:error, :replaced},
      else: :ok
  end

  @doc """
  `pid` under `id`, with `reaper` (a process to stop its handlers when
  it is replaced, or nil; see the moduledoc) and its client's `instance`. A run already replaced under `id` is `{:error, :replaced,
  registry}`, the registry unchanged. Otherwise any other peer under `id`
  is replaced.
  """
  @spec register(t(), term(), pid(), pid() | nil, instance()) ::
          {:ok, t(), [effect()]} | {:error, :replaced, t()}
  def register(reg, id, pid, reaper, instance) do
    if instance != nil and instance in Map.get(reg.retired, id, []),
      do: {:error, :replaced, reg},
      else: put(reg, id, pid, reaper, instance)
  end

  defp put(reg, id, pid, reaper, instance) do
    {reg, effects} =
      case Map.get(reg.ids, id) do
        old when is_pid(old) and old != pid ->
          # Its reaper, if it was given one, is told too.
          {old_reaper, old_instance} =
            case Map.get(reg.pids, old) do
              {_id, old_reaper, old_instance} -> {old_reaper, old_instance}
              nil -> {nil, nil}
            end

          {retire(reg, id, instance, old_instance), [{:replace, old, old_reaper}]}

        _ ->
          {reg, []}
      end

    {:ok,
     %{
       reg
       | ids: Map.put(reg.ids, id, pid),
         pids: Map.put(reg.pids, pid, {id, reaper, instance})
     }, effects ++ [{:monitor, pid}]}
  end

  # A run replacing its own stale connection (its network dropped before
  # the server noticed) isn't retired: it is the one here.
  defp retire(reg, _id, instance, instance), do: reg
  defp retire(reg, _id, _instance, nil), do: reg

  defp retire(reg, id, _instance, old_instance) do
    retired = Enum.take([old_instance | Map.get(reg.retired, id, [])], @retired)
    %{reg | retired: Map.put(reg.retired, id, retired)}
  end

  @doc """
  `pid` has gone. When it was its id's peer, and that id has runs
  retired, they are kept a while longer: `{:forget_after, id, mark}`.
  """
  @spec down(t(), pid()) :: {t(), [effect()]}
  def down(reg, pid) do
    {{id, _reaper, _instance}, pids} = Map.pop(reg.pids, pid, {nil, nil, nil})

    # When an id's connection goes, which runs of it were replaced is kept
    # a while longer: long enough for its client to come back from an
    # ordinary drop, which a run replaced earlier must not then evict. It
    # is forgotten only once the id has stayed away that long.
    ids =
      case Map.get(reg.ids, id) do
        ^pid -> Map.delete(reg.ids, id)
        _ -> reg.ids
      end

    went = not is_map_key(ids, id) and is_map_key(reg.ids, id)
    reg = %{reg | ids: ids, pids: pids}

    # Each going is marked, so only the last one's forget forgets: an id
    # that came back and went again is away from then, not from before.
    if went and is_map_key(reg.retired, id) do
      mark = reg.marks
      {%{reg | away: Map.put(reg.away, id, mark), marks: mark + 1}, [{:forget_after, id, mark}]}
    else
      {reg, []}
    end
  end

  @doc """
  The grace after `id`'s going marked `mark` is over: its retired runs are
  forgotten, unless it has come back or gone again since.
  """
  @spec forget(t(), term(), term()) :: t()
  def forget(reg, id, mark) do
    if not is_map_key(reg.ids, id) and Map.fetch(reg.away, id) === {:ok, mark},
      do: %{reg | retired: Map.delete(reg.retired, id), away: Map.delete(reg.away, id)},
      else: reg
  end

  @doc "Connected peers: `[{id, pid}]`."
  @spec peers(t()) :: [{term(), pid()}]
  def peers(reg), do: Map.to_list(reg.ids)

  @doc "The peer under `id`, or nil."
  @spec whereis(t(), term()) :: pid() | nil
  def whereis(reg, id), do: Map.get(reg.ids, id)
end
