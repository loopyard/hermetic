module

public import Lynx
public import Elixir.Hermetic.CodecLawsTest

/-! Lemmas for the law in `codec_laws_test.exs`. `IsBool r` says a computation
returns `true` or `false`, which is what "total" means for a predicate.

`plain?/2` walks a list by its cells, a map by its iterator (`maps:next/1`) and
a tuple by index (`element/2`, from its last element back to its first), so it
is a partial fixpoint: the proof is that it ends on every term, by induction on
the term. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CodecLawsTest

open Lynx

def IsBool (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.atom "true") ∨ r = .ok (.atom "false")

def PlainOK (v : Lynx.Term) : Prop :=
  ∀ d : Int, IsBool (Elixir.Hermetic.Codec.«plain?/2» v (.integer d))

def ItemsOK (v : Lynx.Term) : Prop :=
  ∀ d : Int, IsBool (Elixir.Hermetic.Codec.«plain_items?/2» v (.integer d))

/-- `andalso` of two booleans is a boolean. -/
theorem and_bool {a b : Except Lynx.Exception Lynx.Term} (ha : IsBool a) (hb : IsBool b)
    (strict : Bool) : IsBool (Lynx.Except.andAlso a b strict) := by
  rcases ha with ha | ha <;> simp only [ha, Lynx.Except.andAlso, bind, Except.bind]
  · exact hb
  · right; rfl

theorem items_unfold (v d : Lynx.Term) :
    Elixir.Hermetic.Codec.«plain_items?/2» v d =
      match v with
      | Lynx.Term.nil => pure (Lynx.Term.atom "true")
      | Lynx.Term.cons x rest =>
        Lynx.Except.andAlso (Elixir.Hermetic.Codec.«plain?/2» x d)
          (Elixir.Hermetic.Codec.«plain_items?/2» rest d) true
      | _ => pure (Lynx.Term.atom "false") := by
  rw [Elixir.Hermetic.Codec.«plain_items?/2».eq_def]
  cases v <;> rfl

theorem items_ok_cons (x xs : Lynx.Term) (hx : PlainOK x) (hxs : ItemsOK xs) :
    ItemsOK (.cons x xs) := by
  intro d
  rw [items_unfold]
  exact and_bool (hx d) (hxs d) true

theorem items_ok_list (L : List Lynx.Term) (h : ∀ x ∈ L, PlainOK x) : ItemsOK (Lynx.Term.list L) := by
  induction L with
  | nil => intro d; rw [items_unfold]; left; rfl
  | cons x xs ih =>
    exact items_ok_cons x (Lynx.Term.list xs) (h x (by simp)) (ih (fun y hy => h y (by simp [hy])))

theorem items_ok_other (v : Lynx.Term) (hn : v ≠ .nil) (hc : ∀ x xs, v ≠ .cons x xs) : ItemsOK v := by
  intro d
  rw [items_unfold]
  cases v <;> first | (right; rfl) | exact absurd rfl hn | exact absurd rfl (hc _ _)

/-- A map's pairs, walked by `maps:next/1` from the iterator Lynx gives:
a boolean when every key and value is plain or not. -/
theorem pairs_ok (L : List (Lynx.Term × Lynx.Term))
    (h : ∀ p ∈ L, PlainOK p.1 ∧ PlainOK p.2) (d : Int) :
    ∀ r, Erlang.maps.«next/1» (Lynx.Term.list (L.map fun e => .tuple #[e.1, e.2])) = .ok r →
      IsBool (Elixir.Hermetic.Codec.«plain_pairs?/2» r (.integer d)) := by
  induction L with
  | nil =>
    intro r hr
    simp [Erlang.maps.«next/1»] at hr
    subst hr
    rw [Elixir.Hermetic.Codec.«plain_pairs?/2».eq_def]
    left; rfl
  | cons p ps ih =>
    intro r hr
    simp [Erlang.maps.«next/1»] at hr
    subst hr
    rw [Elixir.Hermetic.Codec.«plain_pairs?/2».eq_def]
    have hp := h p (by simp)
    have rest := ih (fun q hq => h q (by simp [hq]))
    simp only
    apply and_bool (and_bool (hp.1 d) (hp.2 d) true)
    cases hn : Erlang.maps.«next/1» (Lynx.Term.list (ps.map fun e => .tuple #[e.1, e.2])) with
    | error e =>
      exfalso
      cases ps with
      | nil => simp [Erlang.maps.«next/1»] at hn
      | cons q qs => simp [Erlang.maps.«next/1»] at hn
    | ok r =>
      simp only [bind, Except.bind]
      exact rest r hn

/-- A tuple's elements, from the `n`th back to the first. -/
theorem elements_ok (xs : Array Lynx.Term) (h : ∀ x ∈ xs, PlainOK x) (d : Int) :
    ∀ n : Nat, n ≤ xs.size →
      IsBool (Elixir.Hermetic.Codec.«plain_elements?/3» (.tuple xs) (.integer n) (.integer d)) := by
  intro n
  induction n with
  | zero =>
    intro _
    rw [Elixir.Hermetic.Codec.«plain_elements?/3».eq_def]
    left; rfl
  | succ n ih =>
    intro hn
    rw [Elixir.Hermetic.Codec.«plain_elements?/3».eq_def]
    have hlt : n < xs.size := by omega
    have h1 : (1 : Int) ≤ (n : Int) + 1 := by omega
    have hel : Erlang.erlang.«element/2» (.integer ((n + 1 : Nat) : Int)) (.tuple xs) = .ok xs[n] := by
      simp [Erlang.erlang.«element/2», hlt, h1]
    have hx : PlainOK xs[n] := h _ (Array.getElem_mem hlt)
    have hsub : Erlang.erlang.«-/2» (.integer ((n + 1 : Nat) : Int)) (.integer 1) =
        .ok (.integer (n : Int)) := by
      simp [Erlang.erlang.«-/2»]
    have hne : ((n + 1 : Nat) : Int) ≠ 0 := by omega
    simp only [hel, hsub, bind, Except.bind]
    exact and_bool (hx d) (ih (by omega)) true

theorem plain_ok_and_items (v : Lynx.Term) : PlainOK v ∧ ItemsOK v := by
  induction v with
  | integer n =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
  | float n =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
  | atom n =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
  | reference n =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | pid n =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | function e m n a c _ =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | bitstring b l valid =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    rcases l with ⟨_ | l, hl⟩
    · simp [IsBool, Lynx.Except.orElse, Erlang.erlang.«is_binary/1»]
    · simp [IsBool, Lynx.Except.orElse, Erlang.erlang.«is_binary/1»]
      split <;> simp [Lynx.Except.andAlso, Lynx.Except.tryWith]
  | nil =>
    refine ⟨fun d => ?_, items_ok_list [] (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split
    · simp
    · simp [items_unfold]
  | cons x xs hx hxs =>
    have hc := items_ok_cons x xs hx.1 hxs.2
    refine ⟨fun d => ?_, hc⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split
    · simp
    · simpa [IsBool] using hc (d - 1)
  | tuple xs ih =>
    have hel := elements_ok xs (fun x hx => (ih x hx).1)
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split
    · simp
    · simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«tuple_size/1»]
        using hel (d - 1) xs.size (Nat.le_refl _)
  | map entries ih =>
    refine ⟨fun d => ?_, items_ok_other _ (by simp) (by simp)⟩
    have walk : ∀ r, Erlang.maps.«next/1»
        (Lynx.Term.list ((Lynx.Term.mapEntries entries).map fun e => .tuple #[e.1, e.2])) = .ok r →
        IsBool (Elixir.Hermetic.Codec.«plain_pairs?/2» r (.integer (d - 1))) :=
      pairs_ok (Lynx.Term.mapEntries entries)
        (fun p hp => by
          have hm := ih p.1 p.2 (Lynx.Term.mem_of_mem_mapEntries hp)
          exact ⟨hm.1.1, hm.2.1⟩) (d - 1)
    have all : IsBool (do
        let it ← Erlang.maps.«iterator/1» (.map entries)
        let r ← Erlang.maps.«next/1» it
        let depth ← Erlang.erlang.«-/2» (.integer d) (.integer 1)
        Elixir.Hermetic.Codec.«plain_pairs?/2» r depth) := by
      simp only [Erlang.maps.«iterator/1», Erlang.erlang.«-/2», bind, Except.bind, pure,
        Except.pure]
      cases hn : Erlang.maps.«next/1»
          (Lynx.Term.list ((Lynx.Term.mapEntries entries).map fun e => .tuple #[e.1, e.2])) with
      | error e =>
        exfalso
        cases h : Lynx.Term.mapEntries entries with
        | nil => rw [h] at hn; simp [Erlang.maps.«next/1»] at hn
        | cons q qs => rw [h] at hn; simp [Erlang.maps.«next/1»] at hn
      | ok r => exact walk r hn
    rw [Elixir.Hermetic.Codec.«plain?/2».eq_def]
    simp [IsBool, Lynx.Except.orElse]
    split
    · simp
    · simp only [Erlang.erlang.«is_list/1», Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2»,
        Erlang.erlang.«map_get/2»]
      cases hl : Lynx.Term.mapLookup entries (.atom "__struct__") with
      | none =>
        simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith, hl] using all
      | some s =>
        cases s
        case atom a => simp [Lynx.Except.andAlso, Lynx.Except.tryWith, IsBool, Erlang.erlang.«not/1», hl]
        all_goals
          simpa [IsBool, Lynx.Except.andAlso, Lynx.Except.tryWith, Erlang.erlang.«not/1», hl] using all

theorem t_plain_total (v : Lynx.Term) (depth : Lynx.Term)
    (requires : «plain_total:requires/2» v depth = Except.ok Lynx.Term.true) :
    «plain_total:ensures/2» v depth = Except.ok Lynx.Term.true := by
  cases depth <;> simp [«plain_total:requires/2»] at requires
  rename_i d
  rcases (plain_ok_and_items v).1 d with h | h <;> simp [«plain_total:ensures/2», h]

end Elixir.Hermetic.CodecLawsTest
