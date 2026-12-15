module

public import Lynx
public import Lynx.Modules.Erlang.erlang

/-! Maps whose entries have distinct keys (`Dist`): every map a law starts
from (its input is canonical), and every map `put/3`, `remove/2` and
`from_list/1` build from one. For them the opaque enumeration
(`mapEntries`) is a permutation of the entries, and `map_size/1` is their
length, so proofs can work with the entries themselves. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.AdmissionLawsTest
open Lynx

abbrev KEq (a b : Term) : Prop := Term.compareExact (Term.fuel a b) a b = .eq

def Dist (es : List (Term × Term)) : Prop := es.Pairwise (fun a b => ¬ KEq a.1 b.1)

theorem keq_symm {a b : Term} (h : KEq a b) : KEq b a := Term.compareExact_eq_symm h

theorem keq_trans {a b c : Term} (h1 : KEq a b) (h2 : KEq b c) : KEq a c := Term.compareExact_eq_trans h1 h2

theorem keq_int {x : Term} {k : Int} (h : KEq x (.integer k)) : x = .integer k := by
  have e : Erlang.erlang.«=:=/2» x (.integer k) = .ok (.atom "true") := by
    simp [Erlang.erlang.«=:=/2», KEq] at h ⊢; simp [h, Term.true]
  cases x <;> simp [Erlang.erlang.«=:=/2», Term.true, Term.false] at e ⊢
  exact e

theorem lookup_mem {es : List (Term × Term)} {k v : Term} (h : Term.mapLookup es k = some v) :
    ∃ e ∈ es, KEq k e.1 ∧ e.2 = v := by
  unfold Term.mapLookup at h
  cases f : es.find? (fun entry => Term.equalExact (Term.fuel k entry.1) k entry.1) with
  | none => simp only [f, Option.map_none, reduceCtorEq] at h
  | some e =>
    simp only [f, Option.map_some, Option.some.injEq] at h
    have m := List.mem_of_find?_eq_some f
    have p := List.find?_some f
    simp only [Term.equalExact_eq_decide, decide_eq_true_eq] at p
    exact ⟨e, m, p, h⟩

theorem lookup_none {es : List (Term × Term)} {k : Term} (h : ∀ e ∈ es, ¬ KEq k e.1) :
    Term.mapLookup es k = none := by
  unfold Term.mapLookup
  rw [Option.map_eq_none_iff, List.find?_eq_none]
  intro e m
  simpa using h e m

theorem lookup_of_mem {es : List (Term × Term)} (d : Dist es) {e : Term × Term} (m : e ∈ es) :
    Term.mapLookup es e.1 = some e.2 := by
  induction es with
  | nil => simp at m
  | cons r rest ih =>
    simp only [Dist, List.pairwise_cons] at d
    rcases List.mem_cons.mp m with rfl | m
    · simp [Term.mapLookup]
    · have miss : ¬ KEq e.1 r.1 := fun s => d.1 e m (keq_symm s)
      have := ih d.2 m
      simp only [Term.mapLookup, Term.equalExact_eq_decide, List.find?_cons] at this ⊢
      simp only [KEq] at miss
      simp [miss]
      simpa using this

theorem eq_of_keq {es : List (Term × Term)} (d : Dist es) {a b : Term × Term} (ma : a ∈ es) (mb : b ∈ es)
    (h : KEq a.1 b.1) : a = b := by
  induction es with
  | nil => simp at ma
  | cons r rest ih =>
    simp only [Dist, List.pairwise_cons] at d
    rcases List.mem_cons.mp ma with rfl | ma' <;> rcases List.mem_cons.mp mb with rfl | mb'
    · rfl
    · exact absurd h (d.1 b mb')
    · exact absurd (keq_symm h) (d.1 a ma')
    · exact ih d.2 ma' mb'

theorem nodup_of_dist {es : List (Term × Term)} (d : Dist es) : es.Nodup :=
  d.imp fun {a b} h e => h (by subst e; simp [KEq])

theorem entries_dist (es : List (Term × Term)) : Dist (Term.mapEntries es) :=
  Term.mapEntries_distinct es

theorem entries_perm {es : List (Term × Term)} (d : Dist es) : (Term.mapEntries es).Perm es := by
  rw [List.perm_ext_iff_of_nodup (nodup_of_dist (entries_dist es)) (nodup_of_dist d)]
  intro e
  constructor
  · exact Term.mem_of_mem_mapEntries
  · intro m
    have l := lookup_of_mem d m
    rw [← Term.mapLookup_mapEntries] at l
    obtain ⟨y, my, k, v⟩ := lookup_mem l
    have := eq_of_keq d m (Term.mem_of_mem_mapEntries my) k
    rw [this]; exact my

theorem erase_loop (r : Term → Term → Bool) :
    ∀ (as bs : List Term), (∀ a ∈ as, ∀ b ∈ bs, r a b = false) →
      as.Pairwise (fun x y => r y x = false) →
      List.eraseDupsBy.loop r as bs = bs.reverse ++ as
  | [], bs, _, _ => by simp [List.eraseDupsBy.loop]
  | a :: as, bs, h, p => by
    simp only [List.eraseDupsBy.loop]
    have : bs.any (r a) = false := by
      simp only [List.any_eq_false]; intro b m; simp [h a (by simp) b m]
    rw [this]
    simp only [List.pairwise_cons] at p
    rw [erase_loop r as (a :: bs) ?_ p.2]
    · simp
    · intro x mx b mb
      rcases List.mem_cons.mp mb with rfl | mb
      · exact p.1 x mx
      · exact h x (by simp [mx]) b mb

theorem size_dist {es : List (Term × Term)} (d : Dist es) :
    Erlang.erlang.«map_size/1» (.map es) = .ok (.integer es.length) := by
  simp only [Erlang.erlang.«map_size/1», List.eraseDupsBy]
  rw [erase_loop _ _ [] (by simp)]
  · simp
  · rw [List.pairwise_map]
    refine d.imp fun {a b} h => ?_
    simp only [Term.equalExact_eq_decide, decide_eq_false_iff_not]
    exact fun e => h (keq_symm e)

end Elixir.Hermetic.AdmissionLawsTest
