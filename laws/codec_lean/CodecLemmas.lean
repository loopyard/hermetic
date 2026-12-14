module

public import Lynx
public import Elixir.Hermetic.CodecLawsTest
public import Erlang.program

/-! Lemmas for the laws in `codec_laws_test.exs`. `D k` is the program's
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

theorem t_binary_bound (n : Lynx.Term) (v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «binary_bound:requires/2» Erlang.program.fun_table depth n v =
              Except.ok Lynx.Term.true) :
    «binary_bound:ensures/2» n v = Except.ok Lynx.Term.true := by
  obtain ⟨bound, holds⟩ := requires
  have h := holds bound (Nat.le_refl _)
  simp [«binary_bound:requires/2», Elixir.Hermetic.Codec.«valid?/2», Elixir.Keyword.«get/3»,
    Erlang.lists.«keyfind/3»] at h
  cases v <;> simp_all [«binary_bound:ensures/2»]

theorem t_string_bound (n : Lynx.Term) (v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «string_bound:requires/2» Erlang.program.fun_table depth n v =
              Except.ok Lynx.Term.true) :
    «string_bound:ensures/2» n v = Except.ok Lynx.Term.true := by
  obtain ⟨bound, holds⟩ := requires
  have h := holds bound (Nat.le_refl _)
  simp [«string_bound:requires/2», Elixir.Hermetic.Codec.«valid?/2», Elixir.Keyword.«get/3»,
    Erlang.lists.«keyfind/3»] at h
  cases v <;> simp_all [«string_bound:ensures/2»]

theorem t_integer_bound (v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «integer_bound:requires/1» Erlang.program.fun_table depth v =
              Except.ok Lynx.Term.true) :
    «integer_bound:ensures/1» v = Except.ok Lynx.Term.true := by
  obtain ⟨bound, holds⟩ := requires
  have h := holds bound (Nat.le_refl _)
  simp [«integer_bound:requires/1», Elixir.Hermetic.Codec.«valid?/2», Elixir.Keyword.«get/3»,
    Erlang.lists.«keyfind/3»] at h
  cases v <;> simp_all [«integer_bound:ensures/1»]
  omega

theorem t_map_of_bound (key value n : Lynx.Term) (v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «map_of_bound:requires/4» Erlang.program.fun_table depth key value n v =
              Except.ok Lynx.Term.true) :
    «map_of_bound:ensures/4» key value n v = Except.ok Lynx.Term.true := by
  obtain ⟨bound, holds⟩ := requires
  have h := holds bound (Nat.le_refl _)
  simp [«map_of_bound:requires/4», Elixir.Hermetic.Codec.«valid?/2», Elixir.Keyword.«get/3»,
    Erlang.lists.«keyfind/3»] at h
  cases v <;> simp [«map_of_bound:ensures/4»] at h ⊢
  rename_i entries
  simp only [Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2», Erlang.erlang.«map_size/1»,
    Erlang.erlang.«=</2»] at h ⊢
  simp only [bind, Except.bind] at h ⊢
  split
  · rfl
  · rename_i c
    simp only [c] at h
    repeat' (first | split at h | simp_all [Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«not/1», Erlang.erlang.«is_atom/1»])




def optTerm (p : String × Int) : Lynx.Term := .tuple #[.atom p.1, .integer p.2]

theorem options_shape (o : Lynx.Term) (h : «options?/1» o = .ok (.atom "true")) :
    ∃ L : List (String × Int), o = Lynx.Term.list (L.map optTerm) := by
  induction o using «options?/1».induct
  · exact ⟨[], rfl⟩
  · rename_i o hn ih
    rw [«options?/1».eq_def] at h
    split at ih
    · rename_i k v rest
      simp only at h
      cases k <;> simp [Lynx.Except.andAlso, Erlang.erlang.«is_atom/1»] at h
      cases v <;> simp [Lynx.Except.andAlso, Erlang.erlang.«is_integer/1»] at h
      rename_i a n
      obtain ⟨L, rfl⟩ := ih h
      exact ⟨(a, n) :: L, rfl⟩
    · rename_i hno
      split at h
      · exact absurd rfl hn
      · simp only at h
        first
          | simp at h
          | (split at h
             · exact absurd rfl (hno _ _ _)
             · simp at h)


theorem is_list_list (l : List Lynx.Term) : Erlang.erlang.«is_list/1» (Lynx.Term.list l) = .ok (.atom "true") := by
  cases l <;> rfl

theorem keyfind_opts (key : String) (L : List (String × Int)) :
    Erlang.lists.«keyfind/3» (.atom key) (.integer 1) (Lynx.Term.list (L.map optTerm)) = .ok (.atom "false") ∨
    ∃ n : Int, Erlang.lists.«keyfind/3» (.atom key) (.integer 1) (Lynx.Term.list (L.map optTerm)) =
      .ok (.tuple #[.atom key, .integer n]) := by
  induction L with
  | nil => left; simp [Erlang.lists.«keyfind/3»]
  | cons p ps ih =>
    obtain ⟨a, n⟩ := p
    simp only [List.map, Lynx.Term.list, optTerm]
    rw [Erlang.lists.«keyfind/3»]
    by_cases e : a = key
    · subst e; right; exact ⟨n, by simp⟩
    · simp [e]
      exact ih

theorem keyword_get_int (opts : Lynx.Term) (h : «options?/1» opts = .ok (.atom "true"))
    (key : String) (default : Int) :
    ∃ n : Int, Elixir.Keyword.«get/3» opts (.atom key) (.integer default) = .ok (.integer n) := by
  obtain ⟨L, rfl⟩ := options_shape opts h
  rcases keyfind_opts key L with e | ⟨n, e⟩
  · refine ⟨default, ?_⟩
    rw [Elixir.Keyword.«get/3»]
    simp only [is_list_list, Erlang.erlang.«is_atom/1», Lynx.Except.andAlso, Lynx.Except.guard_eq]
    simp [e]
  · refine ⟨n, ?_⟩
    rw [Elixir.Keyword.«get/3»]
    simp only [is_list_list, Erlang.erlang.«is_atom/1», Lynx.Except.andAlso, Lynx.Except.guard_eq]
    simp [e]


def ValidOK (t : Lynx.Term) : Prop :=
  ∀ v, ∃ K, ∀ k, K ≤ k → IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) t v)

theorem items_valid_ok (t : Lynx.Term) (ht : ValidOK t) (v : Lynx.Term) :
    ∀ left : Int, ∃ K, ∀ k, K ≤ k → IsBool (Elixir.Hermetic.Codec.«items?/3» (D k) v t (.integer left)) := by
  induction v with
  | cons x xs _ ih =>
    intro left
    obtain ⟨K1, h1⟩ := ht x
    obtain ⟨K2, h2⟩ := ih (left - 1)
    refine ⟨max K1 K2, fun k hk => ?_⟩
    rw [Elixir.Hermetic.Codec.«items?/3».eq_def]
    simp only
    by_cases pos : 0 < left
    · simp [pos]
      rcases h1 k (by omega) with e | e <;> simp [e, Lynx.Except.andAlso]
      · simpa using h2 k (by omega)
      · simp [IsBool]
    · simp [pos, IsBool]
  | nil => intro left; exact ⟨0, fun k _ => by rw [Elixir.Hermetic.Codec.«items?/3».eq_def]; simp [IsBool]⟩
  | _ => intro left; exact ⟨0, fun k _ => by rw [Elixir.Hermetic.Codec.«items?/3».eq_def]; simp [IsBool]⟩


def JsonRes (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.atom "false") ∨ ∃ n : Int, r = .ok (.integer n)

def JsonOK (v : Lynx.Term) : Prop :=
  ∀ depth : Int, ∃ K, ∀ k, K ≤ k → ∀ left : Int,
    JsonRes (Elixir.Hermetic.Codec.«json/3» (D k) v (.integer left) (.integer depth))

theorem valid_utf8_bool (t : Lynx.Term) : IsBool (Elixir.String.«valid_utf8?/1» t) := by
  induction t using Elixir.String.«valid_utf8?/1».induct
  rename_i t ih
  rw [Elixir.String.«valid_utf8?/1».eq_def]
  cases hm : Lynx.Term.Bitstring.matchUtf8 t with
  | none =>
    simp only [Lynx.Term.Bitstring.extract_none]
    split <;> simp [IsBool]
  | some p =>
    obtain ⟨value, rest⟩ := p
    have := ih value rest hm
    simp only [Lynx.Term.Bitstring.extract_some]
    split
    · exact this
    · split <;> simp [IsBool]


theorem string_valid_bool (bytes : ByteArray) (valid : Lynx.Term.Bitstring.Valid bytes 0) :
    IsBool (Elixir.String.«valid?/1» (.bitstring bytes 0 valid)) := by
  have := valid_utf8_bool (.bitstring bytes 0 valid)
  have h8 : Lynx.Term.Bitstring.bitSize bytes 0 % 8 = 0 := by
    unfold Lynx.Term.Bitstring.bitSize; split <;> simp
  simpa [Elixir.String.«valid?/1», Elixir.String.«valid?/2», Lynx.Term.Bitstring.matchTail, h8] using this

macro "json_prelude" : tactic => `(tactic| (
  rw [Elixir.Hermetic.Codec.«json/3».eq_def]
  simp only
  by_cases hl : left ≤ 0
  · simp [hl, JsonRes]
  by_cases hd : depth < 0
  · simp [hl, hd, JsonRes]
  simp [hl, hd]))

def StepRes (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.tuple #[.atom "halt", .atom "false"]) ∨ ∃ m : Int, r = .ok (.tuple #[.atom "cont", .integer m])

def ReduceRes (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.tuple #[.atom "halted", .atom "false"]) ∨ ∃ m : Int, r = .ok (.tuple #[.atom "done", .integer m])

theorem list_reduce_json (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, ∀ n : Int, StepRes (Lynx.Dispatcher.pure (D k) f #[x, .integer n])) :
    ∀ n : Int, ReduceRes (Elixir.Enumerable.List.«reduce/3» (D k) (Lynx.Term.list l)
        (.tuple #[.atom "cont", .integer n]) f) := by
  induction l with
  | nil => intro n; right; exact ⟨n, by simp [Elixir.Enumerable.List.«reduce/3»]⟩
  | cons x xs ih =>
    intro n
    have ht := ih (fun y hy => h y (by simp [hy]))
    rcases h x (by simp) n with e | ⟨m, e⟩
    · rw [Elixir.Enumerable.List.«reduce/3»]
      left; simp [e, Elixir.Enumerable.List.«reduce/3»]
    · rw [Elixir.Enumerable.List.«reduce/3»]
      simp [e]
      exact ht m

theorem impl_for_map (entries : List (Lynx.Term × Lynx.Term))
    (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a) :
    Elixir.Enumerable.«impl_for!/1» (.map entries) = .ok (.atom "Elixir.Enumerable.Map") := by
  have key : Lynx.Term.getMapKeys [.atom "__struct__"] (.map entries) =
      ((Lynx.Term.mapLookup entries (.atom "__struct__")).map fun s => [s]).getD [] := by
    simp [Lynx.Term.getMapKeys, Lynx.Term.mapLookup]
    cases (List.find? _ entries) <;> rfl
  simp only [Elixir.Enumerable.«impl_for!/1», Elixir.Enumerable.«impl_for/1», key]
  cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
  | none => simp
  | some s =>
    have ns := nostruct s hl
    cases s <;> simp_all

theorem reduce_while_map (k : Nat) (f : Lynx.Term) (entries : List (Lynx.Term × Lynx.Term))
    (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a)
    (h : ∀ p ∈ Lynx.Term.mapEntries entries, ∀ n : Int,
      StepRes (Lynx.Dispatcher.pure (D k) f #[.tuple #[p.1, p.2], .integer n])) (n : Int) :
    JsonRes (Elixir.Enum.«reduce_while/3» (D k) (.map entries) (.integer n) f) := by
  have red := list_reduce_json k f ((Lynx.Term.mapEntries entries).map fun e => .tuple #[e.1, e.2])
    (by intro x hx; simp at hx; obtain ⟨a, b, hab, rfl⟩ := hx; exact h (a, b) hab) n
  simp only [Elixir.Enum.«reduce_while/3», Elixir.Enumerable.«reduce/3», impl_for_map entries nostruct,
    Elixir.Enumerable.Map.«reduce/3», Erlang.maps.«to_list/1»]
  rcases red with e | ⟨m, e⟩
  · simp [e, Erlang.erlang.«element/2», JsonRes]
  · simp [e, Erlang.erlang.«element/2», JsonRes]

theorem json_ok (v : Lynx.Term) : JsonOK v := by
  induction v with
  | integer n =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    split <;> (try split) <;> simp [JsonRes]
  | float n =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes]
  | atom n =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    unfold Erlang.erlang.«is_boolean/1»
    split <;> simp [JsonRes, Lynx.Except.orElse]
    simp only [Erlang.erlang.«==/2»]
    split <;> simp
  | reference n =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
    try (split <;> simp)
  | pid n =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
    try (split <;> simp)
  | function e m n a c _ =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
    try (split <;> simp)
  | tuple xs _ =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
    try (split <;> simp)
  | nil =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
    try (split <;> simp)
  | bitstring b l valid =>
    intro depth; refine ⟨0, fun k _ left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    split
    · rename_i bytes valid' h
      rcases string_valid_bool bytes valid' with e | e <;> simp [e, Lynx.Term.isMember, JsonRes]
    · simp [JsonRes, Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2»]
  | cons x xs hx hxs =>
    intro depth
    obtain ⟨K1, h1⟩ := hx (depth - 1)
    obtain ⟨K2, h2⟩ := hxs depth
    refine ⟨max K1 K2, fun k hk left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    rcases h1 k (by omega) left with e | ⟨n, e⟩
    · simp [e, JsonRes, Erlang.erlang.«==/2», Erlang.erlang.«/=/2»]
    · simp [e, Erlang.erlang.«==/2», Erlang.erlang.«/=/2»]
      cases xs
      all_goals simp [Erlang.erlang.«is_list/1», Lynx.Except.andAlso, JsonRes]
      all_goals exact h2 k (by omega) n
  | map entries ih =>
    intro depth
    obtain ⟨K, hK⟩ := eventually_all (Lynx.Term.mapEntries entries)
      (fun k p => ∀ left : Int,
        JsonRes (Elixir.Hermetic.Codec.«json/3» (D k) p.1 (.integer left) (.integer (depth - 1))) ∧
        JsonRes (Elixir.Hermetic.Codec.«json/3» (D k) p.2 (.integer left) (.integer (depth - 1))))
      (fun p hp => by
        have hm := ih p.1 p.2 (Lynx.Term.mem_of_mem_mapEntries hp)
        obtain ⟨K1, h1⟩ := hm.1 (depth - 1)
        obtain ⟨K2, h2⟩ := hm.2 (depth - 1)
        exact ⟨max K1 K2, fun k hk left => ⟨h1 k (by omega) left, h2 k (by omega) left⟩⟩)
    refine ⟨K + 1, fun k hk left => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def]
    simp only
    by_cases hl : left ≤ 0
    · simp [hl, JsonRes]
    by_cases hd : depth < 0
    · simp [hl, hd, JsonRes]
    simp [hl, hd]
    obtain ⟨k, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    have red : ∀ (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a),
        JsonRes (Elixir.Enum.«reduce_while/3» (D (k + 1)) (.map entries) (.integer (left - 1))
          (.function false "Elixir.Hermetic.Codec" "-json/3-fun-1-" 2 #[.integer depth])) := by
      intro nostruct
      apply reduce_while_map _ _ entries nostruct
      intro p hp n
      have hp' := hK k (by omega) p hp
      simp only [Erlang.program.«Elixir.Hermetic.Codec:-json/3-fun-1-/2».pure,
        Elixir.Hermetic.Codec.«-json/3-fun-1-/3»]
      obtain ⟨a, b⟩ := p
      simp only at hp'
      split
      · rename_i bytes valid' h
        simp at h
        obtain ⟨rfl, rfl⟩ := h
        simp only [Erlang.erlang.«-/2»]
        simp
        rcases (hp' n).1 with e | ⟨m, e⟩
        · simp [e, Erlang.erlang.«/=/2», Lynx.Except.guard, Erlang.program.«Elixir.Hermetic.Codec:-json/3-fun-0-/1».pure,
            Elixir.Hermetic.Codec.«-json/3-fun-0-/1», StepRes]
        · simp [e, Erlang.erlang.«/=/2», Lynx.Except.guard]
          rcases (hp' m).2 with e2 | ⟨m2, e2⟩
          · simp [e2, Erlang.erlang.«/=/2», Lynx.Except.guard, Erlang.program.«Elixir.Hermetic.Codec:-json/3-fun-0-/1».pure,
              Elixir.Hermetic.Codec.«-json/3-fun-0-/1», StepRes]
          · simp [e2, Erlang.erlang.«/=/2», Lynx.Except.guard, StepRes]
      · simp [StepRes]
    simp only [Erlang.erlang.«==/2», Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2»]
    simp
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none =>
      have := red (by intro s hs; simp [hl] at hs)
      simpa [Lynx.Except.andAlso, Lynx.Except.tryWith] using this
    | some s =>
      cases s
      case atom a => simp [Lynx.Except.andAlso, Lynx.Except.tryWith, JsonRes, Erlang.erlang.«not/1»]
      all_goals
        have := red (by intro s' hs'; simp [hl] at hs'; subst hs'; simp)
        simpa [Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«not/1»] using this




theorem member_bool (v values : Lynx.Term) (h : «proper?/1» values = .ok (.atom "true")) :
    IsBool (Erlang.lists.«member/2» v values) := by
  induction values with
  | nil => simp [Erlang.lists.«member/2», IsBool]
  | cons x xs _ ihxs =>
    simp only [«proper?/1»] at h
    simp only [Erlang.lists.«member/2»]
    split
    · left; rfl
    · exact ihxs h
  | _ => simp [«proper?/1»] at h

theorem valid_string (opts : Lynx.Term) (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "string", opts]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 65536
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v
  case bitstring bytes bits valid =>
    simp only [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1», hn, Erlang.erlang.«=</2»]
    by_cases hb : bits = 0
    · subst hb
      have := string_valid_bool bytes valid
      simp
      split <;> (try simp [Lynx.Except.andAlso]) <;> first | exact this | simp [IsBool]
    · simp [hb, Lynx.Except.andAlso, IsBool]
  all_goals simp [Erlang.erlang.«is_binary/1», Lynx.Except.andAlso, IsBool]

theorem valid_binary (opts : Lynx.Term) (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "binary", opts]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 65536
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v
  case bitstring bytes bits valid =>
    simp only [Erlang.erlang.«is_binary/1», Erlang.erlang.«byte_size/1», hn, Erlang.erlang.«=</2»]
    by_cases hb : bits = 0
    · subst hb
      simp
      split <;> simp [Lynx.Except.andAlso, IsBool]
    · simp [hb, Lynx.Except.andAlso, IsBool]
  all_goals simp [Erlang.erlang.«is_binary/1», Lynx.Except.andAlso, IsBool]

theorem valid_integer (opts : Lynx.Term) (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "integer", opts]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 9223372036854775807
  obtain ⟨m, hm⟩ := keyword_get_int opts ho "min" (-9223372036854775808)
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v
  case integer i =>
    simp only [Erlang.erlang.«is_integer/1», hn, hm, Erlang.erlang.«=</2», Erlang.erlang.«>=/2»]
    simp
    split <;> (try split) <;> simp [Lynx.Except.andAlso, IsBool]
  all_goals simp [Erlang.erlang.«is_integer/1», Lynx.Except.andAlso, IsBool]

theorem valid_float (opts : Lynx.Term) : ValidOK (.tuple #[.atom "float", opts]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v <;> simp [Erlang.erlang.«is_float/1», IsBool]

theorem valid_boolean (opts : Lynx.Term) : ValidOK (.tuple #[.atom "boolean", opts]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v <;> simp [Erlang.erlang.«is_boolean/1», IsBool]
  split <;> simp

theorem valid_plain (opts : Lynx.Term) (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "plain", opts]) := by
  intro v
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 10000
  obtain ⟨K, hK⟩ := json_ok v 16
  refine ⟨K, fun k hk => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  rcases hK k hk n with e | ⟨m, e⟩ <;> simp [hn, e, Erlang.erlang.«/=/2», IsBool]

theorem valid_one_of (values : Lynx.Term) (hp : «proper?/1» values = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "one_of", values]) := by
  intro v; refine ⟨0, fun k _ => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  simp only [Elixir.Enum.«__in__/2»]
  have hl : Erlang.erlang.«is_list/1» values = .ok (.atom "true") := by
    clear v
    cases values <;> simp_all [«proper?/1», Erlang.erlang.«is_list/1»]
  simp [hl]
  exact member_bool v values hp

theorem valid_optional (t : Lynx.Term) (ht : ValidOK t) :
    ValidOK (.tuple #[.atom "optional", t]) := by
  intro v
  obtain ⟨K, hK⟩ := ht v
  refine ⟨K, fun k hk => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  by_cases hv : v = .atom "nil"
  · subst hv; simp [IsBool]
  · have := hK k hk
    split <;> simp_all

theorem valid_list (t opts : Lynx.Term) (ht : ValidOK t) (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "list", t, opts]) := by
  intro v
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 1000
  obtain ⟨K, hK⟩ := items_valid_ok t ht v n
  refine ⟨K, fun k hk => ?_⟩
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
  simp only
  cases v
  case nil => simpa [Erlang.erlang.«is_list/1», hn] using hK k hk
  case cons x xs => simpa [Erlang.erlang.«is_list/1», hn] using hK k hk
  all_goals simp [Erlang.erlang.«is_list/1», IsBool]

theorem valid_map_of (key value opts : Lynx.Term) (hkey : ValidOK key) (hvalue : ValidOK value)
    (ho : «options?/1» opts = .ok (.atom "true")) :
    ValidOK (.tuple #[.atom "map_of", key, value, opts]) := by
  intro v
  obtain ⟨n, hn⟩ := keyword_get_int opts ho "max" 1000
  cases v
  case map entries =>
    obtain ⟨K, hK⟩ := eventually_all (Lynx.Term.mapEntries entries)
      (fun k p => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) key p.1) ∧
        IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) value p.2))
      (fun p _ => by
        obtain ⟨K1, h1⟩ := hkey p.1
        obtain ⟨K2, h2⟩ := hvalue p.2
        exact ⟨max K1 K2, fun k hk => ⟨h1 k (by omega), h2 k (by omega)⟩⟩)
    refine ⟨K + 2, fun k hk => ?_⟩
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 2 := ⟨k - 2, by omega⟩
    have all : ∀ (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a),
        IsBool (Elixir.Enum.«all?/2» (D (j + 2)) (.map entries)
          (.function false "Elixir.Hermetic.Codec" "-valid?/2-fun-1-" 1 #[key, value])) := by
      intro nostruct
      apply all_map_bool (j + 1) _ entries nostruct
      intro p hp
      obtain ⟨h1, h2⟩ := hK j (by omega) p hp
      simp only [Erlang.program.«Elixir.Hermetic.Codec:-valid?/2-fun-1-/1».pure,
        Elixir.Hermetic.Codec.«-valid?/2-fun-1-/3»]
      try simp
      rcases h1 with e | e <;> simp [e, Lynx.Except.andAlso, IsBool]
      exact h2
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp only
    simp only [Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2», hn]
    simp
    have fin : ∀ (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a),
        IsBool (do
          let _43 ← Erlang.erlang.«map_size/1» (Lynx.Term.map entries)
          let _42 ← Elixir.Keyword.«get/3» opts (Lynx.Term.atom "max") (Lynx.Term.integer 1000)
          Lynx.Except.andAlso (Erlang.erlang.«=</2» _43 _42)
              (Elixir.Enum.«all?/2» (D (j + 2)) (Lynx.Term.map entries)
                (Lynx.Term.function false "Elixir.Hermetic.Codec" "-valid?/2-fun-1-" 1 #[key, value]))) := by
      intro nostruct
      have := all nostruct
      simp only [Erlang.erlang.«map_size/1», hn, Erlang.erlang.«=</2»]
      simp
      split <;> simp [Lynx.Except.andAlso, IsBool]
      exact this
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none =>
      have := fin (by intro s hs; simp [hl] at hs)
      simpa [Lynx.Except.tryWith] using this
    | some s =>
      cases s
      case atom a => simp [Lynx.Except.tryWith, IsBool, Erlang.erlang.«not/1»]
      all_goals
        have := fin (by intro s' hs'; simp [hl] at hs'; subst hs'; simp)
        simpa [Lynx.Except.tryWith, Erlang.erlang.«not/1»] using this
  all_goals
    refine ⟨0, fun k _ => ?_⟩
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp [Erlang.erlang.«is_map/1», Lynx.Except.andAlso, IsBool]

def pairTerm (p : Lynx.Term × Lynx.Term) : Lynx.Term := .tuple #[p.1, p.2]

theorem valid_map (L : List (Lynx.Term × Lynx.Term)) (hL : ∀ p ∈ L, ValidOK p.2) :
    ValidOK (.tuple #[.atom "map", Lynx.Term.list (L.map pairTerm)]) := by
  intro v
  cases v
  case map entries =>
    obtain ⟨K, hK⟩ := eventually_all L
      (fun k p => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) p.2
        ((Lynx.Term.mapLookup entries p.1).getD .nil)))
      (fun p hp => hL p hp _)
    refine ⟨K + 1, fun k hk => ?_⟩
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    have all : IsBool (Elixir.Enum.«all?/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm))
          (.function false "Elixir.Hermetic.Codec" "-valid?/2-fun-0-" 1 #[.map entries])) := by
      apply all_list_bool (j + 1)
      intro x hx
      simp only [List.mem_map] at hx
      obtain ⟨p, hp, rfl⟩ := hx
      have h1 := hK j (by omega) p hp
      simp only [Erlang.program.«Elixir.Hermetic.Codec:-valid?/2-fun-0-/1».pure,
        Elixir.Hermetic.Codec.«-valid?/2-fun-0-/2», pairTerm]
      simp only [Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2»]
      cases hl : Lynx.Term.mapLookup entries p.1 with
      | none => simp [Lynx.Except.andAlso, IsBool]
      | some x => simp [hl] at h1; simpa [Lynx.Except.andAlso] using h1
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp only
    simp only [Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2»]
    simp
    have fin : IsBool (do
          let _26 ← Erlang.erlang.«map_size/1» (Lynx.Term.map entries)
          let _25 ← Erlang.erlang.«length/1» (Lynx.Term.list (L.map pairTerm))
          Lynx.Except.andAlso (Erlang.erlang.«==/2» _26 _25)
              (Elixir.Enum.«all?/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm))
                (Lynx.Term.function false "Elixir.Hermetic.Codec" "-valid?/2-fun-0-" 1 #[.map entries]))) := by
      simp only [Erlang.erlang.«map_size/1», Erlang.erlang.«length/1», Erlang.erlang.«==/2»]
      simp
      split
      · exact all
      · simp [IsBool]
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none => simpa [Lynx.Except.tryWith] using fin
    | some s =>
      cases s
      case atom a => simp [Lynx.Except.tryWith, IsBool, Erlang.erlang.«not/1»]
      all_goals simpa [Lynx.Except.tryWith, Erlang.erlang.«not/1»] using fin
  all_goals
    refine ⟨0, fun k _ => ?_⟩
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp [Erlang.erlang.«is_map/1», Lynx.Except.andAlso, IsBool]

theorem reverse1_list (L : List Lynx.Term) :
    Erlang.lists.«reverse/1» (Lynx.Term.list L) = .ok (Lynx.Term.list L.reverse) := by
  match L with
  | [] => rfl
  | [a] => rfl
  | [a, b] => rfl
  | a :: b :: c :: rest =>
    simp only [Lynx.Term.list, Erlang.lists.«reverse/1»]
    have := Erlang.lists.«reverse/2_lists» (c :: rest) [b, a]
    simp only [Lynx.Term.list] at this
    rw [this]
    simp [Lynx.Term.list]

theorem zip_list_mem (A B acc : List Lynx.Term) : ∃ R : List Lynx.Term,
    Elixir.Enum.«zip_list/3» (Lynx.Term.list A) (Lynx.Term.list B) (Lynx.Term.list acc) = .ok (Lynx.Term.list R) ∧
    ∀ y ∈ R, y ∈ acc ∨ ∃ a b, a ∈ A ∧ b ∈ B ∧ y = .tuple #[a, b] := by
  induction A generalizing B acc with
  | nil =>
    refine ⟨acc.reverse, ?_, ?_⟩
    · cases B <;> simp [Lynx.Term.list, Elixir.Enum.«zip_list/3», reverse1_list]
    · intro y hy; left; simpa using hy
  | cons a as ih =>
    cases B with
    | nil =>
      refine ⟨acc.reverse, ?_, ?_⟩
      · simp [Lynx.Term.list, Elixir.Enum.«zip_list/3», reverse1_list]
      · intro y hy; left; simpa using hy
    | cons b bs =>
      obtain ⟨R, hR, hmem⟩ := ih bs (.tuple #[a, b] :: acc)
      refine ⟨R, ?_, ?_⟩
      · simp only [Lynx.Term.list, Elixir.Enum.«zip_list/3»]
        simpa [Lynx.Term.list] using hR
      · intro y hy
        rcases hmem y hy with h | ⟨a', b', ha, hb, rfl⟩
        · simp at h
          rcases h with rfl | h
          · right; exact ⟨a, b, by simp, by simp, rfl⟩
          · left; exact h
        · right; exact ⟨a', b', by simp [ha], by simp [hb], rfl⟩

theorem valid_tuple (Ts : List Lynx.Term) (hT : ∀ t ∈ Ts, ValidOK t) :
    ValidOK (.tuple #[.atom "tuple", Lynx.Term.list Ts]) := by
  intro v
  cases v
  case tuple xs =>
    obtain ⟨K, hK⟩ := eventually_all (Ts.flatMap fun t => xs.toList.map fun x => (t, x))
      (fun k p => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) p.1 p.2))
      (fun p hp => by
        simp only [List.mem_flatMap, List.mem_map] at hp
        obtain ⟨t, ht, x, _, rfl⟩ := hp
        exact hT t ht x)
    refine ⟨K + 1, fun k hk => ?_⟩
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    obtain ⟨R, hR, hmem⟩ := zip_list_mem Ts xs.toList []
    have all : IsBool (Elixir.Enum.«all?/2» (D (j + 1)) (Lynx.Term.list R)
          (.function false "Elixir.Hermetic.Codec" "-valid?/2-fun-2-" 1 #[])) := by
      apply all_list_bool (j + 1)
      intro y hy
      rcases hmem y hy with h | ⟨a, b, ha, hb, rfl⟩
      · simp at h
      · have := hK j (by omega) (a, b) (by simp only [List.mem_flatMap, List.mem_map]; exact ⟨a, ha, b, hb, rfl⟩)
        simp only [Erlang.program.«Elixir.Hermetic.Codec:-valid?/2-fun-2-/1».pure,
          Elixir.Hermetic.Codec.«-valid?/2-fun-2-/1»]
        simpa using this
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp only
    simp only [Erlang.erlang.«is_tuple/1», Erlang.erlang.«tuple_size/1», Erlang.erlang.«length/1»,
      Erlang.erlang.«==/2», Erlang.erlang.«tuple_to_list/1»]
    simp
    split
    · simp only [Elixir.Enum.«zip/2», is_list_list]
      have hR' : Elixir.Enum.«zip_list/3» (Lynx.Term.list Ts) (Lynx.Term.list xs.toList) Lynx.Term.nil =
          .ok (Lynx.Term.list R) := hR
      simp [Lynx.Except.andAlso, hR']
      exact all
    · simp [IsBool]
  all_goals
    refine ⟨0, fun k _ => ?_⟩
    rw [Elixir.Hermetic.Codec.«valid?/2».eq_def]
    simp [Erlang.erlang.«is_tuple/1», Lynx.Except.andAlso, IsBool]




def TypesOK (l : Lynx.Term) : Prop := ∃ Ts : List Lynx.Term, l = Lynx.Term.list Ts ∧ ∀ t ∈ Ts, ValidOK t
def FieldsOK (l : Lynx.Term) : Prop :=
  ∃ L : List (Lynx.Term × Lynx.Term), l = Lynx.Term.list (L.map pairTerm) ∧ ∀ p ∈ L, ValidOK p.2

theorem andAlso_true {a b : Except Lynx.Exception Lynx.Term} {bb : Bool}
    (h : Lynx.Except.andAlso a b bb = .ok (.atom "true")) :
    a = .ok (.atom "true") ∧ b = .ok (.atom "true") := by
  rcases a with e | v
  · simp [Lynx.Except.andAlso, bind, Except.bind] at h
  · simp only [Lynx.Except.andAlso, bind, Except.bind] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp at h
    · simp at h

theorem type_ok (t : Lynx.Term) : «type?/1» t = .ok (.atom "true") → ValidOK t := by
  apply «type?/1».induct
    (motive_1 := fun t => «type?/1» t = .ok (.atom "true") → ValidOK t)
    (motive_2 := fun l => «types?/1» l = .ok (.atom "true") → TypesOK l)
    (motive_3 := fun l => «fields?/1» l = .ok (.atom "true") → FieldsOK l)
  · intro opts h; exact valid_string opts (by simpa [«type?/1»] using h)
  · intro opts h; exact valid_binary opts (by simpa [«type?/1»] using h)
  · intro opts h; exact valid_integer opts (by simpa [«type?/1»] using h)
  · intro opts _; exact valid_float opts
  · intro opts _; exact valid_boolean opts
  · intro opts h; exact valid_plain opts (by simpa [«type?/1»] using h)
  · intro values h; exact valid_one_of values (by simpa [«type?/1»] using h)
  · intro ty ih h; exact valid_optional ty (ih (by simpa [«type?/1»] using h))
  · intro ty opts ih h
    try simp only [«type?/1»] at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    exact valid_list ty opts (ih h1) h2
  · intro fields ih h
    obtain ⟨L, rfl, hL⟩ := ih (by simpa [«type?/1»] using h)
    exact valid_map L hL
  · intro key value opts ihk ihv h
    try simp only [«type?/1»] at h
    obtain ⟨h12, h3⟩ := andAlso_true h
    obtain ⟨h1, h2⟩ := andAlso_true h12
    exact valid_map_of key value opts (ihk h1) (ihv h2) h3
  · intro types ih h
    obtain ⟨Ts, rfl, hT⟩ := ih (by simpa [«type?/1»] using h)
    exact valid_tuple Ts hT
  · intro x h1 h2 h3 h4 h5 h6 h7 h8 h9 h10 h11 h12 h
    exfalso
    rw [«type?/1».eq_def] at h
    split at h
    all_goals first
      | exact h1 _ rfl | exact h2 _ rfl | exact h3 _ rfl
      | exact h4 _ rfl | exact h5 _ rfl | exact h6 _ rfl
      | exact h7 _ rfl | exact h8 _ rfl | exact h9 _ _ rfl
      | exact h10 _ rfl | exact h11 _ _ _ rfl | exact h12 _ rfl
      | simp at h
  · intro _; exact ⟨[], rfl, by simp⟩
  · intro x rest ih1 ih2 h
    simp only [«types?/1»] at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    obtain ⟨Ts, rfl, hT⟩ := ih2 h2
    refine ⟨x :: Ts, by simp [Lynx.Term.list], ?_⟩
    intro t ht
    simp at ht
    rcases ht with rfl | ht
    · exact ih1 h1
    · exact hT t ht
  · intro x h1 h2 h
    exfalso
    rw [«types?/1».eq_def] at h
    split at h <;> simp_all
  · intro _; exact ⟨[], rfl, by simp⟩
  · intro name x rest ih1 ih2 h
    simp only [«fields?/1»] at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    obtain ⟨L, rfl, hL⟩ := ih2 h2
    refine ⟨(name, x) :: L, by simp [Lynx.Term.list, pairTerm], ?_⟩
    intro p hp
    simp at hp
    rcases hp with rfl | hp
    · exact ih1 h1
    · exact hL p hp
  · intro x h1 h2 h
    exfalso
    rw [«fields?/1».eq_def] at h
    split at h <;> simp_all

theorem t_valid_total (type v : Lynx.Term)
    (requires : «valid_total:requires/2» type v = Except.ok Lynx.Term.true) :
    ∃ bound : Nat,
      ∀ depth' : Nat,
        bound ≤ depth' →
          Lynx.apply «valid_total:ensures/2» Erlang.program.fun_table depth' type v =
            Except.ok Lynx.Term.true := by
  obtain ⟨K, hK⟩ := type_ok type requires v
  refine ⟨K, fun k hk => ?_⟩
  rcases hK k hk with h | h <;> simp [«valid_total:ensures/2», h]





theorem items_true (k : Nat) (t v : Lynx.Term) : ∀ m : Int, 0 ≤ m →
    Elixir.Hermetic.Codec.«items?/3» (D k) v t (.integer m) = .ok (.atom "true") →
    «proper?/1» v = .ok (.atom "true") ∧ (∃ L : List Lynx.Term, v = Lynx.Term.list L ∧ (L.length : Int) ≤ m) ∧
      «all_valid?/2» (D k) t v = .ok (.atom "true") := by
  induction v with
  | nil => intro m hm _; exact ⟨rfl, ⟨[], rfl, by simpa using hm⟩, rfl⟩
  | cons x xs _ ih =>
    intro m hm h
    rw [Elixir.Hermetic.Codec.«items?/3».eq_def] at h
    simp only at h
    by_cases pos : 0 < m
    · simp [pos] at h
      obtain ⟨h1, h2⟩ := h
      obtain ⟨p, ⟨L, hL, len⟩, a⟩ := ih (m - 1) (by omega) h2
      refine ⟨by simpa [«proper?/1»] using p, ⟨x :: L, by simp [hL, Lynx.Term.list], ?_⟩, ?_⟩
      · simp; omega
      · simp [«all_valid?/2», h1, a, Lynx.Except.andAlso]
    · simp [pos] at h
  | _ => intro m _ h; rw [Elixir.Hermetic.Codec.«items?/3».eq_def] at h; simp at h

theorem t_list_bound (type n v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «list_bound:requires/3» Erlang.program.fun_table depth type n v =
              Except.ok Lynx.Term.true) :
    ∃ bound : Nat,
      ∀ depth : Nat,
        bound ≤ depth →
          Lynx.apply «list_bound:ensures/3» Erlang.program.fun_table depth type n v =
            Except.ok Lynx.Term.true := by
  obtain ⟨b, hb⟩ := requires
  refine ⟨b, fun d hd => ?_⟩
  have h := hb d hd
  simp only [Lynx.apply, «list_bound:requires/3»] at h
  obtain ⟨h12, hv⟩ := andAlso_true h
  obtain ⟨h1, h2⟩ := andAlso_true h12
  cases n <;> simp [Erlang.erlang.«is_integer/1»] at h1
  rename_i m
  simp [Erlang.erlang.«>=/2»] at h2
  have hm : 0 ≤ m := by
    rw [Int.compare_eq_lt] at h2
    omega
  have hget : Elixir.Keyword.«get/3» (Lynx.Term.list [Lynx.Term.tuple #[Lynx.Term.atom "max", .integer m]])
      (.atom "max") (.integer 1000) = .ok (.integer m) := by
    simp [Elixir.Keyword.«get/3», Erlang.lists.«keyfind/3»]
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def] at hv
  simp only at hv
  cases v
  case nil =>
    have le : (compare (0 : Int) m).isLE = true := by
      rw [Ordering.isLE_iff_ne_gt, Int.compare_eq_gt]; omega
    simp [Lynx.apply, «list_bound:ensures/3», «proper?/1», «all_valid?/2», Lynx.Except.andAlso,
      Erlang.erlang.«length/1», Erlang.erlang.«=</2», le]
  case cons x xs =>
    simp [Erlang.erlang.«is_list/1», hget] at hv
    obtain ⟨p, ⟨L, hL, len⟩, a⟩ := items_true _ _ _ m hm hv
    rw [hL]
    rw [hL] at p a
    have le : (compare (L.length : Int) m).isLE = true := by
      rw [Ordering.isLE_iff_ne_gt, Int.compare_eq_gt]; omega
    simp [Lynx.apply, «list_bound:ensures/3», p, a, Lynx.Except.andAlso, Erlang.erlang.«length/1»,
      Erlang.erlang.«=</2», le]
  all_goals simp [Erlang.erlang.«is_list/1»] at hv




def room (n : Nat) : Lynx.Term := Lynx.Term.list (List.replicate n (.atom "level"))

theorem room_succ (n : Nat) : room (n + 1) = .cons (.atom "level") (room n) := by
  simp [room, List.replicate_succ, Lynx.Term.list]

theorem reduce_inv (k : Nat) (f : Lynx.Term) (l : List Lynx.Term) (Q I : Lynx.Term → Prop)
    (hstep : ∀ x ∈ l, ∀ a r, I a → Lynx.Dispatcher.pure (D k) f #[x, a] = .ok r →
      r = .tuple #[.atom "halt", .atom "false"] ∨ (Q x ∧ ∃ a', I a' ∧ r = .tuple #[.atom "cont", a'])) :
    ∀ a res, I a → Elixir.Enumerable.List.«reduce/3» (D k) (Lynx.Term.list l) (.tuple #[.atom "cont", a]) f = .ok res →
      res = .tuple #[.atom "halted", .atom "false"] ∨
        ((∃ b, I b ∧ res = .tuple #[.atom "done", b]) ∧ ∀ x ∈ l, Q x) := by
  induction l with
  | nil =>
    intro a res ha h
    simp [Lynx.Term.list, Elixir.Enumerable.List.«reduce/3»] at h
    right; exact ⟨⟨a, ha, h.symm⟩, by simp⟩
  | cons x xs ih =>
    intro a res ha h
    rw [Elixir.Enumerable.List.«reduce/3»] at h
    simp only [Lynx.Term.list, bind, Except.bind] at h
    cases hp : Lynx.Dispatcher.pure (D k) f #[x, a] with
    | error e => simp [hp] at h
    | ok r =>
      simp only [hp] at h
      rcases hstep x (by simp) a r ha hp with rfl | ⟨qx, a', ha', rfl⟩
      · left
        rw [Elixir.Enumerable.List.«reduce/3»] at h
        simp at h
        exact h.symm
      · rcases ih (fun y hy => hstep y (by simp [hy])) a' res ha' h with e | ⟨hb, hq⟩
        · left; exact e
        · right
          refine ⟨hb, ?_⟩
          intro y hy
          simp at hy
          rcases hy with rfl | hy
          · exact qx
          · exact hq y hy

theorem pw_int (n : Int) (rm : Lynx.Term) : «plain_within?/2» (.integer n) rm = .ok (.atom "true") := by
  rw [«plain_within?/2».eq_def]; simp [Lynx.Except.orElse]

theorem pw_float (n : Lynx.Term.FiniteFloat) (rm : Lynx.Term) : «plain_within?/2» (.float n) rm = .ok (.atom "true") := by
  rw [«plain_within?/2».eq_def]; simp [Lynx.Except.orElse]

theorem pw_nil (rm : Lynx.Term) : «plain_within?/2» .nil rm = .ok (.atom "true") := by
  rw [«plain_within?/2».eq_def]; simp [Lynx.Except.orElse, Erlang.erlang.«==/2»]

theorem pw_bin (b : ByteArray) (valid) (rm : Lynx.Term) :
    «plain_within?/2» (.bitstring b 0 valid) rm = .ok (.atom "true") := by
  rw [«plain_within?/2».eq_def]; simp [Lynx.Except.orElse]

theorem pw_atom (a : String) (ha : a = "true" ∨ a = "false" ∨ a = "nil") (rm : Lynx.Term) :
    «plain_within?/2» (.atom a) rm = .ok (.atom "true") := by
  rcases ha with rfl | rfl | rfl <;>
    (rw [«plain_within?/2».eq_def]; simp [Lynx.Except.orElse, Erlang.erlang.«is_boolean/1», Erlang.erlang.«==/2»])

theorem cmp_cons_map (x xs : Lynx.Term) :
    Lynx.Term.compare ((Lynx.Term.cons x xs).fuel (.map [])) (.cons x xs) (.map []) ≠ .eq := by
  simp [Lynx.Term.fuel, Lynx.Term.compare, Lynx.Term.Compare.compareStep]

theorem pw_cons (x xs a rm : Lynx.Term) :
    «plain_within?/2» (.cons x xs) (.cons a rm) = «plain_items?/2» (.cons x xs) rm := by
  rw [«plain_within?/2».eq_def]
  simp [Lynx.Except.orElse, Erlang.erlang.«==/2», Erlang.erlang.«is_list/1», cmp_cons_map]

theorem mapEntries_ne_nil (p : Lynx.Term × Lynx.Term) (rest : List (Lynx.Term × Lynx.Term)) :
    Lynx.Term.mapEntries (p :: rest) ≠ [] := by
  intro h
  have := Lynx.Term.mapLookup_mapEntries (p :: rest) p.1
  rw [h] at this
  simp [Lynx.Term.mapLookup] at this

theorem pairs_true (rm : Lynx.Term) (l : List (Lynx.Term × Lynx.Term))
    (hq : ∀ q ∈ l, «plain_within?/2» q.1 rm = .ok (.atom "true") ∧ «plain_within?/2» q.2 rm = .ok (.atom "true")) :
    «plain_pairs?/2» (Lynx.Term.list (l.map fun e => .tuple #[e.1, e.2])) rm = .ok (.atom "true") := by
  induction l with
  | nil => simp [Lynx.Term.list, «plain_pairs?/2»]
  | cons q qs ih =>
    obtain ⟨h1, h2⟩ := hq q (by simp)
    have := ih (fun q' hq' => hq q' (by simp [hq']))
    simp only [List.map, Lynx.Term.list]
    rw [«plain_pairs?/2»]
    simp [h1, h2, this, Lynx.Except.andAlso]

theorem pw_map (entries : List (Lynx.Term × Lynx.Term)) (a rm : Lynx.Term)
    (hq : ∀ q ∈ Lynx.Term.mapEntries entries,
      «plain_within?/2» q.1 rm = .ok (.atom "true") ∧ «plain_within?/2» q.2 rm = .ok (.atom "true")) :
    «plain_within?/2» (.map entries) (.cons a rm) = .ok (.atom "true") := by
  rw [«plain_within?/2».eq_def]
  simp [Lynx.Except.orElse, Erlang.erlang.«==/2», Erlang.erlang.«is_list/1», Erlang.maps.«to_list/1»]
  split
  · rfl
  · exact pairs_true rm _ hq

theorem le_zero_bool (left : Lynx.Term) :
    Erlang.erlang.«=</2» left (.integer 0) = .ok (.atom "true") ∨
    Erlang.erlang.«=</2» left (.integer 0) = .ok (.atom "false") := by
  simp only [Erlang.erlang.«=</2»]; split <;> simp

def PlainRes (v : Lynx.Term) : Prop :=
  ∀ d : Int, ∃ K, ∀ k, K ≤ k → ∀ (left r : Lynx.Term),
    Elixir.Hermetic.Codec.«json/3» (D k) v left (.integer d) = .ok r → r ≠ .atom "false" →
      0 ≤ d ∧ «plain_within?/2» v (room d.toNat) = .ok (.atom "true")

theorem json_plain (v : Lynx.Term) : PlainRes v := by
  induction v with
  | integer n =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exact ⟨by omega, pw_int _ _⟩
  | float n =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exact ⟨by omega, pw_float _ _⟩
  | atom a =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    by_cases ha : a = "true" ∨ a = "false" ∨ a = "nil"
    · exact ⟨by omega, pw_atom a ha _⟩
    · exfalso; apply hr
      simp only [not_or] at ha
      obtain ⟨h1, h2, h3⟩ := ha
      simp [Erlang.erlang.«is_boolean/1», Lynx.Except.orElse, Erlang.erlang.«==/2», Lynx.Except.tryWith, h1, h2, h3] at h
      exact h.symm
  | bitstring b l valid =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    split at h
    · rename_i bytes valid' heq
      simp at heq
      obtain ⟨rfl, rfl, rfl⟩ := heq
      exact ⟨by omega, pw_bin _ _ _⟩
    · exfalso; apply hr
      simp [Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
      exact h.symm
  | nil =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exact ⟨by omega, pw_nil _⟩
  | reference n =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exfalso; apply hr
    simp [Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
    try (split at h <;> simp at h)
    all_goals exact h.symm
  | pid n =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exfalso; apply hr
    simp [Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
    try (split at h <;> simp at h)
    all_goals exact h.symm
  | function e m n a c _ =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exfalso; apply hr
    simp [Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
    try (split at h <;> simp at h)
    all_goals exact h.symm
  | tuple xs _ =>
    intro d; refine ⟨0, fun k _ left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    exfalso; apply hr
    simp [Lynx.Except.orElse, Lynx.Except.andAlso, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
    try (split at h <;> simp at h)
    all_goals exact h.symm
  | cons x xs hx hxs =>
    intro d
    obtain ⟨K1, h1⟩ := hx (d - 1)
    obtain ⟨K2, h2⟩ := hxs d
    refine ⟨max K1 K2, fun k hk left r h hr => ?_⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd, Erlang.erlang.«==/2», Lynx.Except.tryWith] at h
    cases e1 : Elixir.Hermetic.Codec.«json/3» (D k) x left (.integer (d - 1)) with
    | error err => simp [e1] at h
    | ok l1 =>
      simp [e1] at h
      by_cases hl1 : l1 = .atom "false"
      · subst hl1; simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith] at h; exact absurd h.symm hr
      obtain ⟨hd1, pwx⟩ := h1 k (by omega) left l1 e1 hl1
      simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith, hl1] at h
      have hroom : room d.toNat = .cons (.atom "level") (room (d - 1).toNat) := by
        rw [← room_succ]; congr 1; omega
      cases xs
      case nil =>
        simp [Erlang.erlang.«is_list/1»] at h
        refine ⟨by omega, ?_⟩
        rw [hroom, pw_cons, «plain_items?/2», pwx]
        simp [«plain_items?/2», Lynx.Except.andAlso]
      case cons y ys =>
        simp [Erlang.erlang.«is_list/1»] at h
        obtain ⟨-, pwr⟩ := h2 k (by omega) l1 r h hr
        refine ⟨by omega, ?_⟩
        rw [hroom, pw_cons]
        rw [hroom, pw_cons] at pwr
        rw [«plain_items?/2», pwx, pwr]
        simp [Lynx.Except.andAlso]
      all_goals (simp [Erlang.erlang.«is_list/1», Lynx.Except.andAlso] at h; exact absurd h.symm hr)
  | map entries ih =>
    intro d
    obtain ⟨K, hK⟩ := eventually_all (Lynx.Term.mapEntries entries)
      (fun k p => ∀ (left r : Lynx.Term),
        (Elixir.Hermetic.Codec.«json/3» (D k) p.1 left (.integer (d - 1)) = .ok r → r ≠ .atom "false" →
          0 ≤ d - 1 ∧ «plain_within?/2» p.1 (room (d - 1).toNat) = .ok (.atom "true")) ∧
        (Elixir.Hermetic.Codec.«json/3» (D k) p.2 left (.integer (d - 1)) = .ok r → r ≠ .atom "false" →
          0 ≤ d - 1 ∧ «plain_within?/2» p.2 (room (d - 1).toNat) = .ok (.atom "true")))
      (fun p hp => by
        have hm := ih p.1 p.2 (Lynx.Term.mem_of_mem_mapEntries hp)
        obtain ⟨K1, h1⟩ := hm.1 (d - 1)
        obtain ⟨K2, h2⟩ := hm.2 (d - 1)
        exact ⟨max K1 K2, fun k hk left r => ⟨h1 k (by omega) left r, h2 k (by omega) left r⟩⟩)
    refine ⟨K + 1, fun k hk left r h hr => ?_⟩
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    rw [Elixir.Hermetic.Codec.«json/3».eq_def] at h
    simp only at h
    rcases le_zero_bool left with hl | hl
    · simp [hl] at h; exact absurd h.symm hr
    by_cases hd : d < 0
    · simp [hl, hd] at h; exact absurd h.symm hr
    simp [hl, hd] at h
    simp only [Erlang.erlang.«==/2», Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2»] at h
    simp at h
    have main : ∀ (nostruct : ∀ s, Lynx.Term.mapLookup entries (.atom "__struct__") = some s → ∀ a, s ≠ .atom a)
        (a0 : Lynx.Term),
        Elixir.Enum.«reduce_while/3» (D (j + 1)) (Lynx.Term.map entries) a0
          (Lynx.Term.function false "Elixir.Hermetic.Codec" "-json/3-fun-1-" 2 #[Lynx.Term.integer d]) = .ok r →
          0 ≤ d ∧ «plain_within?/2» (Lynx.Term.map entries) (room d.toNat) = Except.ok (Lynx.Term.atom "true") := by
      intro nostruct a0 h
      simp only [Elixir.Enum.«reduce_while/3», Elixir.Enumerable.«reduce/3», impl_for_map entries nostruct,
        Elixir.Enumerable.Map.«reduce/3», Erlang.maps.«to_list/1»] at h
      simp only [bind, Except.bind] at h
      split at h
      · simp at h
      rename_i res eres
      have inv := reduce_inv (j + 1)
        (Lynx.Term.function false "Elixir.Hermetic.Codec" "-json/3-fun-1-" 2 #[Lynx.Term.integer d])
        ((Lynx.Term.mapEntries entries).map fun e => .tuple #[e.1, e.2])
        (fun x => ∃ a b, x = .tuple #[a, b] ∧ 0 ≤ d - 1 ∧
          «plain_within?/2» a (room (d - 1).toNat) = .ok (.atom "true") ∧
          «plain_within?/2» b (room (d - 1).toNat) = .ok (.atom "true"))
        (fun _ => True)
        (by
          intro x hx a r' _ hp
          simp only [List.mem_map] at hx
          obtain ⟨⟨kk, vv⟩, hkv, rfl⟩ := hx
          have hkv' := hK j (by omega) (kk, vv) hkv
          simp only [Erlang.program.«Elixir.Hermetic.Codec:-json/3-fun-1-/2».pure,
            Elixir.Hermetic.Codec.«-json/3-fun-1-/3»] at hp
          split at hp
          · rename_i _ bb vd xx heq
            simp at heq
            obtain ⟨h1, h2⟩ := heq
            subst h1; subst h2
            simp [Erlang.erlang.«-/2»] at hp
            cases e1 : Elixir.Hermetic.Codec.«json/3» (D j) (Lynx.Term.bitstring bb 0 vd) a (.integer (d - 1)) with
            | error err => simp [e1] at hp
            | ok l1 =>
              simp [e1] at hp
              by_cases hl1 : l1 = .atom "false"
              · subst hl1
                simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith, Elixir.Hermetic.Codec.«-json/3-fun-0-/1»] at hp
                left; exact hp.symm
              obtain ⟨hd1, pwk⟩ := (hkv' a l1).1 e1 hl1
              simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith, hl1] at hp
              cases e2 : Elixir.Hermetic.Codec.«json/3» (D j) vv l1 (.integer (d - 1)) with
              | error err => simp [e2] at hp
              | ok l2 =>
                simp [e2] at hp
                by_cases hl2 : l2 = .atom "false"
                · subst hl2
                  simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith, Elixir.Hermetic.Codec.«-json/3-fun-0-/1»] at hp
                  left; exact hp.symm
                obtain ⟨-, pwv⟩ := (hkv' l1 l2).2 e2 hl2
                simp [Erlang.erlang.«/=/2», Lynx.Except.tryWith, hl2] at hp
                right
                exact ⟨⟨_, _, rfl, hd1, pwk, pwv⟩, _, trivial, hp.symm⟩
          · simp at hp; left; exact hp.symm)
        a0 res trivial eres
      rcases inv with rfl | ⟨⟨b, -, rfl⟩, hq⟩
      · simp [Erlang.erlang.«element/2»] at h; exact absurd h.symm hr
      simp [Erlang.erlang.«element/2»] at h
      refine ⟨by omega, ?_⟩
      cases entries with
      | nil =>
        rw [«plain_within?/2».eq_def]
        simp [Lynx.Except.orElse, Erlang.erlang.«==/2»]
      | cons e0 rest =>
        obtain ⟨q, hq0⟩ : ∃ q, q ∈ Lynx.Term.mapEntries (e0 :: rest) := by
          cases hme : Lynx.Term.mapEntries (e0 :: rest) with
          | nil => exact absurd hme (mapEntries_ne_nil e0 rest)
          | cons q _ => exact ⟨q, by simp⟩
        obtain ⟨_, _, -, hd1, -, -⟩ := hq (.tuple #[q.1, q.2]) (List.mem_map.mpr ⟨q, hq0, rfl⟩)
        have hroom : room d.toNat = .cons (.atom "level") (room (d - 1).toNat) := by
          rw [← room_succ]; congr 1; omega
        rw [hroom]
        apply pw_map
        intro q' hq'
        obtain ⟨a, b, he, -, pa, pb⟩ := hq (.tuple #[q'.1, q'.2]) (List.mem_map.mpr ⟨q', hq', rfl⟩)
        simp at he
        obtain ⟨rfl, rfl⟩ := he
        exact ⟨pa, pb⟩
    cases em : Erlang.erlang.«-/2» left (.integer 1) with
    | error err =>
      cases hl2 : Lynx.Term.mapLookup entries (.atom "__struct__") with
      | none => simp [hl2, em, Lynx.Except.tryWith] at h
      | some s =>
        cases s
        case atom a =>
          simp [hl2, Lynx.Except.tryWith, Erlang.erlang.«not/1»] at h; exact absurd h.symm hr
        all_goals simp [hl2, em, Lynx.Except.tryWith, Erlang.erlang.«not/1»] at h
    | ok a0 =>
    cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
    | none =>
      exact main (by intro s hs; simp [hl] at hs) a0 (by simpa [hl, em, Lynx.Except.tryWith] using h)
    | some s =>
      cases s
      case atom a =>
        simp [hl, Lynx.Except.tryWith, Erlang.erlang.«not/1»] at h; exact absurd h.symm hr
      all_goals
        exact main (by intro s' hs'; simp [hl] at hs'; subst hs'; simp) a0
          (by simpa [hl, em, Lynx.Except.tryWith, Erlang.erlang.«not/1»] using h)

theorem t_plain_shape (n v : Lynx.Term)
    (requires :
      ∃ bound : Nat,
        ∀ depth : Nat,
          bound ≤ depth →
            Lynx.apply «plain_shape:requires/2» Erlang.program.fun_table depth n v =
              Except.ok Lynx.Term.true) :
    «plain_shape:ensures/2» n v = Except.ok Lynx.Term.true := by
  obtain ⟨b, hb⟩ := requires
  obtain ⟨K, hK⟩ := json_plain v 16
  have h := hb (max b K) (by omega)
  simp only [Lynx.apply, «plain_shape:requires/2»] at h
  rw [Elixir.Hermetic.Codec.«valid?/2».eq_def] at h
  simp [Elixir.Keyword.«get/3», Erlang.lists.«keyfind/3», Erlang.erlang.«is_list/1»] at h
  cases e : Elixir.Hermetic.Codec.«json/3» (D (max b K)) v n (.integer 16) with
  | error err => simp [e] at h
  | ok r =>
    have hr : r ≠ .atom "false" := by
      intro hr; subst hr; simp [e, Erlang.erlang.«/=/2»] at h
    obtain ⟨-, pw⟩ := hK (max b K) (by omega) n r e hr
    have hroom : lynx_literal_bookkof4 = room 16 := by
      simp [lynx_literal_bookkof4, room, List.replicate]
    simpa [«plain_shape:ensures/2», hroom] using pw


end Elixir.Hermetic.CodecLawsTest
