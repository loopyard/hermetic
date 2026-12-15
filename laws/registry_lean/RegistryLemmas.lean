module

public import Lynx
public import Elixir.Hermetic.RegistryLawsTest
public import Erlang.program
public import MapLemmas

/-! Lemmas for the laws in `registry_laws_test.exs`. `Reg es ids pids ret away m`
says a map's entries `es` hold a registry whose four tables are the maps of
entries `ids`, `pids`, `ret` and `away`, and whose mark counter is `m`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.RegistryLawsTest
open Lynx

def Reg (es ids pids ret away : List (Term × Term)) (m : Int) : Prop :=
  Term.mapLookup es (.atom "ids") = some (.map ids) ∧
  Term.mapLookup es (.atom "pids") = some (.map pids) ∧
  Term.mapLookup es (.atom "retired") = some (.map ret) ∧
  Term.mapLookup es (.atom "away") = some (.map away) ∧
  Term.mapLookup es (.atom "marks") = some (.integer m)

theorem andAlso_true {a b : Except Exception Term} {bb : Bool}
    (h : Except.andAlso a b bb = .ok (.atom "true")) :
    a = .ok (.atom "true") ∧ b = .ok (.atom "true") := by
  rcases a with e | v
  · simp [Except.andAlso, bind, Except.bind] at h
  · simp only [Except.andAlso, bind, Except.bind] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp at h
    · simp at h

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

theorem map_of (x : Term) (h : Erlang.erlang.«is_map/1» x = .ok (.atom "true")) :
    ∃ es, x = .map es := by
  cases x <;> simp [Erlang.erlang.«is_map/1», Term.true, Term.false] at h ⊢

theorem int_of (x : Term) (h : Erlang.erlang.«is_integer/1» x = .ok (.atom "true")) :
    ∃ n : Int, x = .integer n := by
  cases x <;> simp [Erlang.erlang.«is_integer/1»] at h ⊢

theorem reg_shape (r : Term) (h : «registry?/1» r = .ok (.atom "true")) :
    ∃ es ids pids ret away m, r = .map es ∧ Reg es ids pids ret away m := by
  unfold «registry?/1» at h
  simp only at h
  split at h
  · rename_i away ids marks pids ret hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨-, la, li, lm, lp, lr, -⟩ := hl
    obtain ⟨g, -⟩ := guard_body h
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨g3, g⟩ := andAlso_true g
    obtain ⟨g4, g5⟩ := andAlso_true g
    obtain ⟨ids, rfl⟩ := map_of _ g1
    obtain ⟨pids, rfl⟩ := map_of _ g2
    obtain ⟨ret, rfl⟩ := map_of _ g3
    obtain ⟨away, rfl⟩ := map_of _ g4
    obtain ⟨m, rfl⟩ := int_of _ g5
    exact ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩
  · simp at h

theorem get3 (es : List (Term × Term)) (k d : Term) :
    Elixir.Map.«get/3» (.map es) k d = .ok ((Term.mapLookup es k).getD d) := by
  unfold Elixir.Map.«get/3»
  simp only [Term.getMapKeys_single]
  cases Term.mapLookup es k <;> rfl

theorem get2 (es : List (Term × Term)) (k : Term) :
    Elixir.Map.«get/2» (.map es) k = .ok ((Term.mapLookup es k).getD (.atom "nil")) := get3 es k _

theorem t_turned_away (reg id pid reaper inst : Term) (_cr : Term.Canonical reg)
    (requires : «turned_away:requires/5» reg id pid reaper inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «turned_away:ensures/5» Erlang.program.fun_table depth reg id pid reaper inst =
        .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  obtain ⟨hr, ht⟩ := andAlso_true requires
  obtain ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩ := reg_shape _ hr
  simp only [«turned_away?/3», «retired_of/2»] at ht
  obtain ⟨hn, hm⟩ := andAlso_true ht
  simp [Term.getMapKeys_single, lr, get3] at hm
  simp [Erlang.erlang.«=/=/2», Term.true, Term.false] at hn
  generalize hv : (Term.mapLookup ret id).getD Term.nil = v at hm
  have hl : Erlang.erlang.«is_list/1» v = .ok (.atom "true") := by
    cases v <;> simp [Erlang.lists.«member/2»] at hm ⊢ <;> rfl
  simp [«turned_away:ensures/5», Elixir.Hermetic.Listener.Registry.«register/5», Term.getMapKeys_single,
    lr, get3, hv, Elixir.Enum.«__in__/2», hm, hl, Erlang.erlang.«/=/2», hn, Term.true, Term.false]

theorem orElse_true {a b : Except Exception Term} {bb : Bool}
    (h : Except.orElse a b bb = .ok (.atom "true")) :
    a = .ok (.atom "true") ∨ (a = .ok (.atom "false") ∧ b = .ok (.atom "true")) := by
  rcases a with e | v
  · simp [Except.orElse, bind, Except.bind] at h
  · simp only [Except.orElse, bind, Except.bind] at h
    split at h
    · exact .inl rfl
    · exact .inr ⟨rfl, h⟩
    · simp at h

theorem remove_eq (k : Term) (ws : List (Term × Term)) :
    Erlang.maps.«remove/2» k (.map ws) =
      .ok (.map (ws.filter fun e => !Term.equalExact (Term.fuel k e.1) k e.1)) := rfl

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem upd' {es : List (Term × Term)} {k : Term} (x : Term) (h : (Term.mapLookup es k).isSome = true) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) := by
  cases hv : Term.mapLookup es k with
  | none => simp [hv] at h
  | some v => exact upd x hv

theorem atom_ne_int (s : String) (n : Int) :
    ¬ Term.compare (Term.fuel (.atom s) (.integer n)) (.atom s) (.integer n) = .eq := fun h => by
  have := Term.compare_eq_symm h
  simp at this

theorem t_forget_stays (reg id mark : Term) (_cr : Term.Canonical reg)
    (requires : «forget_stays:requires/3» reg id mark = .ok Term.true) :
    «forget_stays:ensures/3» reg id mark = .ok Term.true := by
  obtain ⟨hr, hs⟩ := andAlso_true requires
  obtain ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩ := reg_shape _ hr
  simp [«stays?/3», Term.getMapKeys_single, li, la, Erlang.erlang.«is_map_key/2», Erlang.maps.«find/2»] at hs
  cases hk : (Term.mapLookup ids id).isSome <;> cases hw : Term.mapLookup away id <;>
    simp_all [«forget_stays:ensures/3», Elixir.Hermetic.Listener.Registry.«forget/3», Term.getMapKeys_single,
      Erlang.erlang.«is_map_key/2», Erlang.maps.«find/2», Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2»,
      Term.true, Term.false]

theorem t_forget_forgets (reg id mark : Term) (_cr : Term.Canonical reg)
    (requires : «forget_forgets:requires/3» reg id mark = .ok Term.true) :
    «forget_forgets:ensures/3» reg id mark = .ok Term.true := by
  obtain ⟨h1, hm⟩ := andAlso_true requires
  obtain ⟨hr, hc⟩ := andAlso_true h1
  obtain ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩ := reg_shape _ hr
  simp [Term.getMapKeys_single, li, la, get2, Erlang.erlang.«is_map_key/2», Erlang.maps.«find/2»] at hc hm
  cases hk : (Term.mapLookup ids id).isSome
  · simp [«forget_forgets:ensures/3», Elixir.Hermetic.Listener.Registry.«forget/3», Term.getMapKeys_single, li, la,
      lr, Erlang.erlang.«is_map_key/2», Erlang.maps.«find/2», hk, hm, Term.true, Term.false, remove_eq, upd _ lr]
    rw [upd (v := .map away) _ (by simp [la])]
    simp
  · simp [hk, Erlang.erlang.«not/1», Term.true, Term.false] at hc

theorem filter_none (k : Term) (ws : List (Term × Term)) :
    Term.mapLookup (ws.filter fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq)) k = none := by
  apply lookup_none
  intro x mx
  simp only [List.mem_filter, Term.equalExact_eq_decide, Bool.not_eq_eq_eq_not, Bool.not_true,
    decide_eq_false_iff_not] at mx
  exact mx.2

/-- What `entry?/2` allows: pid is not in pids, or holds a triple. -/
theorem entry_of (es pids : List (Term × Term)) (pid : Term)
    (lp : Term.mapLookup es (.atom "pids") = some (.map pids))
    (h : «entry?/2» (.map es) pid = .ok (.atom "true")) :
    Term.mapLookup pids pid = none ∨ ∃ i r n, Term.mapLookup pids pid = some (.tuple #[i, r, n]) := by
  simp [«entry?/2», Term.getMapKeys_single, lp, Erlang.maps.«find/2»] at h
  cases hp : Term.mapLookup pids pid with
  | none => exact .inl rfl
  | some v =>
    simp [hp] at h
    split at h
    next heq => simp at heq
    next a b c heq =>
      simp at heq
      exact .inr ⟨a, b, c, by rw [heq]⟩
    next => simp at h

theorem filter_self {k : Term} {ws : List (Term × Term)} (h : Term.mapLookup ws k = none) :
    (ws.filter fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq)) = ws := by
  apply List.filter_eq_self.mpr
  intro e m
  simp only [Term.mapLookup, Option.map_eq_none_iff, List.find?_eq_none] at h
  simpa using h e m

theorem t_down_keeps (reg pid : Term) (_cr : Term.Canonical reg)
    (requires : «down_keeps:requires/2» reg pid = .ok Term.true) :
    «down_keeps:ensures/2» reg pid = .ok Term.true := by
  obtain ⟨hr, he⟩ := andAlso_true requires
  obtain ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩ := reg_shape _ hr
  have hp : ∃ i r n, Term.mapLookup pids pid = none ∧ i = Term.atom "nil" ∧ r = Term.atom "nil" ∧ n = Term.atom "nil"
      ∨ Term.mapLookup pids pid = some (.tuple #[i, r, n]) := by
    rcases entry_of es pids pid lp he with h | ⟨i, r, n, h⟩
    · exact ⟨_, _, _, .inl ⟨h, rfl, rfl, rfl⟩⟩
    · exact ⟨i, r, n, .inr h⟩
  obtain ⟨i, r, n, hp⟩ := hp
  have pop : Elixir.Map.«pop/3» (.map pids) pid (.tuple #[.atom "nil", .atom "nil", .atom "nil"]) =
      .ok (.tuple #[.tuple #[i, r, n], .map (pids.filter fun e => !Term.equalExact (Term.fuel pid e.1) pid e.1)]) := by
    rcases hp with ⟨h, rfl, rfl, rfl⟩ | h
    · simp [Elixir.Map.«pop/3», Erlang.maps.«take/2», h]
      exact (filter_self h).symm
    · simp [Elixir.Map.«pop/3», Erlang.maps.«take/2», h]
  have get : Elixir.Map.«get/3» (.map pids) pid (.tuple #[.atom "nil", .atom "nil", .atom "nil"]) =
      .ok (.tuple #[i, r, n]) := by
    rcases hp with ⟨h, rfl, rfl, rfl⟩ | h <;> simp [get3, h]
  clear hp
  simp [«down_keeps:ensures/2», Elixir.Hermetic.Listener.Registry.«down/2», «down_ok?/3», Term.getMapKeys_single, li, lp, lr, la, lm,
    pop, get, get2, Erlang.erlang.«element/2»]
  generalize hw : (Term.mapLookup ids i).getD (Term.atom "nil") = w
  by_cases hq : Term.compareExact (Term.fuel w pid) w pid = .eq <;>
  cases hl : (Term.mapLookup ids i).isSome <;>
  cases hb : (Term.mapLookup ret i).isSome <;>
  simp [Erlang.erlang.«=:=/2», hq, hl, hb, Term.true, Term.false, remove_eq, Erlang.erlang.«is_map_key/2», filter_none,
    upd', li, lp, lr, la, lm, Term.getMapKeys_single, Erlang.maps.«put/3»]
  all_goals done

theorem compare_eq_pid (x : Term) (a : PID) :
    Term.compare (Term.fuel x (.pid a)) x (.pid a) = .eq ↔ x = .pid a := by
  cases x <;> rw [Term.compare_step] <;> simp [Term.Compare.compareStep]

theorem compareExact_eq_pid (x : Term) (a : PID) :
    Term.compareExact (Term.fuel x (.pid a)) x (.pid a) = .eq ↔ x = .pid a := by
  cases x <;> rw [Term.compareExact_step] <;> simp [Term.Compare.compareStep]

theorem pid_compare_eq (x : Term) (a : PID) :
    Term.compare (Term.fuel (.pid a) x) (.pid a) x = .eq ↔ x = .pid a := by
  constructor
  · intro h; exact (compare_eq_pid x a).mp (Term.compare_eq_symm h)
  · rintro rfl; simp

theorem pid_compareExact_eq (x : Term) (a : PID) :
    Term.compareExact (Term.fuel (.pid a) x) (.pid a) x = .eq ↔ x = .pid a := by
  constructor
  · intro h; exact (compareExact_eq_pid x a).mp (Term.compareExact_eq_symm h)
  · rintro rfl; simp

theorem proper_of : ∀ (v : Term), «proper?/1» v = .ok (.atom "true") → ∃ xs, v = Term.list xs
  | .nil, _ => ⟨[], rfl⟩
  | .cons a b, h => by
    obtain ⟨xs, rfl⟩ := proper_of b (by simpa [«proper?/1»] using h)
    exact ⟨a :: xs, rfl⟩
  | .integer _, h | .float _, h | .atom _, h | .reference _, h | .function _ _ _ _ _, h | .pid _, h
  | .tuple _, h | .map _, h | .bitstring _ _ _, h => by simp [«proper?/1»] at h

theorem take_list (xs : List Term) : ∀ (n : Nat),
    Elixir.Enum.«take_list/2» (Term.list xs) (.integer n) = .ok (Term.list (xs.take n)) := by
  induction xs with
  | nil =>
    intro n
    rw [Elixir.Enum.«take_list/2».eq_def]
    split <;> simp_all [Term.list]
  | cons x xs ih =>
    intro n
    cases n with
    | zero =>
      rw [Elixir.Enum.«take_list/2».eq_def]
      split <;> simp_all [Term.list]
    | succ n =>
      rw [Elixir.Enum.«take_list/2».eq_def]
      have := ih n
      split <;> simp_all [Term.list]
      all_goals first | omega | skip

theorem take16 (d : Dispatcher) (xs : List Term) :
    Elixir.Enum.«take/2» d (Term.list xs) (.integer 16) = .ok (Term.list (xs.take 16)) := by
  have := take_list xs 16
  simp at this
  simp [Elixir.Enum.«take/2», this]

/-- The registry after `put/5` stored pid under id, from entries `es`. -/
def Put (es : List (Term × Term)) (id pid reaper inst : Term) (ids pids : List (Term × Term)) :
    List (Term × Term) :=
  Term.mapPut (.atom "pids") (.map (Term.mapPut pid (.tuple #[id, reaper, inst]) pids))
    (Term.mapPut (.atom "ids") (.map (Term.mapPut id pid ids)) es)

/-- A run that is not turned away: register/5 goes on to put/5. -/
theorem reg_admitted (d : Dispatcher) {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (id pid reaper inst : Term) (xs : List Term) (hxs : (Term.mapLookup ret id).getD .nil = Term.list xs)
    (hadm : inst = .atom "nil" ∨ ∀ x ∈ xs, ¬ Term.compareExact (Term.fuel x inst) x inst = .eq) :
    Elixir.Hermetic.Listener.Registry.«register/5» d (.map es) id pid reaper inst =
      Elixir.Hermetic.Listener.Registry.«put/5» d (.map es) id pid reaper inst := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  rcases hadm with rfl | hadm
  · simp [Elixir.Hermetic.Listener.Registry.«register/5», Erlang.erlang.«/=/2», Term.true, Term.false]
  · simp [Elixir.Hermetic.Listener.Registry.«register/5», Term.getMapKeys_single, lr, get3, hxs,
      Elixir.Enum.«__in__/2», Term.true, Term.false]
    have hn : ¬ ∃ x, x ∈ xs ∧ Term.compareExact (Term.fuel x inst) x inst = .eq := fun ⟨x, m, h⟩ => hadm x m h
    by_cases hi : inst = .atom "nil" <;> simp [hn, hi, Erlang.erlang.«/=/2»]

theorem put_none (d : Dispatcher) {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (id pid reaper inst : Term) (hw : ∀ a, (Term.mapLookup ids id).getD (.atom "nil") = .pid a → pid = .pid a) :
    Elixir.Hermetic.Listener.Registry.«put/5» d (.map es) id pid reaper inst =
      .ok (.tuple #[.atom "ok", .map (Put es id pid reaper inst ids pids), Term.list [.tuple #[.atom "monitor", pid]]]) := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  generalize hv : (Term.mapLookup ids id).getD (.atom "nil") = w at hw
  have hg : Except.andAlso (Erlang.erlang.«is_pid/1» w) (Erlang.erlang.«/=/2» w pid) = .ok (.atom "false") := by
    cases w with
    | pid a =>
      obtain rfl := hw a rfl
      simp [Erlang.erlang.«/=/2», Term.true, Term.false]
    | _ => simp [Term.true, Term.false, Except.andAlso, bind, Except.bind]
  simp [Elixir.Hermetic.Listener.Registry.«put/5», Term.getMapKeys_single, li, lp, get2, upd', Erlang.maps.«put/3», Put, hv,
    hg, Erlang.erlang.«++/2»]

theorem put_keep (d : Dispatcher) {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (id pid reaper inst : Term) (a : PID) (hw : (Term.mapLookup ids id).getD (.atom "nil") = .pid a) (hne : pid ≠ .pid a)
    (r oi : Term) (hp : (Term.mapLookup pids (.pid a) = none ∧ r = .atom "nil" ∧ oi = .atom "nil") ∨
      ∃ i, Term.mapLookup pids (.pid a) = some (.tuple #[i, r, oi]))
    (hk : oi = .atom "nil" ∨ Term.compareExact (Term.fuel oi inst) oi inst = .eq) :
    Elixir.Hermetic.Listener.Registry.«put/5» d (.map es) id pid reaper inst =
      .ok (.tuple #[.atom "ok", .map (Put es id pid reaper inst ids pids),
        Term.list [.tuple #[.atom "replace", .pid a, r], .tuple #[.atom "monitor", pid]]]) := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  have hg : Erlang.erlang.«/=/2» (.pid a) pid = .ok (.atom "true") := by
    simp [Erlang.erlang.«/=/2», pid_compare_eq, hne, Term.true, Term.false]
  have hr : Elixir.Hermetic.Listener.Registry.«retire/4» d (.map es) id inst oi = .ok (.map es) := by
    rcases hk with rfl | hk
    · by_cases he : Term.compareExact (Term.fuel (.atom "nil") inst) (.atom "nil") inst = .eq <;>
        simp [Elixir.Hermetic.Listener.Registry.«retire/4», Erlang.erlang.«=:=/2», he, Term.true, Term.false]
    · simp [Elixir.Hermetic.Listener.Registry.«retire/4», Erlang.erlang.«=:=/2», hk, Term.true, Term.false]
  rcases hp with ⟨h, rfl, rfl⟩ | ⟨i, h⟩ <;>
  simp [Elixir.Hermetic.Listener.Registry.«put/5», Term.getMapKeys_single, li, lp, get2, upd', Erlang.maps.«put/3», Put, hw,
    hg, h, hr, Erlang.erlang.«++/2», Term.list]

/-- The retired runs after old instance `oi` is retired under id. -/
def Ret (oi : Term) (xs : List Term) : Term := Term.list ((oi :: xs).take 16)

theorem put_retire (d : Dispatcher) {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (id pid reaper inst : Term) (a : PID) (hw : (Term.mapLookup ids id).getD (.atom "nil") = .pid a) (hne : pid ≠ .pid a)
    (i r oi : Term) (hp : Term.mapLookup pids (.pid a) = some (.tuple #[i, r, oi]))
    (hn : oi ≠ .atom "nil") (hk : ¬ Term.compareExact (Term.fuel oi inst) oi inst = .eq)
    (xs : List Term) (hxs : (Term.mapLookup ret id).getD .nil = Term.list xs) :
    Elixir.Hermetic.Listener.Registry.«put/5» d (.map es) id pid reaper inst =
      .ok (.tuple #[.atom "ok",
        .map (Put (Term.mapPut (.atom "retired") (.map (Term.mapPut id (Ret oi xs) ret)) es) id pid reaper inst ids pids),
        Term.list [.tuple #[.atom "replace", .pid a, r], .tuple #[.atom "monitor", pid]]]) := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  have hg : Erlang.erlang.«/=/2» (.pid a) pid = .ok (.atom "true") := by
    simp [Erlang.erlang.«/=/2», pid_compare_eq, hne, Term.true, Term.false]
  have hr : Elixir.Hermetic.Listener.Registry.«retire/4» d (.map es) id inst oi =
      .ok (.map (Term.mapPut (.atom "retired") (.map (Term.mapPut id (Ret oi xs) ret)) es)) := by
    have t : Elixir.Enum.«take/2» d (.cons oi (Term.list xs)) (.integer 16) = .ok (Ret oi xs) := take16 d (oi :: xs)
    simp [Elixir.Hermetic.Listener.Registry.«retire/4», Erlang.erlang.«=:=/2», hk, hn, Term.true, Term.false,
      Term.getMapKeys_single, lr, get3, hxs, Erlang.maps.«put/3», upd _ lr, t]
  simp [Elixir.Hermetic.Listener.Registry.«put/5», Term.getMapKeys_single, li, lp, get2, upd', Erlang.maps.«put/3», Put, hw,
    hg, hp, hr, Erlang.erlang.«++/2», Term.list]

theorem adm_of {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m) (id inst : Term)
    (h : «admitted?/3» (.map es) id inst = .ok (.atom "true")) :
    ∃ xs, (Term.mapLookup ret id).getD .nil = Term.list xs ∧
      (inst = .atom "nil" ∨ ∀ x ∈ xs, ¬ Term.compareExact (Term.fuel x inst) x inst = .eq) := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  simp only [«admitted?/3», «retired_of/2», «turned_away?/3», Term.getMapKeys_single, lr, get3] at h
  simp [get3] at h
  obtain ⟨hp, hn⟩ := h
  obtain ⟨xs, hx⟩ := proper_of _ hp
  refine ⟨xs, hx, ?_⟩
  rw [hx] at hn
  by_cases hi : inst = .atom "nil"
  · exact .inl hi
  · right
    intro x mx hc
    simp [Erlang.erlang.«=/=/2», hi, Term.true, Term.false, Erlang.erlang.«not/1»] at hn
    have he : ∃ x, x ∈ xs ∧ Term.compareExact (Term.fuel x inst) x inst = .eq := ⟨x, mx, hc⟩
    simp [he] at hn

theorem t_newest_wins (reg id pid reaper inst : Term) (_cr : Term.Canonical reg)
    (requires : «newest_wins:requires/5» reg id pid reaper inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «newest_wins:ensures/5» Erlang.program.fun_table depth reg id pid reaper inst = .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨h1, he⟩ := andAlso_true requires
  obtain ⟨hr, ha⟩ := andAlso_true h1
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  obtain ⟨xs, hxs, hadm⟩ := adm_of R id inst ha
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
      simp [«newest_wins:ensures/5», hreg, hput, «newest_ok?/6», «effects_ok?/4», Put, Term.getMapKeys_single, li, lp, la, lm, 
          Elixir.Hermetic.Listener.Registry.«whereis/2», Erlang.erlang.«map_get/2», «reaper_of/2», Erlang.erlang.«=/=/2»,
          pid_compareExact_eq, hne, Erlang.erlang.«=:=/2», Term.true, Term.false,
          get2, hw, hp]
    · by_cases hk : oi = .atom "nil" ∨ Term.compareExact (Term.fuel oi inst) oi inst = .eq
      · have hput := put_keep d R id pid reaper inst a hw hne r oi (.inr ⟨i, hp⟩) hk
        simp [«newest_wins:ensures/5», hreg, hput, «newest_ok?/6», «effects_ok?/4», Put, Term.getMapKeys_single, li, lp, la, lm, 
          Elixir.Hermetic.Listener.Registry.«whereis/2», Erlang.erlang.«map_get/2», «reaper_of/2», Erlang.erlang.«=/=/2»,
          pid_compareExact_eq, hne, Erlang.erlang.«=:=/2», Term.true, Term.false,
            get2, hw, hp]
      · simp only [not_or] at hk
        have hput := put_retire d R id pid reaper inst a hw hne i r oi hp hk.1 hk.2 xs hxs
        simp [«newest_wins:ensures/5», hreg, hput, «newest_ok?/6», «effects_ok?/4», Put, Term.getMapKeys_single, li, lp, la, lm, 
          Elixir.Hermetic.Listener.Registry.«whereis/2», Erlang.erlang.«map_get/2», «reaper_of/2», Erlang.erlang.«=/=/2»,
          pid_compareExact_eq, hne, Erlang.erlang.«=:=/2», Term.true, Term.false,
            get2, hw, hp]
  · have hw' : ∀ a, (Term.mapLookup ids id).getD (.atom "nil") = .pid a → pid = .pid a := by
      intro a h
      rw [hw] at h
      subst h
      exact Classical.byContradiction fun hn => hc ⟨a, rfl, hn⟩
    have hput := put_none d R id pid reaper inst hw'
    have hg : Except.andAlso (Erlang.erlang.«is_pid/1» w)
        (Except.ok (if Term.compareExact (Term.fuel w pid) w pid = .eq then Term.atom "false" else Term.atom "true")) =
        .ok (.atom "false") := by
      cases w with
      | pid a =>
        have : pid = .pid a := Classical.byContradiction fun hn => hc ⟨a, rfl, hn⟩
        subst this
        simp [Term.true, Term.false]
      | _ => simp [Term.true, Term.false, Except.andAlso, bind, Except.bind]
    simp [«newest_wins:ensures/5», hreg, hput, «newest_ok?/6», «effects_ok?/4», Put, Term.getMapKeys_single, li, lp, la, lm,
      Elixir.Hermetic.Listener.Registry.«whereis/2», Erlang.erlang.«map_get/2», «reaper_of/2», Erlang.erlang.«=/=/2»,
      Erlang.erlang.«=:=/2», Term.true, Term.false, get2, hw, hg]

theorem run_of {es ids pids ret away : List (Term × Term)} {m : Int} (R : Reg es ids pids ret away m)
    (id pid inst : Term) (h : «replaces_run?/4» (.map es) id pid inst = .ok (.atom "true")) :
    ∃ a i r oi, (Term.mapLookup ids id).getD (.atom "nil") = .pid a ∧ pid ≠ .pid a ∧
      Term.mapLookup pids (.pid a) = some (.tuple #[i, r, oi]) ∧ oi ≠ .atom "nil" ∧
      ¬ Term.compareExact (Term.fuel oi inst) oi inst = .eq := by
  obtain ⟨li, lp, lr, la, lm⟩ := R
  simp only [«replaces_run?/4», «instance_of/2», Term.getMapKeys_single, li, lp, get2] at h
  simp [get2] at h
  generalize hw : (Term.mapLookup ids id).getD (.atom "nil") = w at h
  cases w with
  | pid a =>
    generalize hu : (Term.mapLookup pids (.pid a)).getD (.atom "nil") = u at h
    rcases u with _ | _ | _ | _ | _ | _ | ⟨⟨_ | ⟨x, _ | ⟨y, _ | ⟨z, _ | ⟨q, rest⟩⟩⟩⟩⟩⟩ | _ | _ | _ | _
    all_goals simp [Erlang.erlang.«=/=/2», pid_compareExact_eq, Term.true, Term.false] at h
    obtain ⟨h1, h2, h3⟩ := h
    refine ⟨a, x, y, z, rfl, h1, ?_, h2, h3⟩
    cases hv : Term.mapLookup pids (.pid a) with
    | none => simp [hv] at hu
    | some v => simp [hv] at hu; rw [hu]
  | _ => simp [Term.true, Term.false] at h; revert h; split <;> simp

theorem reg_turned (d : Dispatcher) {E ret' : List (Term × Term)}
    (lr : Term.mapLookup E (.atom "retired") = some (.map ret')) (id p r oi : Term) (hn : oi ≠ .atom "nil")
    (hm : Erlang.lists.«member/2» oi ((Term.mapLookup ret' id).getD .nil) = .ok (.atom "true")) :
    Elixir.Hermetic.Listener.Registry.«register/5» d (.map E) id p r oi =
      .ok (.tuple #[.atom "error", .atom "replaced", .map E]) := by
  generalize hv : (Term.mapLookup ret' id).getD Term.nil = v at hm
  have hl : Erlang.erlang.«is_list/1» v = .ok (.atom "true") := by
    cases v <;> simp [Erlang.lists.«member/2»] at hm ⊢ <;> rfl
  simp [Elixir.Hermetic.Listener.Registry.«register/5», Term.getMapKeys_single,
    lr, get3, hv, Elixir.Enum.«__in__/2», hm, hl, Erlang.erlang.«/=/2», hn, Term.true, Term.false]

theorem t_replaced_remembered (reg id pid reaper inst pid2 reaper2 : Term) (_cr : Term.Canonical reg)
    (requires : «replaced_remembered:requires/7» reg id pid reaper inst pid2 reaper2 = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «replaced_remembered:ensures/7» Erlang.program.fun_table depth reg id pid reaper inst pid2 reaper2 =
        .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨h1, hrun⟩ := andAlso_true requires
  obtain ⟨hr, ha⟩ := andAlso_true h1
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  obtain ⟨xs, hxs, hadm⟩ := adm_of R id inst ha
  obtain ⟨a, i, r, oi, hw, hne, hp, hn, hk⟩ := run_of R id pid inst hrun
  have hreg := reg_admitted d R id pid reaper inst xs hxs hadm
  have hput := put_retire d R id pid reaper inst a hw hne i r oi hp hn hk xs hxs
  have R0 := R
  obtain ⟨li, lp, lr, la, lm⟩ := R0
  have t : Elixir.Enum.«take/2» d (.cons oi (Term.list xs)) (.integer 16) = .ok (Ret oi xs) := take16 d (oi :: xs)
  have ht := reg_turned d (E := Put (Term.mapPut (.atom "retired") (.map (Term.mapPut id (Ret oi xs) ret)) es) id pid reaper inst
      ids pids) (ret' := Term.mapPut id (Ret oi xs) ret) (by simp [Put]) id pid2 reaper2 oi hn
      (by simp [Ret, Term.list, Erlang.lists.«member/2»])
  have k1 : Term.mapLookup (Put (Term.mapPut (.atom "retired") (.map (Term.mapPut id (Ret oi xs) ret)) es) id pid reaper inst
      ids pids) (.atom "retired") = some (.map (Term.mapPut id (Ret oi xs) ret)) := by simp [Put]
  have k2 : Term.mapLookup (Put (Term.mapPut (.atom "retired") (.map (Term.mapPut id (Ret oi xs) ret)) es) id pid reaper inst
      ids pids) (.atom "ids") = some (.map (Term.mapPut id pid ids)) := by simp [Put]
  simp [«replaced_remembered:ensures/7», hreg, hput, k1, k2, «remembered_ok?/6», «instance_of/2», «retired_of/2»,
    Term.getMapKeys_single, li, lp, lr, get2, get3, hw, hp, hxs, t, ht, Erlang.maps.«put/3»,
    Elixir.Hermetic.Listener.Registry.«whereis/2», Erlang.erlang.«=:=/2», Term.true, Term.false]

theorem t_retired_kept (reg id pid reaper inst : Term) (_cr : Term.Canonical reg)
    (requires : «retired_kept:requires/5» reg id pid reaper inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «retired_kept:ensures/5» Erlang.program.fun_table depth reg id pid reaper inst = .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨h0, hnr⟩ := andAlso_true requires
  obtain ⟨h1, he⟩ := andAlso_true h0
  obtain ⟨hr, ha⟩ := andAlso_true h1
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  obtain ⟨xs, hxs, hadm⟩ := adm_of R id inst ha
  have hreg := reg_admitted d R id pid reaper inst xs hxs hadm
  have R0 := R
  obtain ⟨li, lp, lr, la, lm⟩ := R0
  have hrun : «replaces_run?/4» (.map es) id pid inst = .ok (.atom "false") := by
    revert hnr
    cases «replaces_run?/4» (.map es) id pid inst with
    | error e => simp [bind, Except.bind]
    | ok v => cases v <;> simp [Erlang.erlang.«not/1», bind, Except.bind] <;> split <;> simp_all [Term.true, Term.false]
  simp only [«peer_entry?/2», Term.getMapKeys_single, li, get2] at he
  simp [get2] at he
  have kp : ∀ E, Term.mapLookup (Put E id pid reaper inst ids pids) (.atom "retired") = Term.mapLookup E (.atom "retired") := by
    intro E; simp [Put]
  generalize hw : (Term.mapLookup ids id).getD (.atom "nil") = w at he
  by_cases hc : ∃ a, w = .pid a ∧ pid ≠ .pid a
  · obtain ⟨a, rfl, hne⟩ := hc
    rcases entry_of es pids _ lp he with hp | ⟨i, r, oi, hp⟩
    · have hput := put_keep d R id pid reaper inst a hw hne _ _ (.inl ⟨hp, rfl, rfl⟩) (.inl rfl)
      simp [«retired_kept:ensures/5», hreg, hput, «kept_ok?/2», kp, Term.getMapKeys_single, lr, Term.true, Term.false,
        Erlang.erlang.«=:=/2»]
    · by_cases hk : oi = .atom "nil" ∨ Term.compareExact (Term.fuel oi inst) oi inst = .eq
      · have hput := put_keep d R id pid reaper inst a hw hne r oi (.inr ⟨i, hp⟩) hk
        simp [«retired_kept:ensures/5», hreg, hput, «kept_ok?/2», kp, Term.getMapKeys_single, lr, Term.true, Term.false,
          Erlang.erlang.«=:=/2»]
      · exfalso
        simp only [not_or] at hk
        simp [«replaces_run?/4», «instance_of/2», Term.getMapKeys_single, li, lp, get2, hw, hp, Erlang.erlang.«=/=/2»,
          pid_compareExact_eq, hne, hk, Term.true, Term.false] at hrun
  · have hw' : ∀ a, (Term.mapLookup ids id).getD (.atom "nil") = .pid a → pid = .pid a := by
      intro a h
      rw [hw] at h
      subst h
      exact Classical.byContradiction fun hn => hc ⟨a, rfl, hn⟩
    have hput := put_none d R id pid reaper inst hw'
    simp [«retired_kept:ensures/5», hreg, hput, «kept_ok?/2», kp, Term.getMapKeys_single, lr, Term.true, Term.false,
      Erlang.erlang.«=:=/2»]

theorem t_check_turned_away (reg id inst : Term) (_cr : Term.Canonical reg)
    (requires : «check_turned_away:requires/3» reg id inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «check_turned_away:ensures/3» Erlang.program.fun_table depth reg id inst = .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨hr, ht⟩ := andAlso_true requires
  obtain ⟨es, ids, pids, ret, away, m, rfl, li, lp, lr, la, lm⟩ := reg_shape _ hr
  simp only [«turned_away?/3», «retired_of/2»] at ht
  obtain ⟨hn, hm⟩ := andAlso_true ht
  simp [Term.getMapKeys_single, lr, get3] at hm
  simp [Erlang.erlang.«=/=/2», Term.true, Term.false] at hn
  generalize hv : (Term.mapLookup ret id).getD Term.nil = v at hm
  have hl : Erlang.erlang.«is_list/1» v = .ok (.atom "true") := by
    cases v <;> simp [Erlang.lists.«member/2»] at hm ⊢ <;> rfl
  simp [«check_turned_away:ensures/3», Elixir.Hermetic.Listener.Registry.«check/3», Term.getMapKeys_single,
    lr, get3, hv, Elixir.Enum.«__in__/2», hm, hl, Erlang.erlang.«/=/2», hn, Term.true, Term.false]

theorem t_check_admits (reg id inst : Term) (_cr : Term.Canonical reg)
    (requires : «check_admits:requires/3» reg id inst = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «check_admits:ensures/3» Erlang.program.fun_table depth reg id inst = .ok Term.true := by
  refine ⟨0, fun depth _ => ?_⟩
  simp only [Lynx.apply_eq]
  generalize Dispatcher.ofTable Erlang.program.fun_table depth = d
  obtain ⟨hr, ha⟩ := andAlso_true requires
  obtain ⟨es, ids, pids, ret, away, m, rfl, R⟩ := reg_shape _ hr
  obtain ⟨xs, hxs, hadm⟩ := adm_of R id inst ha
  obtain ⟨li, lp, lr, la, lm⟩ := R
  rcases hadm with rfl | hadm
  · simp [«check_admits:ensures/3», Elixir.Hermetic.Listener.Registry.«check/3», Erlang.erlang.«/=/2», Term.true, Term.false]
  · have hn : ¬ ∃ x, x ∈ xs ∧ Term.compareExact (Term.fuel x inst) x inst = .eq := fun ⟨x, m, h⟩ => hadm x m h
    by_cases hi : inst = .atom "nil" <;>
      simp [«check_admits:ensures/3», Elixir.Hermetic.Listener.Registry.«check/3», Term.getMapKeys_single, lr, get3, hxs,
        Elixir.Enum.«__in__/2», Term.true, Term.false, hn, hi, Erlang.erlang.«/=/2»]

end Elixir.Hermetic.RegistryLawsTest
