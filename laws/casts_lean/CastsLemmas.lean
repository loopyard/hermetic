module

public import Lynx
public import Elixir.Hermetic.CastsLawsTest

/-! Lemmas for the laws in `casts_laws_test.exs`. `Recv es rc h t w` says a
map's entries hold a well-formed receiver with those counts. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CastsLawsTest
open Lynx Classical

def Recv (es : List (Term × Term)) (rc h t w : Int) : Prop :=
  Term.mapLookup es (.atom "received") = some (.integer rc) ∧
  Term.mapLookup es (.atom "handled") = some (.integer h) ∧
  Term.mapLookup es (.atom "told") = some (.integer t) ∧
  Term.mapLookup es (.atom "window") = some (.integer w) ∧
  0 ≤ t ∧ t ≤ h ∧ h ≤ rc ∧ 0 < w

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

theorem guard_true {c : Except Exception Term}
    (h : Except.guard c (fun _ => pure (Term.atom "true")) (fun _ => pure (Term.atom "false")) =
      .ok (.atom "true")) : c = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · rfl
    · simp [pure, Except.pure] at h

theorem recv_shape (r : Term) (h : «receiver?/1» r = .ok (.atom "true")) :
    ∃ es rc hd t w, r = .map es ∧ Recv es rc hd t w := by
  unfold «receiver?/1» at h
  simp only at h
  split at h
  · rename_i a b c d hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨la, lb, lc, ld, -⟩ := hl
    have g := guard_true h
    obtain ⟨ia, g⟩ := andAlso_true g
    obtain ⟨ib, g⟩ := andAlso_true g
    obtain ⟨ic, g⟩ := andAlso_true g
    obtain ⟨id, g⟩ := andAlso_true g
    obtain ⟨⟨a, rfl⟩, ⟨b, rfl⟩, ⟨c, rfl⟩, ⟨d, rfl⟩⟩ := And.intro (int_of _ ia) (And.intro (int_of _ ib) (And.intro (int_of _ ic) (int_of _ id)))
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨g3, g4⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3 g4
    exact ⟨es, a, b, c, d, rfl, lb, la, lc, ld, g1, g2, g3, g4⟩
  · simp at h

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem eqx_int (x : Term) (f : Int) :
    Erlang.erlang.«=:=/2» x (.integer f) = .ok (.atom "true") ↔ x = .integer f := by
  constructor
  · intro h
    cases x <;> simp [Erlang.erlang.«=:=/2», Term.true, Term.false] at h ⊢
    exact h
  · rintro rfl; simp [Term.true]

theorem eqx_dec (x : Term) (f : Int) :
    Erlang.erlang.«=:=/2» x (.integer f) = .ok (if x = .integer f then Term.true else Term.false) := by
  by_cases e : x = .integer f
  · subst e; simp [Term.true]
  · have : Erlang.erlang.«=:=/2» x (.integer f) ≠ .ok (.atom "true") := fun h => e ((eqx_int x f).mp h)
    simp only [Erlang.erlang.«=:=/2»] at this ⊢
    split <;> simp_all [Term.true, Term.false]

theorem nex_dec (x : Term) (f : Int) :
    Erlang.erlang.«=/=/2» x (.integer f) = .ok (if x = .integer f then Term.false else Term.true) := by
  have := eqx_dec x f
  simp only [Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2»] at this ⊢
  by_cases e : x = .integer f <;> simp only [e, ite_true, ite_false] at this ⊢ <;>
    split at this <;> simp_all [Term.true, Term.false]

theorem arrived_eq {es : List (Term × Term)} {rc hd t w : Int} (R : Recv es rc hd t w) (x : Term) :
    Elixir.Hermetic.Casts.«arrived/2» (.map es) x =
      if x = .integer (rc + 1) then
        (if w ≤ rc - hd then .ok (.tuple #[.atom "error", .atom "overloaded"])
         else .ok (.tuple #[.atom "ok", .map (Term.mapPut (.atom "received") x es)]))
      else .ok (.tuple #[.atom "error", .atom "gap"]) := by
  obtain ⟨hr, hh, ht, hw, -⟩ := R
  simp [Elixir.Hermetic.Casts.«arrived/2», Term.getMapKeys_map, hr, hh, hw, upd x hr, nex_dec]
  by_cases e : x = .integer (rc + 1) <;> by_cases o : w ≤ rc - hd <;> simp [e, o, Term.true, Term.false]

theorem t_arrived_total (r x : Term)
    (requires : «arrived_total:requires/2» r x = .ok Term.true) :
    «arrived_total:ensures/2» r x = .ok Term.true := by
  obtain ⟨es, rc, hd, t, w, rfl, R⟩ := recv_shape r requires
  simp only [«arrived_total:ensures/2», arrived_eq R]
  by_cases e : x = .integer (rc + 1) <;> by_cases o : w ≤ rc - hd <;> simp [e, o, «arrived_result?/1»]

theorem t_check_total (r x : Term)
    (requires : «check_total:requires/2» r x = .ok Term.true) :
    «check_total:ensures/2» r x = .ok Term.true := by
  obtain ⟨es, rc, hd, t, w, rfl, hr, hh, ht, hw, -⟩ := recv_shape r requires
  simp [«check_total:ensures/2», Elixir.Hermetic.Casts.«check/2», Term.getMapKeys_map, hr, eqx_dec]
  by_cases e : x = .integer rc <;> simp [e, «check_result?/1», Term.true, Term.false]

theorem recv_true {es : List (Term × Term)} {rc hd t w : Int} (R : Recv es rc hd t w) :
    «receiver?/1» (.map es) = .ok Term.true := by
  obtain ⟨hr, hh, ht, hw, h0, h1, h2, h3⟩ := R
  simp [«receiver?/1», Term.getMapKeys_map, hr, hh, ht, hw, h0, h1, h2, h3, Term.true]

theorem recv_received {es : List (Term × Term)} {rc hd t w : Int} (R : Recv es rc hd t w) (n : Int)
    (hn : hd ≤ n) : Recv (Term.mapPut (.atom "received") (.integer n) es) n hd t w := by
  obtain ⟨hr, hh, ht, hw, h0, h1, h2, h3⟩ := R
  refine ⟨?_, ?_, ?_, ?_, h0, h1, hn, h3⟩ <;> simp [hr, hh, ht, hw] <;> decide

theorem recv_handled {es : List (Term × Term)} {rc hd t w : Int} (R : Recv es rc hd t w) (n : Int)
    (h1 : t ≤ n) (h2 : n ≤ rc) : Recv (Term.mapPut (.atom "handled") (.integer n) es) rc n t w := by
  obtain ⟨hr, hh, ht, hw, h0, -, -, h3⟩ := R
  refine ⟨?_, ?_, ?_, ?_, h0, h1, h2, h3⟩ <;> simp [hr, hh, ht, hw] <;> decide

theorem t_arrived_window (r : Term)
    (requires : «arrived_window:requires/1» r = .ok Term.true) :
    «arrived_window:ensures/1» r = .ok Term.true := by
  simp only [«arrived_window:requires/1»] at requires
  obtain ⟨hrq, g⟩ := andAlso_true requires
  obtain ⟨es, rc, hd, t, w, rfl, R⟩ := recv_shape r hrq
  have R' := R
  obtain ⟨hr, hh, ht, hw, -⟩ := R'
  simp [Term.getMapKeys_map, hr, hh, hw] at g
  simp [«arrived_window:ensures/1», arrived_eq R, Term.getMapKeys_map, hr, g]

theorem t_due_exact (r : Term)
    (requires : «due_exact:requires/1» r = .ok Term.true) :
    «due_exact:ensures/1» r = .ok Term.true := by
  obtain ⟨es, rc, hd, t, w, rfl, hr, hh, ht, hw, h0, h1, h2, h3⟩ := recv_shape r requires
  simp [«due_exact:ensures/1», Elixir.Hermetic.Casts.«due/1», Term.getMapKeys_map, hr, hh, ht, hw,
    upd _ ht, «due_ok?/2», Erlang.erlang.«==/2»]
  rcases Decidable.em (hd = rc) with rfl | b
  · by_cases a : t < hd <;> simp [a, Term.true]
  · by_cases a : t < hd <;> by_cases c : max (w.tdiv 2) 1 ≤ hd - t <;> simp [a, b, c, Term.true]

theorem t_due_caught_up (r : Term)
    (requires : «due_caught_up:requires/1» r = .ok Term.true) :
    «due_caught_up:ensures/1» r = .ok Term.true := by
  simp only [«due_caught_up:requires/1»] at requires
  obtain ⟨g', g⟩ := andAlso_true requires
  obtain ⟨hrq, g'⟩ := andAlso_true g'
  obtain ⟨es, rc, hd, t, w, rfl, hr, hh, ht, hw, h0, h1, h2, h3⟩ := recv_shape r hrq
  simp [Term.getMapKeys_map, hr, hh, ht, Erlang.erlang.«==/2»] at g g'
  subst g
  simp [«due_caught_up:ensures/1», Elixir.Hermetic.Casts.«due/1», Term.getMapKeys_map, hr, hh, ht, hw,
    upd _ ht, «ack?/1», Erlang.erlang.«==/2», g']

theorem t_handled_next (r : Term)
    (requires : «handled_next:requires/1» r = .ok Term.true) :
    «handled_next:ensures/1» r = .ok Term.true := by
  simp only [«handled_next:requires/1»] at requires
  obtain ⟨hrq, g⟩ := andAlso_true requires
  obtain ⟨es, rc, hd, t, w, rfl, R⟩ := recv_shape r hrq
  have R' := R
  obtain ⟨hr, hh, ht, hw, h0, h1, h2, h3⟩ := R'
  simp [Term.getMapKeys_map, hr, hh] at g
  simp [«handled_next:ensures/1», Elixir.Hermetic.Casts.«handled/2», Term.getMapKeys_map, hr, hh,
    upd _ hh, Erlang.erlang.«==/2», recv_true (recv_handled R (hd + 1) (by omega) (by omega)),
    show hd + 1 ≤ rc by omega, Term.true]

theorem t_arrived_order (r x : Term)
    (requires : «arrived_order:requires/2» r x = .ok Term.true) :
    «arrived_order:ensures/2» r x = .ok Term.true := by
  simp only [«arrived_order:requires/2»] at requires
  obtain ⟨hrq, hok⟩ := andAlso_true requires
  obtain ⟨es, rc, hd, t, w, rfl, R⟩ := recv_shape r hrq
  rw [arrived_eq R] at hok
  simp only [«arrived_order:ensures/2», arrived_eq R]
  have st := recv_true (recv_received R (rc + 1) (by have := R.2.2.2.2.2.2.1; omega))
  obtain ⟨hr, hh, ht, hw, -⟩ := R
  by_cases e : x = .integer (rc + 1) <;> by_cases o : w ≤ rc - hd <;> simp [e, o, «ok?/1»] at hok ⊢
  simp [«arrived_ok?/3», Term.getMapKeys_map, Term.getMapKeys_mapPut, hr, hh, hw, upd _ hr, st, Term.true]
  omega

end Elixir.Hermetic.CastsLawsTest
