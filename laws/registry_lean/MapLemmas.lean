module

public import Lynx
public import Lynx.Modules.Erlang.erlang

/-! Exact equality of keys (`KEq`) and what a map lookup finds, copied from
the `calls` laws' `MapLemmas.lean` (only the parts these laws use). -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.RegistryLawsTest
open Lynx

abbrev KEq (a b : Term) : Prop := Term.compareExact (Term.fuel a b) a b = .eq

theorem keq_symm {a b : Term} (h : KEq a b) : KEq b a := Term.compareExact_eq_symm h

theorem keq_trans {a b c : Term} (h1 : KEq a b) (h2 : KEq b c) : KEq a c := Term.compareExact_eq_trans h1 h2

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

end Elixir.Hermetic.RegistryLawsTest
