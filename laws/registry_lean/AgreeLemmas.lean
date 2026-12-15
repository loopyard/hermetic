module

public import Lynx
public import Elixir.Hermetic.RegistryLawsTest
public import Erlang.program
public import MapLemmas
public import RegistryLemmas

/-! Lemmas for L5, the agreement of ids and pids: `Agree ids pids` says
every id in `ids` is the id `pids` stores for its pid. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.RegistryLawsTest
open Lynx

def tup (e : Term × Term) : Term := .tuple #[e.1, e.2]

/-- pids stores a triple for p whose owner is k. -/
def Owns (pids : List (Term × Term)) (k p : Term) : Prop :=
  ∃ o r n, Term.mapLookup pids p = some (.tuple #[o, r, n]) ∧ KEq o k

def Agree (ids pids : List (Term × Term)) : Prop :=
  ∀ k p, Term.mapLookup ids k = some p → Owns pids k p

theorem agree_list (pids : List (Term × Term)) : ∀ (L : List (Term × Term)),
    «agree?/2» (Term.list (L.map tup)) (.map pids) = .ok (.atom "true") ↔ ∀ e ∈ L, Owns pids e.1 e.2
  | [] => by simp [«agree?/2», Term.list]
  | e :: L => by
    have ih := agree_list pids L
    rw [show Term.list ((e :: L).map tup) = .cons (tup e) (Term.list (L.map tup)) from rfl]
    rw [«agree?/2».eq_def]
    simp only [tup, List.forall_mem_cons]
    cases hl : Term.mapLookup pids e.2 with
    | none => simp [Erlang.maps.«find/2», hl, Owns]
    | some v =>
      rcases v with _ | _ | _ | _ | _ | _ | ⟨⟨_ | ⟨o, _ | ⟨r, _ | ⟨n, _ | ⟨q, rest⟩⟩⟩⟩⟩⟩ | _ | _ | _ | _
      all_goals simp [Erlang.maps.«find/2», hl, Owns]
      simp [Erlang.erlang.«=:=/2», Term.true, Term.false, KEq, ih, Owns]

theorem to_list_map (ws : List (Term × Term)) :
    Erlang.maps.«to_list/1» (.map ws) = .ok (Term.list ((Term.mapEntries ws).map tup)) := rfl

theorem agree_of {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (h : «agree?/1» (.map es) = .ok (.atom "true")) : Agree ids pids := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  simp [«agree?/1», Term.getMapKeys_single, li, lp, to_list_map] at h
  have hl := (agree_list pids _).mp h
  intro k p hk
  rw [← Term.mapLookup_mapEntries] at hk
  obtain ⟨e, me, ke, rfl⟩ := lookup_mem hk
  obtain ⟨o, r, n, ho, ko⟩ := hl e me
  exact ⟨o, r, n, ho, keq_trans ko (keq_symm ke)⟩

theorem agree_true {T I P : List (Term × Term)} (hi : Term.mapLookup T (.atom "ids") = some (.map I))
    (hp : Term.mapLookup T (.atom "pids") = some (.map P)) (A : Agree I P) :
    «agree?/1» (.map T) = .ok (.atom "true") := by
  simp [«agree?/1», Term.getMapKeys_single, hi, hp, to_list_map]
  apply (agree_list P _).mpr
  intro e me
  exact A e.1 e.2 (Term.mapLookup_of_mem_mapEntries me)

theorem own_of {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m) (id pid : Term)
    (h : «own?/3» (.map es) id pid = .ok (.atom "true")) :
    Term.mapLookup pids pid = none ∨ Owns pids id pid := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  simp [«own?/3», Term.getMapKeys_single, lp, Erlang.maps.«find/2»] at h
  cases hl : Term.mapLookup pids pid with
  | none => exact .inl rfl
  | some v =>
    right
    rw [hl] at h
    rcases v with _ | _ | _ | _ | _ | _ | ⟨⟨_ | ⟨o, _ | ⟨r, _ | ⟨n, _ | ⟨q, rest⟩⟩⟩⟩⟩⟩ | _ | _ | _ | _
    all_goals simp [Erlang.erlang.«=:=/2», Term.true, Term.false] at h
    exact ⟨o, r, n, hl, h⟩

theorem agree_put {ids pids : List (Term × Term)} (A : Agree ids pids) (id pid v w : Term)
    (own : Term.mapLookup pids pid = none ∨ Owns pids id pid) :
    Agree (Term.mapPut id pid ids) (Term.mapPut pid (.tuple #[id, v, w]) pids) := by
  intro k p hk
  rw [Term.mapLookup_mapPut] at hk
  by_cases kk : KEq k id
  · simp only [KEq] at kk
    simp [kk] at hk
    subst hk
    exact ⟨id, v, w, by simp, keq_symm kk⟩
  · simp only [KEq] at kk
    simp [kk] at hk
    obtain ⟨o, r, n, ho, ko⟩ := A k p hk
    by_cases kp : KEq p pid
    · exfalso
      have e := Term.mapLookup_congr kp pids
      rw [ho] at e
      rcases own with h | ⟨o', r', n', h, ko'⟩
      · rw [h] at e; simp at e
      · rw [h] at e
        simp at e
        obtain ⟨rfl, -, -⟩ := e
        exact kk (keq_trans (keq_symm ko) ko')
    · simp only [KEq] at kp
      exact ⟨o, r, n, by simp [kp, ho], ko⟩

theorem agree_after {E ids pids : List (Term × Term)} (A : Agree ids pids) (id pid reaper inst : Term)
    (own : Term.mapLookup pids pid = none ∨ Owns pids id pid) :
    «agree?/1» (.map (Put E id pid reaper inst ids pids)) = .ok (.atom "true") :=
  agree_true (by simp [Put]) (by simp [Put]) (agree_put A id pid reaper inst own)

theorem t_register_agrees (reg id pid reaper inst : Term) (_cr : Term.Canonical reg)
    (requires : «register_agrees:requires/5» reg id pid reaper inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «register_agrees:ensures/5» Erlang.program.fun_table depth reg id pid reaper inst = .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨h0, hown⟩ := andAlso_true requires
  obtain ⟨h1, hag⟩ := andAlso_true h0
  obtain ⟨h2, he⟩ := andAlso_true h1
  obtain ⟨hr, ha⟩ := andAlso_true h2
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  obtain ⟨xs, hxs, hadm⟩ := adm_of R id inst ha
  have A := agree_of R hag
  have own := own_of R id pid hown
  have hreg := reg_admitted d R id pid reaper inst xs hxs hadm
  have R0 := R
  obtain ⟨li, lp, lr, la, lm⟩ := R0
  simp only [«peer_entry?/2», Term.getMapKeys_single, li, get2] at he
  simp [get2] at he
  generalize hw : (Term.mapLookup ids id).getD (.atom "nil") = w at he
  by_cases hc : ∃ a, w = .pid a ∧ pid ≠ .pid a
  · obtain ⟨a, rfl, hne⟩ := hc
    rcases entry_of es pids _ lp he with hp | ⟨i, r, oi, hp⟩
    · have hput := put_keep d R id pid reaper inst a hw hne _ _ (.inl ⟨hp, rfl, rfl⟩) (.inl rfl)
      simp [«register_agrees:ensures/5», hreg, hput, «agrees_after?/1», agree_after A id pid reaper inst own]
    · by_cases hk : oi = .atom "nil" ∨ Term.compareExact (Term.fuel oi inst) oi inst = .eq
      · have hput := put_keep d R id pid reaper inst a hw hne r oi (.inr ⟨i, hp⟩) hk
        simp [«register_agrees:ensures/5», hreg, hput, «agrees_after?/1», agree_after A id pid reaper inst own]
      · simp only [not_or] at hk
        have hput := put_retire d R id pid reaper inst a hw hne i r oi hp hk.1 hk.2 xs hxs
        simp [«register_agrees:ensures/5», hreg, hput, «agrees_after?/1», agree_after A id pid reaper inst own]
  · have hw' : ∀ a, (Term.mapLookup ids id).getD (.atom "nil") = .pid a → pid = .pid a := by
      intro a h
      rw [hw] at h
      subst h
      exact Classical.byContradiction fun hn => hc ⟨a, rfl, hn⟩
    have hput := put_none d R id pid reaper inst hw'
    simp [«register_agrees:ensures/5», hreg, hput, «agrees_after?/1», agree_after A id pid reaper inst own]

/-- An id whose pid is the one going is the id pids stored for it. -/
theorem going_id {ids pids : List (Term × Term)} (A : Agree ids pids) {pid i r n k p : Term}
    (hp : (Term.mapLookup pids pid = none ∧ i = .atom "nil") ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n]))
    (hk : Term.mapLookup ids k = some p) (kp : KEq p pid) :
    KEq i k ∧ Term.mapLookup ids i = some p := by
  obtain ⟨o, r', n', ho, ko⟩ := A k p hk
  have e := Term.mapLookup_congr kp pids
  rw [ho] at e
  rcases hp with ⟨h, -⟩ | h
  · rw [h] at e; simp at e
  · rw [h] at e
    simp at e
    obtain ⟨rfl, -, -⟩ := e
    refine ⟨ko, ?_⟩
    rw [Term.mapLookup_congr ko ids, hk]

theorem agree_down_keep {ids pids : List (Term × Term)} (A : Agree ids pids) {pid i r n : Term}
    (hp : (Term.mapLookup pids pid = none ∧ i = .atom "nil") ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n]))
    (hq : ¬ Term.compareExact (Term.fuel ((Term.mapLookup ids i).getD (.atom "nil")) pid)
      ((Term.mapLookup ids i).getD (.atom "nil")) pid = .eq) :
    Agree ids (pids.filter fun e => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq)) := by
  intro k p hk
  obtain ⟨o, r', n', ho, ko⟩ := A k p hk
  by_cases kp : KEq p pid
  · obtain ⟨-, hi⟩ := going_id A hp hk kp
    simp [hi] at hq
    exact absurd kp hq
  · simp only [KEq] at kp
    exact ⟨o, r', n', by rw [Term.mapLookup_filter]; simp [kp, ho], ko⟩

theorem agree_down_remove {ids pids : List (Term × Term)} (A : Agree ids pids) {pid i r n : Term}
    (hp : (Term.mapLookup pids pid = none ∧ i = .atom "nil") ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n])) :
    Agree (ids.filter fun e => !decide (Term.compareExact (Term.fuel i e.1) i e.1 = .eq))
      (pids.filter fun e => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq)) := by
  intro k p hk
  rw [Term.mapLookup_filter] at hk
  by_cases ki : KEq k i
  · simp only [KEq] at ki; simp [ki] at hk
  · simp only [KEq] at ki
    simp [ki] at hk
    obtain ⟨o, r', n', ho, ko⟩ := A k p hk
    by_cases kp : KEq p pid
    · obtain ⟨ik, -⟩ := going_id A hp hk kp
      exact absurd (keq_symm ik) ki
    · simp only [KEq] at kp
      exact ⟨o, r', n', by rw [Term.mapLookup_filter]; simp [kp, ho], ko⟩

theorem t_down_agrees (reg pid : Term) (_cr : Term.Canonical reg)
    (requires : «down_agrees:requires/2» reg pid = .ok Term.true) :
    «down_agrees:ensures/2» reg pid = .ok Term.true := by
  obtain ⟨h1, hag⟩ := andAlso_true requires
  obtain ⟨hr, he⟩ := andAlso_true h1
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  have A := agree_of R hag
  obtain ⟨li, lp, lr, la, lm⟩ := R
  have hp : ∃ i r n, (Term.mapLookup pids pid = none ∧ i = Term.atom "nil" ∧ r = Term.atom "nil" ∧ n = Term.atom "nil")
      ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n]) := by
    rcases entry_of es pids pid lp he with h | ⟨i, r, n, h⟩
    · exact ⟨_, _, _, .inl ⟨h, rfl, rfl, rfl⟩⟩
    · exact ⟨i, r, n, .inr h⟩
  obtain ⟨i, r, n, hp⟩ := hp
  have hp' : (Term.mapLookup pids pid = none ∧ i = .atom "nil") ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n]) := by
    rcases hp with ⟨h, h2, -⟩ | h
    · exact .inl ⟨h, h2⟩
    · exact .inr h
  have pop : Elixir.Map.«pop/3» (.map pids) pid (.tuple #[.atom "nil", .atom "nil", .atom "nil"]) =
      .ok (.tuple #[.tuple #[i, r, n], .map (pids.filter fun e => !Term.equalExact (Term.fuel pid e.1) pid e.1)]) := by
    rcases hp with ⟨h, rfl, rfl, rfl⟩ | h
    · simp [Elixir.Map.«pop/3», Erlang.maps.«take/2», h]
      exact (filter_self h).symm
    · simp [Elixir.Map.«pop/3», Erlang.maps.«take/2», h]
  clear hp
  by_cases hq : Term.compareExact (Term.fuel ((Term.mapLookup ids i).getD (.atom "nil")) pid)
      ((Term.mapLookup ids i).getD (.atom "nil")) pid = .eq
  · have A' := agree_down_remove A hp'
    have key : ∀ T, Term.mapLookup T (.atom "ids") = some (.map (ids.filter fun e =>
        !decide (Term.compareExact (Term.fuel i e.1) i e.1 = .eq))) →
        Term.mapLookup T (.atom "pids") = some (.map (pids.filter fun e =>
        !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq))) →
        «agree?/1» (.map T) = .ok (.atom "true") := fun T h1 h2 => agree_true h1 h2 A'
    cases hb : (Term.mapLookup ret i).isSome <;> cases hl : (Term.mapLookup ids i).isSome <;>
    simp [«down_agrees:ensures/2», Elixir.Hermetic.Listener.Registry.«down/2», Term.getMapKeys_single, li, lp, lr, la, lm,
      pop, get2, Erlang.erlang.«element/2», Erlang.erlang.«=:=/2», hq, hb, hl, Term.true, Term.false, remove_eq,
      Erlang.erlang.«is_map_key/2», filter_none, upd', Erlang.maps.«put/3», key]
  · have A' := agree_down_keep A hp' hq
    have key : ∀ T, Term.mapLookup T (.atom "ids") = some (.map ids) →
        Term.mapLookup T (.atom "pids") = some (.map (pids.filter fun e =>
        !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq))) →
        «agree?/1» (.map T) = .ok (.atom "true") := fun T h1 h2 => agree_true h1 h2 A'
    cases hl : (Term.mapLookup ids i).isSome <;>
    simp [«down_agrees:ensures/2», Elixir.Hermetic.Listener.Registry.«down/2», Term.getMapKeys_single, li, lp, lr, la, lm,
      pop, get2, Erlang.erlang.«element/2», Erlang.erlang.«=:=/2», hq, hl, Term.true, Term.false,
      Erlang.erlang.«is_map_key/2», upd', Erlang.maps.«put/3», key]

end Elixir.Hermetic.RegistryLawsTest
