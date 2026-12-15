# Laws for Hermetic.Listener.Registry: check/3, register/5, down/2,
# forget/3 and whereis/2, for any id, pid, reaper, instance and mark term unless a law
# says otherwise.
#
# Covered:
#   * turned_away: a run in retired[id] (not nil) gets {:error, :replaced,
#     reg} and the registry unchanged.
#   * newest_wins: otherwise register/5 puts pid under id (whereis/2 finds
#     it, pids holds {id, reaper, instance}), leaves away and marks alone,
#     and its effects are [{:replace, old, old_reaper}, {:monitor, pid}]
#     when another pid was under id, else [{:monitor, pid}].
#   * replaced_remembered: replacing a pid whose run is known, not nil and
#     not the one registering puts that run at the head of retired[id]
#     (the last 16 kept), so registering it again under id is turned away.
#   * retired_kept: every other register/5 leaves retired alone.
#   * down_keeps: down/2 never changes retired; it either changes away and
#     marks not at all and has no effects, or marks the going with the
#     registry's next mark, which it returns in {:forget_after, id, mark}.
#   * forget_stays: forget/3 changes nothing while the id is connected,
#     when the id has no away mark, or when the mark is not exactly (===)
#     the id's away mark, for any mark term: forget(reg, id, 0.0) leaves
#     an id whose mark is 0 alone.
#   * forget_forgets: forget/3 with exactly the id's away mark, the id not
#     connected, drops retired[id] and away[id] and nothing else.
#   * check_turned_away, check_admits: check/3 says {:error, :replaced}
#     exactly where register/5 turns a run away (turned_away), and :ok
#     wherever register/5 would put it (newest_wins): it is register/5's
#     answer without the registering, and gives back no registry, so it
#     changes none.
#   * register_agrees, down_agrees: "every id in ids is the id pids stores
#     for its pid" holds after register/5 (when pid is new to pids or
#     already stored under the same id) and after down/2.
#
# Left out:
#   * Registries are only constrained where a law reads them: the struct
#     with map tables and an integer counter, a proper list in retired[id]
#     (Enum.take/2 and `in` raise on an improper one), and a triple (or no
#     entry) in pids for the pid looked up (register/5 and down/2 raise a
#     case or match error on anything else). No law says the registry stays
#     in that shape over a sequence of calls, except the ids/pids agreement.
#   * Retired lists of at most 16 are not stated as a count: the law shows
#     the exact Enum.take/2 result instead.
#   * peers/1 and new/0 have no laws.
defmodule Hermetic.RegistryLawsTest do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Hermetic.Listener.Registry

  @moduletag timeout: :infinity

  # A registry: the struct, its four tables maps and its mark counter an
  # integer. Each law adds what it reads about the one id or pid it is
  # about, and nothing about the rest of the tables.
  def registry?(%Registry{ids: ids, pids: pids, retired: retired, away: away, marks: marks})
      when is_map(ids) and is_map(pids) and is_map(retired) and is_map(away) and
             is_integer(marks),
      do: true

  def registry?(_), do: false

  def retired_of(reg, id), do: Map.get(reg.retired, id, [])

  def proper?([]), do: true
  def proper?([_ | rest]), do: proper?(rest)
  def proper?(_), do: false

  def turned_away?(reg, id, instance),
    do: instance !== nil and :lists.member(instance, retired_of(reg, id))

  # The runs retired under id are a proper list, and instance is not one.
  def admitted?(reg, id, instance),
    do: proper?(retired_of(reg, id)) and not turned_away?(reg, id, instance)

  # What pids holds for pid is what register/5 stores, or nothing.
  def entry?(reg, pid) do
    case :maps.find(pid, reg.pids) do
      :error -> true
      {:ok, {_id, _reaper, _instance}} -> true
      _ -> false
    end
  end

  def peer_entry?(reg, id), do: entry?(reg, Map.get(reg.ids, id))

  def reaper_of(reg, pid) do
    case Map.get(reg.pids, pid) do
      {_id, reaper, _instance} -> reaper
      _ -> nil
    end
  end

  def instance_of(reg, pid) do
    case Map.get(reg.pids, pid) do
      {_id, _reaper, instance} -> instance
      _ -> nil
    end
  end

  # Another pid is under id, and its run is known and not the one registering.
  def replaces_run?(reg, id, pid, instance) do
    old = Map.get(reg.ids, id)
    old_instance = instance_of(reg, old)
    is_pid(old) and old !== pid and old_instance !== nil and old_instance !== instance
  end

  # newest_wins
  def newest_ok?(reg, id, pid, reaper, instance, {:ok, t, effects}),
    do:
      Registry.whereis(t, id) === pid and :maps.get(pid, t.pids) === {id, reaper, instance} and
        t.away === reg.away and t.marks === reg.marks and effects_ok?(reg, id, pid, effects)

  def newest_ok?(_reg, _id, _pid, _reaper, _instance, _), do: false

  def effects_ok?(reg, id, pid, effects) do
    case Map.get(reg.ids, id) do
      old when is_pid(old) and old !== pid ->
        effects === [{:replace, old, reaper_of(reg, old)}, {:monitor, pid}]

      _ ->
        effects === [{:monitor, pid}]
    end
  end

  # replaced_remembered
  def remembered_ok?(reg, id, pid, {:ok, t, _effects}, pid2, reaper2) do
    old_instance = instance_of(reg, Map.get(reg.ids, id))

    t.retired === Map.put(reg.retired, id, Enum.take([old_instance | retired_of(reg, id)], 16)) and
      Registry.register(t, id, pid2, reaper2, old_instance) === {:error, :replaced, t} and
      Registry.whereis(t, id) === pid
  end

  def remembered_ok?(_reg, _id, _pid, _, _pid2, _reaper2), do: false

  # retired_kept
  def kept_ok?(reg, {:ok, t, _effects}), do: t.retired === reg.retired
  def kept_ok?(_reg, _), do: false

  # down_keeps
  def down_ok?(reg, pid, {t, effects}) do
    id = elem(Map.get(reg.pids, pid, {nil, nil, nil}), 0)

    t.retired === reg.retired and
      ((effects === [] and t.away === reg.away and t.marks === reg.marks) or
         (effects === [{:forget_after, id, reg.marks}] and
            t.away === Map.put(reg.away, id, reg.marks) and t.marks === reg.marks + 1))
  end

  def down_ok?(_reg, _pid, _), do: false

  def stays?(reg, id, mark),
    do: is_map_key(reg.ids, id) or Map.fetch(reg.away, id) !== {:ok, mark}

  # register_agrees, down_agrees: every id in ids is the id pids stores for its pid.
  def agree?(reg), do: agree?(:maps.to_list(reg.ids), reg.pids)

  def agree?([], _pids), do: true

  def agree?([{id, pid} | rest], pids) do
    case :maps.find(pid, pids) do
      {:ok, {owner, _reaper, _instance}} -> owner === id and agree?(rest, pids)
      _ -> false
    end
  end

  def agree?(_, _pids), do: false

  # pid is new to pids, or already stored there under id.
  def own?(reg, id, pid) do
    case :maps.find(pid, reg.pids) do
      :error -> true
      {:ok, {owner, _reaper, _instance}} -> owner === id
      _ -> false
    end
  end

  def agrees_after?({:ok, t, _effects}), do: agree?(t)
  def agrees_after?(_), do: false

  laws "registry" do
    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(Range)
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    cutoff(&IO.warn/1)
    cutoff(&Enum.slice_count_and_fun/2)
    postlude("registry_lean")

    law(turned_away(reg, id, pid, reaper, instance),
      requires: registry?(reg) and turned_away?(reg, id, instance),
      ensures: Registry.register(reg, id, pid, reaper, instance) === {:error, :replaced, reg},
      proof: ~LEAN"exact t_turned_away reg id pid reaper «instance» canonical_reg requires"
    )

    law(newest_wins(reg, id, pid, reaper, instance),
      requires: registry?(reg) and admitted?(reg, id, instance) and peer_entry?(reg, id),
      ensures:
        newest_ok?(
          reg,
          id,
          pid,
          reaper,
          instance,
          Registry.register(reg, id, pid, reaper, instance)
        ),
      proof: ~LEAN"exact t_newest_wins reg id pid reaper «instance» canonical_reg requires"
    )

    law(replaced_remembered(reg, id, pid, reaper, instance, pid2, reaper2),
      requires:
        registry?(reg) and admitted?(reg, id, instance) and replaces_run?(reg, id, pid, instance),
      ensures:
        remembered_ok?(
          reg,
          id,
          pid,
          Registry.register(reg, id, pid, reaper, instance),
          pid2,
          reaper2
        ),
      proof:
        ~LEAN"exact t_replaced_remembered reg id pid reaper «instance» pid2 reaper2 canonical_reg requires"
    )

    law(retired_kept(reg, id, pid, reaper, instance),
      requires:
        registry?(reg) and admitted?(reg, id, instance) and peer_entry?(reg, id) and
          not replaces_run?(reg, id, pid, instance),
      ensures: kept_ok?(reg, Registry.register(reg, id, pid, reaper, instance)),
      proof: ~LEAN"exact t_retired_kept reg id pid reaper «instance» canonical_reg requires"
    )

    law(down_keeps(reg, pid),
      requires: registry?(reg) and entry?(reg, pid),
      ensures: down_ok?(reg, pid, Registry.down(reg, pid)),
      proof: ~LEAN"exact t_down_keeps reg pid canonical_reg requires"
    )

    law(forget_stays(reg, id, mark),
      requires: registry?(reg) and stays?(reg, id, mark),
      ensures: Registry.forget(reg, id, mark) === reg,
      proof: ~LEAN"exact t_forget_stays reg id mark canonical_reg requires"
    )

    law(forget_forgets(reg, id, mark),
      requires:
        registry?(reg) and not is_map_key(reg.ids, id) and
          Map.fetch(reg.away, id) === {:ok, mark},
      ensures:
        Registry.forget(reg, id, mark) ===
          %{reg | retired: Map.delete(reg.retired, id), away: Map.delete(reg.away, id)},
      proof: ~LEAN"exact t_forget_forgets reg id mark canonical_reg requires"
    )

    law(register_agrees(reg, id, pid, reaper, instance),
      requires:
        registry?(reg) and admitted?(reg, id, instance) and peer_entry?(reg, id) and agree?(reg) and
          own?(reg, id, pid),
      ensures: agrees_after?(Registry.register(reg, id, pid, reaper, instance)),
      proof: ~LEAN"exact t_register_agrees reg id pid reaper «instance» canonical_reg requires"
    )

    law(check_turned_away(reg, id, instance),
      requires: registry?(reg) and turned_away?(reg, id, instance),
      ensures: Registry.check(reg, id, instance) === {:error, :replaced},
      proof: ~LEAN"exact t_check_turned_away reg id «instance» canonical_reg requires"
    )

    law(check_admits(reg, id, instance),
      requires: registry?(reg) and admitted?(reg, id, instance),
      ensures: Registry.check(reg, id, instance) === :ok,
      proof: ~LEAN"exact t_check_admits reg id «instance» canonical_reg requires"
    )

    law(down_agrees(reg, pid),
      requires: registry?(reg) and entry?(reg, pid) and agree?(reg),
      ensures: agree?(elem(Registry.down(reg, pid), 0)),
      proof: ~LEAN"exact t_down_agrees reg pid canonical_reg requires"
    )
  end
end
