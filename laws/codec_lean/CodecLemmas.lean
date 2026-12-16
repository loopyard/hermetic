module

public import Lynx
public import Elixir.Hermetic.CodecLawsTest
public import Erlang.program

/-! Lemmas for the law in `codec_laws_test.exs`. `D k` is the program's
dispatcher at call depth `k`; `IsBool r` says a computation returns `true` or
`false`, which is what "total" means for a predicate. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CodecLawsTest

open Lynx

abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k

def IsBool (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.atom "true") ∨ r = .ok (.atom "false")

theorem predicate_list_bool (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, IsBool (Lynx.Dispatcher.pure (D k) f #[x])) :
    IsBool (Elixir.Enum.«predicate_list/3» (D k) (Lynx.Term.list l) (.atom "true") f) := by
  induction l with
  | nil => simp [Elixir.Enum.«predicate_list/3», IsBool]
  | cons x xs ih =>
    have hx := h x (by simp)
    have ht := ih (fun y hy => h y (by simp [hy]))
    rcases hx with hx | hx
    · rw [Elixir.Enum.«predicate_list/3»]
      simp [hx, Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2»]
      exact ht
    · rw [Elixir.Enum.«predicate_list/3»]
      simp [hx, Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2», IsBool, Erlang.erlang.«not/1»]


theorem all_list_bool (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, IsBool (Lynx.Dispatcher.pure (D k) f #[x])) :
    IsBool (Elixir.Enum.«all?/2» (D k) (Lynx.Term.list l) f) := by
  have := predicate_list_bool k f l h
  cases l <;> simpa [Elixir.Enum.«all?/2»] using this

theorem list_reduce_all (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, IsBool (Lynx.Dispatcher.pure (D k) f #[x])) :
    Elixir.Enumerable.List.«reduce/3» (D (k + 1)) (Lynx.Term.list l)
        (.tuple #[.atom "cont", .atom "true"])
        (.function false "Elixir.Enum" "-all?/2-fun-0-" 2 #[f]) =
      .ok (.tuple #[.atom "done", .atom "true"]) ∨
    Elixir.Enumerable.List.«reduce/3» (D (k + 1)) (Lynx.Term.list l)
        (.tuple #[.atom "cont", .atom "true"])
        (.function false "Elixir.Enum" "-all?/2-fun-0-" 2 #[f]) =
      .ok (.tuple #[.atom "halted", .atom "false"]) := by
  induction l with
  | nil => simp [Elixir.Enumerable.List.«reduce/3»]
  | cons x xs ih =>
    have hx := h x (by simp)
    have ht := ih (fun y hy => h y (by simp [hy]))
    rcases hx with hx | hx
    · rw [Elixir.Enumerable.List.«reduce/3»]
      simp [hx, Elixir.Enum.«-all?/2-fun-0-/3», Lynx.Term.isMember]
      exact ht
    · rw [Elixir.Enumerable.List.«reduce/3»]
      simp [hx, Elixir.Enum.«-all?/2-fun-0-/3», Lynx.Term.isMember, Elixir.Enumerable.List.«reduce/3»]

theorem all_map_bool (k : Nat) (f : Lynx.Term) (entries : List (Lynx.Term × Lynx.Term))
    (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a)
    (h : ∀ p ∈ Lynx.Term.mapEntries entries,
      IsBool (Lynx.Dispatcher.pure (D k) f #[.tuple #[p.1, p.2]])) :
    IsBool (Elixir.Enum.«all?/2» (D (k + 1)) (.map entries) f) := by
  have red := list_reduce_all k f ((Lynx.Term.mapEntries entries).map fun e => .tuple #[e.1, e.2])
    (by intro x hx; simp at hx; obtain ⟨a, b, hab, rfl⟩ := hx; exact h (a, b) hab)
  have key : Lynx.Term.getMapKeys [.atom "__struct__"] (.map entries) =
      ((Lynx.Term.mapLookup entries (.atom "__struct__")).map fun s => [s]).getD [] := by
    simp [Lynx.Term.getMapKeys, Lynx.Term.mapLookup]
    cases (List.find? _ entries) <;> rfl
  have range : Lynx.Term.getMapKeys [.atom "__struct__", .atom "first", .atom "last", .atom "step"]
      (.map entries) = [] ∨ ∃ s rest, Lynx.Term.getMapKeys [.atom "__struct__", .atom "first", .atom "last", .atom "step"]
      (.map entries) = s :: rest ∧ ∀ a, s ≠ .atom a := by
    have hm : Lynx.Term.mapLookup entries (.atom "__struct__") =
        (entries.find? fun entry => Lynx.Term.equalExact (Lynx.Term.fuel (.atom "__struct__") entry.1)
          (.atom "__struct__") entry.1).map Prod.snd := rfl
    simp only [Lynx.Term.getMapKeys]
    rw [List.mapM_cons]
    generalize (List.mapM _ [Lynx.Term.atom "first", Lynx.Term.atom "last", Lynx.Term.atom "step"] : Option (List Lynx.Term)) = rest
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none => left; rw [hm] at hl; simp only [hl]; rfl
    | some s =>
      rw [hm] at hl
      simp only [hl]
      cases rest with
      | none => left; rfl
      | some rest => right; exact ⟨s, rest, rfl, nostruct s (by rw [hm]; exact hl)⟩
  rw [Elixir.Enum.«all?/2»]
  simp only [Erlang.erlang.«is_list/1», Lynx.Except.guard, Lynx.Except.tryWith]
  have impl : Elixir.Enumerable.«impl_for!/1» (.map entries) = .ok (.atom "Elixir.Enumerable.Map") := by
    simp only [Elixir.Enumerable.«impl_for!/1», Elixir.Enumerable.«impl_for/1», key]
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none => simp
    | some s =>
      have ns := nostruct s hl
      cases s <;> simp_all
  have body : (do
        let _10 ← pure (Lynx.Term.function false "Elixir.Enum" "-all?/2-fun-0-" 2 #[f])
        let _v_1 ← Elixir.Enumerable.«reduce/3» (D (k + 1)) (Lynx.Term.map entries)
          (Lynx.Term.tuple #[Lynx.Term.atom "cont", Lynx.Term.atom "true"]) _10
        Erlang.erlang.«element/2» (Lynx.Term.integer 2) _v_1 : Except Lynx.Exception Lynx.Term) =
      .ok (.atom "true") ∨ (do
        let _10 ← pure (Lynx.Term.function false "Elixir.Enum" "-all?/2-fun-0-" 2 #[f])
        let _v_1 ← Elixir.Enumerable.«reduce/3» (D (k + 1)) (Lynx.Term.map entries)
          (Lynx.Term.tuple #[Lynx.Term.atom "cont", Lynx.Term.atom "true"]) _10
        Erlang.erlang.«element/2» (Lynx.Term.integer 2) _v_1 : Except Lynx.Exception Lynx.Term) =
      .ok (.atom "false") := by
    simp only [Elixir.Enumerable.«reduce/3», impl, Elixir.Enumerable.Map.«reduce/3», Erlang.maps.«to_list/1»]
    rcases red with red | red <;> simp [red, Erlang.erlang.«element/2»]
  rcases range with range | ⟨s, rest, range, ns⟩
  · simp only [range]
    exact body
  · cases s <;> simp only [range] <;> first | exact body | exact absurd rfl (ns _)



/-- Finitely many eventual bounds have a common one. -/
theorem eventually_all {α : Type} (L : List α) (P : Nat → α → Prop)
    (h : ∀ p ∈ L, ∃ K, ∀ k, K ≤ k → P k p) : ∃ K, ∀ k, K ≤ k → ∀ p ∈ L, P k p := by
  induction L with
  | nil => exact ⟨0, fun _ _ p hp => by simp at hp⟩
  | cons a as ih =>
    obtain ⟨K1, h1⟩ := h a (by simp)
    obtain ⟨K2, h2⟩ := ih (fun p hp => h p (by simp [hp]))
    refine ⟨max K1 K2, fun k hk p hp => ?_⟩
    rcases List.mem_cons.mp hp with rfl | hp
    · exact h1 k (by omega)
    · exact h2 k (by omega) p hp

def PlainOK (v : Lynx.Term) : Prop :=
  ∀ d : Int, ∃ K, ∀ k, K ≤ k → IsBool (Elixir.Hermetic.Codec.«plain?/2» (D k) v (.integer d))

def ItemsOK (v : Lynx.Term) : Prop :=
  ∀ d : Int, ∃ K, ∀ k, K ≤ k → IsBool (Elixir.Hermetic.Codec.«plain_items?/2» (D k) v (.integer d))

theorem items_unfold (k : Nat) (v d : Lynx.Term) :
    Elixir.Hermetic.Codec.«plain_items?/2» (D (k + 1)) v d =
      match v with
      | Lynx.Term.nil => pure (Lynx.Term.atom "true")
      | Lynx.Term.cons x rest =>
        Lynx.Except.andAlso (Elixir.Hermetic.Codec.«plain?/2» (D k) x d)
          (Elixir.Hermetic.Codec.«plain_items?/2» (D k) rest d) true
      | _ => pure (Lynx.Term.atom "false") := by
  rw [Elixir.Hermetic.Codec.«plain_items?/2».eq_def]
  cases v <;> rfl

theorem items_ok_cons (x xs : Lynx.Term) (hx : PlainOK x) (hxs : ItemsOK xs) :
    ItemsOK (.cons x xs) := by
  intro d
  obtain ⟨K1, h1⟩ := hx d
  obtain ⟨K2, h2⟩ := hxs d
  refine ⟨max K1 K2 + 1, fun k hk => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
  rw [items_unfold]
  rcases h1 k (by omega) with e | e <;> simp only [e, Lynx.Except.andAlso, bind, Except.bind]
  · exact h2 k (by omega)
  · right; rfl

theorem items_ok_list (L : List Lynx.Term) (h : ∀ x ∈ L, PlainOK x) : ItemsOK (Lynx.Term.list L) := by
  induction L with
  | nil => intro d; exact ⟨1, fun k hk => by
      obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
      rw [items_unfold]; left; rfl⟩
  | cons x xs ih => exact items_ok_cons x (Lynx.Term.list xs) (h x (by simp)) (ih (fun y hy => h y (by simp [hy])))

theorem items_ok_other (v : Lynx.Term) (hn : v ≠ .nil) (hc : ∀ x xs, v ≠ .cons x xs) : ItemsOK v := by
  intro d; refine ⟨1, fun k hk => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
  rw [items_unfold]
  cases v <;> first | (right; rfl) | exact absurd rfl hn | exact absurd rfl (hc _ _)


theorem D_succ (k : Nat) : D (k + 1) = Lynx.Dispatcher.step Erlang.program.fun_table (some (D k)) false := rfl

theorem plain_scalar_int (n d : Int) (k : Nat) :
    IsBool (Elixir.Hermetic.Codec.«plain?/2» (D (k+1)) (.integer n) (.integer d)) := by
  rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
  simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]

theorem plain_pid (p : Lynx.PID) (d : Int) (k : Nat) :
    IsBool (Elixir.Hermetic.Codec.«plain?/2» (D (k+1)) (.pid p) (.integer d)) := by
  rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
  simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
  split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]


theorem plain_ok_and_items (v : Lynx.Term) : PlainOK v ∧ ItemsOK v := by
  induction v with
  | integer n =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
  | float n =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
  | atom n =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
  | reference n =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | pid n =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | function e m n a c _ =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | bitstring b l valid =>
    refine ⟨fun d => ⟨1, fun k hk => ?_⟩, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    rcases l with ⟨_ | l, hl⟩
    · simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step, Erlang.erlang.«is_binary/1»]
    · simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step, Erlang.erlang.«is_binary/1»]
      split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | nil =>
    refine ⟨fun d => ⟨2, fun k hk => ?_⟩, items_ok_list [] (by simp)⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    split
    · simp
    · simp [items_unfold]
  | cons x xs hx hxs =>
    have hc := items_ok_cons x xs hx.1 hxs.2
    refine ⟨fun d => ?_, hc⟩
    obtain ⟨K, hK⟩ := hc (d - 1)
    refine ⟨K + 1, fun k hk => ?_⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    split
    · simp
    · simpa [IsBool] using hK k (by omega)
  | tuple xs ih =>
    have hc := items_ok_list xs.toList (fun x hx => (ih x (by simpa using hx)).1)
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨K, hK⟩ := hc (d - 1)
    refine ⟨K + 1, fun k hk => ?_⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    split
    · simp
    · simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«tuple_to_list/1»] using hK k (by omega)
  | map entries ih =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    obtain ⟨K, hK⟩ := eventually_all (Lynx.Term.mapEntries entries)
      (fun k p => IsBool (Elixir.Hermetic.Codec.«plain?/2» (D k) p.1 (.integer (d - 1))) ∧
        IsBool (Elixir.Hermetic.Codec.«plain?/2» (D k) p.2 (.integer (d - 1))))
      (fun p hp => by
        have hm := ih p.1 p.2 (Lynx.Term.mem_of_mem_mapEntries hp)
        obtain ⟨K1, h1⟩ := hm.1.1 (d - 1)
        obtain ⟨K2, h2⟩ := hm.2.1 (d - 1)
        exact ⟨max K1 K2, fun k hk => ⟨h1 k (by omega), h2 k (by omega)⟩⟩)
    refine ⟨K + 3, fun k hk => ?_⟩
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse, D_succ, Lynx.Dispatcher.step]
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    have all : ∀ (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a),
        IsBool (Elixir.Enum.«all?/2» (D (k + 1)) (.map entries)
          (.function false "Elixir.Hermetic.Codec" "-plain?/2-fun-0-" 1 #[.integer d])) := by
      intro nostruct
      apply all_map_bool k _ entries nostruct
      intro p hp
      obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
      obtain ⟨h1, h2⟩ := hK k (by omega) p hp
      simp only [Erlang.program.«Elixir.Hermetic.Codec:-plain?/2-fun-0-/1».pure,
        Elixir.Hermetic.Codec.«-plain?/2-fun-0-/2»]
      rcases h1 with h1 | h1 <;> simp [Erlang.erlang.«-/2», h1, Lynx.Except.andAlso, IsBool] <;>
        rcases h2 with h2 | h2 <;> simp [h2]
    split
    · simp
    · simp only [Erlang.erlang.«is_list/1», Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2»,
        Erlang.erlang.«map_get/2»]
      cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
      | none =>
        have := all (by intro s hs; simp [hl] at hs)
        simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith] using this
      | some s =>
        cases s
        case atom a => simp [Lynx.Except.andAlso, Lynx.Except.tryWith, IsBool, Erlang.erlang.«not/1»]
        all_goals
          have := all (by intro s' hs'; simp [hl] at hs'; subst hs'; simp)
          simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«not/1»] using this


theorem t_plain_total (v : Lynx.Term) (depth : Lynx.Term)
    (requires : «plain_total:requires/2» v depth = Except.ok Lynx.Term.true) :
    ∃ bound : Nat,
      ∀ depth' : Nat,
        bound ≤ depth' →
          Lynx.apply «plain_total:ensures/2» Erlang.program.fun_table depth' v depth =
            Except.ok Lynx.Term.true := by
  cases depth <;> simp [«plain_total:requires/2»] at requires
  rename_i d
  obtain ⟨K, hK⟩ := (plain_ok_and_items v).1 d
  refine ⟨K, fun k hk => ?_⟩
  rcases hK k hk with h | h <;> simp [«plain_total:ensures/2», h]


end Elixir.Hermetic.CodecLawsTest
