module

public import Lynx
public import Elixir.Hermetic.CallsLawsTest
public import Erlang.program
public import MapLemmas

/-! Lemmas for the laws in `calls_laws_test.exs`. `Tab es n l ws` says a map's
entries `es` hold a well-formed table: next `n`, limit `l`, and waiting the
map of entries `ws`, whose keys are distinct and each `Good`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CallsLawsTest
open Lynx

def Good (n : Int) (e : Term × Term) : Prop :=
  ∃ k who kept, e = (.integer k, .tuple #[who, kept]) ∧ 0 ≤ k ∧ k < n

def tup (e : Term × Term) : Term := .tuple #[e.1, e.2]

def Tab (es : List (Term × Term)) (n l : Int) (ws : List (Term × Term)) : Prop :=
  Term.mapLookup es (.atom "next") = some (.integer n) ∧
  Term.mapLookup es (.atom "limit") = some (.integer l) ∧
  Term.mapLookup es (.atom "waiting") = some (.map ws) ∧
  Dist ws ∧ (∀ e ∈ ws, Good n e) ∧ 0 ≤ n ∧ 0 < l ∧ (ws.length : Int) ≤ l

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

theorem int_of (x : Term) (h : Erlang.erlang.«is_integer/1» x = .ok (.atom "true")) :
    ∃ n : Int, x = .integer n := by
  cases x <;> simp [Erlang.erlang.«is_integer/1»] at h ⊢

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

theorem entries_good (n : Int) : ∀ (P : List (Term × Term)),
    «entries?/2» (Term.list (P.map tup)) (.integer n) = .ok (.atom "true") ↔ ∀ e ∈ P, Good n e
  | [] => by simp [«entries?/2», Term.list]
  | e :: P => by
    have ih := entries_good n P
    rw [show Term.list ((e :: P).map tup) = .cons (tup e) (Term.list (P.map tup)) from rfl]
    rw [«entries?/2».eq_def]
    simp only [List.forall_mem_cons]
    constructor
    · intro h
      split at h
      next _ _ key who kept rest heq =>
        obtain ⟨e1, e2⟩ := e
        simp only [tup, Term.cons.injEq, Term.tuple.injEq, List.cons.injEq, Array.mk.injEq] at heq
        obtain ⟨⟨rfl, rfl, -⟩, rfl⟩ := heq
        obtain ⟨g, b⟩ := guard_body h
        obtain ⟨i, g⟩ := andAlso_true g
        obtain ⟨k, rfl⟩ := int_of _ i
        obtain ⟨g1, g2⟩ := andAlso_true g
        simp [Term.true, Term.false] at g1 g2
        exact ⟨⟨k, who, kept, rfl, g1, g2⟩, ih.mp b⟩
      next => simp [pure, Except.pure] at h
    · rintro ⟨⟨k, who, kept, rfl, g1, g2⟩, hp⟩
      simp [tup, g1, g2, Term.true, ih.mpr hp]

theorem to_list_map (ws : List (Term × Term)) :
    Erlang.maps.«to_list/1» (.map ws) = .ok (Term.list ((Term.mapEntries ws).map tup)) := rfl

theorem dist_of_canonical {ws : List (Term × Term)} (c : Term.Canonical (.map ws)) : Dist ws := by
  cases c with
  | map _ p _ _ => exact p.imp fun {a b} h e => by simp [KEq, e] at h

theorem canonical_lookup {es : List (Term × Term)} (c : Term.Canonical (.map es)) {k v : Term}
    (h : Term.mapLookup es k = some v) : Term.Canonical v := by
  obtain ⟨e, m, -, rfl⟩ := lookup_mem h
  cases c with
  | map _ _ _ cv => exact cv e.1 e.2 m

theorem calls_shape (c : Term) (cc : Term.Canonical c) (h : «calls?/1» c = .ok (.atom "true")) :
    ∃ es n l ws, c = .map es ∧ Tab es n l ws := by
  unfold «calls?/1» at h
  simp only at h
  split at h
  · rename_i l n w hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨ll, ln, lw, -⟩ := hl
    obtain ⟨g, b⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨n, rfl⟩ := int_of _ i1
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨l, rfl⟩ := int_of _ i2
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨im, g3⟩ := andAlso_true g
    obtain ⟨ws, rfl⟩ : ∃ ws, w = .map ws := by
      cases w <;> simp [Erlang.erlang.«is_map/1», Term.true, Term.false] at im ⊢
    have d := dist_of_canonical (canonical_lookup cc lw)
    simp [size_dist d, Term.true, Term.false] at g1 g2 g3
    simp only [to_list_map, bind, Except.bind] at b
    have hg := (entries_good n _).mp b
    refine ⟨es, n, l, ws, rfl, ln, ll, lw, d, fun e m => hg e ?_, g1, g2, g3⟩
    exact (entries_perm d).symm.subset m
  · simp at h

theorem calls_true {es : List (Term × Term)} {n l : Int} {ws : List (Term × Term)} (T : Tab es n l ws) :
    «calls?/1» (.map es) = .ok Term.true := by
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T
  have b := (entries_good n (Term.mapEntries ws)).mpr fun e m => hg e ((entries_perm d).subset m)
  simp [«calls?/1», Term.getMapKeys_map, ln, ll, lw, size_dist d, g1, g2, g3, to_list_map, b, Term.true,
    Erlang.erlang.«is_map/1»]

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem get_of_lookup {es : List (Term × Term)} {k v : Term} (h : Term.mapLookup es k = some v) :
    Erlang.maps.«get/2» k (.map es) = .ok v := by
  simp only [Term.mapLookup] at h
  unfold Erlang.maps.«get/2»
  simp only []
  rw [h]

theorem t_next_busy (c : Term) (cc : Term.Canonical c)
    (requires : «next_busy:requires/1» c = .ok Term.true) :
    «next_busy:ensures/1» c = .ok Term.true := by
  obtain ⟨es, n, l, ws, rfl, ln, ll, lw, d, -⟩ := calls_shape c cc requires
  simp [«next_busy:ensures/1», Elixir.Hermetic.Calls.«next/1», Term.getMapKeys_map, ln, ll, lw, size_dist d]
  by_cases h : (ws.length : Int) < l <;> simp [h, «next_ok?/2», Term.getMapKeys_map, ln, ll, lw, size_dist d,
    Term.true] <;> omega

def NotKey (ref : Term) (e : Term × Term) : Bool := !Term.equalExact (Term.fuel ref e.1) ref e.1

theorem filter_one {ref : Term} : ∀ {ws : List (Term × Term)} {e : Term × Term}, Dist ws → e ∈ ws →
    KEq ref e.1 → (ws.filter (NotKey ref)).length + 1 = ws.length
  | [], _, _, m, _ => by simp at m
  | r :: rest, e, d, m, k => by
    simp only [Dist, List.pairwise_cons] at d
    by_cases kr : KEq ref r.1
    · have all : ∀ x ∈ rest, NotKey ref x = true := by
        intro x mx
        have : ¬ KEq ref x.1 := fun kx => d.1 x mx (keq_trans (keq_symm kr) kx)
        simp only [KEq] at this
        simp [NotKey, this]
      simp [List.filter_cons, NotKey, kr, List.filter_eq_self.mpr all]
    · have m' : e ∈ rest := by
        rcases List.mem_cons.mp m with rfl | m'
        · exact absurd k kr
        · exact m'
      have := filter_one d.2 m' k
      simp only [List.filter_cons, NotKey, Term.equalExact_eq_decide, kr, decide_false, Bool.not_false,
        ite_true, List.length_cons]
      omega

theorem filter_none (ref : Term) (ws : List (Term × Term)) :
    Term.mapLookup (ws.filter (NotKey ref)) ref = none := by
  apply lookup_none
  intro x mx
  simp only [List.mem_filter, NotKey, Term.equalExact_eq_decide, Bool.not_eq_eq_eq_not, Bool.not_true,
    decide_eq_false_iff_not] at mx
  exact mx.2

theorem remove_eq (ref : Term) (ws : List (Term × Term)) :
    Erlang.maps.«remove/2» ref (.map ws) = .ok (.map (ws.filter (NotKey ref))) := rfl

theorem tab_waiting {es : List (Term × Term)} {n l : Int} {ws : List (Term × Term)} (T : Tab es n l ws)
    (ws' : List (Term × Term)) (d : Dist ws') (sub : ∀ e ∈ ws', e ∈ ws) (len : ws'.length ≤ ws.length) :
    Tab (Term.mapPut (.atom "waiting") (.map ws') es) n l ws' := by
  obtain ⟨ln, ll, lw, -, hg, g1, g2, g3⟩ := T
  refine ⟨?_, ?_, ?_, d, fun e m => hg e (sub e m), g1, g2, by omega⟩ <;> simp [ln, ll, lw] <;> decide

theorem t_answered_once (c ref : Term) (cc : Term.Canonical c)
    (requires : «answered_once:requires/2» c ref = .ok Term.true) :
    «answered_once:ensures/2» c ref = .ok Term.true := by
  obtain ⟨es, n, l, ws, rfl, T⟩ := calls_shape c cc requires
  have T0 := T
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T0
  cases hk : Term.mapLookup ws ref with
  | none =>
    simp [«answered_once:ensures/2», Elixir.Hermetic.Calls.«answered/2», Term.getMapKeys_map, lw,
      Term.getMapKeys_single, hk, «answered_ok?/3», Erlang.erlang.«is_map_key/2», Erlang.erlang.«not/1», Term.true, Term.false]
  | some v =>
    obtain ⟨e, m, k, rfl⟩ := lookup_mem hk
    obtain ⟨key, who, kept, rfl, -, -⟩ := hg e m
    have f1 := filter_one d m k
    have d' : Dist (ws.filter (NotKey ref)) := d.filter _
    have T' := tab_waiting T _ d' (fun x mx => (List.mem_filter.mp mx).1) (by omega)
    have ct := calls_true T'
    obtain ⟨ln', -, lw', -⟩ := T'
    simp [«answered_once:ensures/2», Elixir.Hermetic.Calls.«answered/2», Term.getMapKeys_map, lw,
      Term.getMapKeys_single, hk, remove_eq, upd _ lw, «answered_ok?/3», Erlang.erlang.«is_map_key/2»,
      get_of_lookup hk, ct, ln, ln', lw', size_dist d, size_dist d', filter_none, Term.true, Term.false,
      Erlang.erlang.«map_get/2», Erlang.erlang.«element/2»]
    omega

theorem put_fresh {k v : Term} : ∀ (ws : List (Term × Term)), (∀ e ∈ ws, ¬ KEq k e.1) →
    Term.mapPut k v ws = ws ++ [(k, v)]
  | [], _ => rfl
  | r :: rest, h => by
    have hr := h r (by simp)
    simp only [KEq] at hr
    simp [Term.mapPut, hr, put_fresh rest (fun e m => h e (by simp [m]))]

theorem fresh_next {n : Int} {ws : List (Term × Term)} (hg : ∀ e ∈ ws, Good n e) :
    ∀ e ∈ ws, ¬ KEq (.integer n) e.1 := by
  intro e m k
  obtain ⟨key, who, kept, rfl, -, lt⟩ := hg e m
  simp [KEq] at k
  omega

theorem t_asked_one (c who kept : Term) (cc : Term.Canonical c)
    (requires : «asked_one:requires/3» c who kept = .ok Term.true) :
    «asked_one:ensures/3» c who kept = .ok Term.true := by
  simp only [«asked_one:requires/3»] at requires
  obtain ⟨hc, hok⟩ := andAlso_true requires
  obtain ⟨es, n, l, ws, rfl, T⟩ := calls_shape c cc hc
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T
  have room : (ws.length : Int) < l := by
    refine Classical.byContradiction fun h => ?_
    simp [Elixir.Hermetic.Calls.«next/1», Term.getMapKeys_map, ln, ll, lw, size_dist d, h, «ok?/1»] at hok
  have fr := fresh_next hg
  have pf := put_fresh (v := .tuple #[who, kept]) ws fr
  obtain ⟨ws2, hw2⟩ : ∃ ws2, ws2 = ws ++ [(Term.integer n, Term.tuple #[who, kept])] := ⟨_, rfl⟩
  rw [← hw2] at pf
  have d2 : Dist ws2 := by
    simp only [hw2, Dist, List.pairwise_append]
    refine ⟨d, by simp, ?_⟩
    intro a ma b mb
    simp at mb; subst mb
    exact fun k => fr a ma (keq_symm k)
  have T2 : Tab (Term.mapPut (.atom "waiting") (.map ws2) (Term.mapPut (.atom "next") (.integer (n + 1)) es))
      (n + 1) l ws2 := by
    refine ⟨?_, ?_, ?_, d2, ?_, by omega, g2, by simp [hw2]; omega⟩
    · simp [ln, ll, lw]
    · simp [ln, ll, lw]
    · simp [ln, ll, lw]
    · intro e m
      simp only [hw2, List.mem_append, List.mem_singleton] at m
      rcases m with m | rfl
      · obtain ⟨key, w, k, rfl, h1, h2⟩ := hg e m
        exact ⟨key, w, k, rfl, h1, by omega⟩
      · exact ⟨n, who, kept, rfl, g1, by omega⟩
  have ct := calls_true T2
  obtain ⟨ln2, -, lw2, -⟩ := T2
  have back : ws2.filter (NotKey (.integer n)) = ws := by
    simp only [hw2, List.filter_append]
    rw [List.filter_eq_self.mpr]
    · simp [NotKey]
    · intro e m
      have := fr e m
      simp only [KEq] at this
      simp [NotKey, this]
  have look : Term.mapLookup ws2 (.integer n) = some (.tuple #[who, kept]) := by
    rw [hw2, Term.mapLookup_append, lookup_none fr]
    simp [Term.mapLookup]
  have upd1 := upd (.integer (n + 1)) ln
  have upd2 : Erlang.maps.«update/3» (.atom "waiting") (.map ws2) (.map (Term.mapPut (.atom "next") (.integer (n + 1)) es)) =
      .ok (.map (Term.mapPut (.atom "waiting") (.map ws2) (Term.mapPut (.atom "next") (.integer (n + 1)) es))) :=
    upd (v := .map ws) _ (by simp [lw])
  simp [«asked_one:ensures/3», Elixir.Hermetic.Calls.«asked/4», Term.getMapKeys_map, ln, ll, lw, room, Erlang.erlang.«and/2», Erlang.maps.«put/3»,
    pf, upd1, upd2, «asked_ok?/4», ct, ln2, lw2, size_dist d, size_dist d2, Elixir.Hermetic.Calls.«answered/2»,
    Term.getMapKeys_single, look, remove_eq, back, «taken_back?/4», Term.true, upd (.map ws) lw2]
  simp [hw2]

end Elixir.Hermetic.CallsLawsTest
