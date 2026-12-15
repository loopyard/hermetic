module

public import Lynx
public import Elixir.Hermetic.CastsLawsTest
public import QueueLemmas

/-! Lemmas for the laws in `casts_laws_test.exs`. `Recv es rc h t w b u q ns`
says a map's entries hold a well-formed receiver with those counts, byte
window `b` and `u` bytes held, whose queue `q` holds the sizes `ns`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CastsLawsTest
open Lynx Classical

def Recv (es : List (Term × Term)) (rc h t w b u : Int) (q : Term) (ns : List Int) : Prop :=
  Term.mapLookup es (.atom "received") = some (.integer rc) ∧
  Term.mapLookup es (.atom "handled") = some (.integer h) ∧
  Term.mapLookup es (.atom "told") = some (.integer t) ∧
  Term.mapLookup es (.atom "window") = some (.integer w) ∧
  Term.mapLookup es (.atom "bytes") = some (.integer b) ∧
  Term.mapLookup es (.atom "used") = some (.integer u) ∧
  Term.mapLookup es (.atom "sizes") = some q ∧
  Q q (ns.map .integer) ∧ (∀ n ∈ ns, 0 ≤ n) ∧ (ns.length : Int) = rc - h ∧ u = ns.sum ∧
  0 ≤ t ∧ t ≤ h ∧ h ≤ rc ∧ 0 < w ∧ 0 < b ∧ u ≤ b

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

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

/-- A requirement `p and is_integer(size) and size >= 0`. -/
theorem req_size {p : Except Exception Term} {s : Term} {b1 b2 : Bool}
    (h : Except.andAlso (Except.andAlso p (Erlang.erlang.«is_integer/1» s) b1)
      (Erlang.erlang.«>=/2» s (.integer 0)) b2 = .ok (.atom "true")) :
    p = .ok (.atom "true") ∧ ∃ z : Int, s = .integer z ∧ 0 ≤ z := by
  obtain ⟨g, gz⟩ := andAlso_true h
  obtain ⟨hp, gi⟩ := andAlso_true g
  obtain ⟨z, rfl⟩ := int_of _ gi
  refine ⟨hp, z, rfl, ?_⟩
  simpa [Term.true, Term.false] using gz

theorem sizes_true : ∀ ns : List Int, (∀ n ∈ ns, 0 ≤ n) →
    «sizes?/1» (Term.list (ns.map .integer)) = .ok (.atom "true")
  | [], _ => by simp [«sizes?/1», Term.list]
  | n :: ns, h => by
    have ih := sizes_true ns (fun m hm => h m (by simp [hm]))
    have hn : 0 ≤ n := h n (by simp)
    simp [«sizes?/1», Term.list, hn, Term.true] at ih ⊢
    exact ih

theorem sizes_inv : ∀ L : List Term, «sizes?/1» (Term.list L) = .ok (.atom "true") →
    ∃ ns : List Int, L = ns.map .integer ∧ ∀ n ∈ ns, 0 ≤ n
  | [], _ => ⟨[], rfl, by simp⟩
  | x :: L, h => by
    by_cases hx : ∃ n, x = .integer n ∧ 0 ≤ n
    · obtain ⟨n, rfl, hn⟩ := hx
      have h' : «sizes?/1» (Term.list L) = .ok (.atom "true") := by
        simpa [«sizes?/1», Term.list, hn] using h
      obtain ⟨ns, rfl, hns⟩ := sizes_inv L h'
      refine ⟨n :: ns, rfl, fun k hk => ?_⟩
      simp at hk
      rcases hk with rfl | hk
      · exact hn
      · exact hns k hk
    · exfalso
      cases x <;> simp_all [«sizes?/1», Term.list, Erlang.erlang.«is_integer/1»]

theorem sum_list : ∀ ns : List Int, «sum/1» (Term.list (ns.map .integer)) = .ok (.integer ns.sum)
  | [] => by simp [«sum/1», Term.list]
  | n :: ns => by
    have ih := sum_list ns
    simp [«sum/1», Term.list] at ih ⊢
    simp [ih]

theorem recv_shape (r : Term) (h : «receiver?/1» r = .ok (.atom "true")) :
    ∃ es rc hd t w b u q ns, r = .map es ∧ Recv es rc hd t w b u q ns := by
  unfold «receiver?/1» at h
  simp only at h
  split at h
  · rename_i vb vh vr q vt vu vw hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨lb, lh, lr, lq, lt, lu, lw, -⟩ := hl
    obtain ⟨g, bd⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨i4, g⟩ := andAlso_true g
    obtain ⟨i5, g⟩ := andAlso_true g
    obtain ⟨i6, g⟩ := andAlso_true g
    obtain ⟨rc, rfl⟩ := int_of _ i1
    obtain ⟨hd, rfl⟩ := int_of _ i2
    obtain ⟨t, rfl⟩ := int_of _ i3
    obtain ⟨w, rfl⟩ := int_of _ i4
    obtain ⟨b, rfl⟩ := int_of _ i5
    obtain ⟨u, rfl⟩ := int_of _ i6
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨g3, g⟩ := andAlso_true g
    obtain ⟨g4, g⟩ := andAlso_true g
    obtain ⟨g5, g6⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3 g4 g5 g6
    obtain ⟨bd, bs⟩ := andAlso_true bd
    obtain ⟨bd, bl⟩ := andAlso_true bd
    obtain ⟨-, bz⟩ := andAlso_true bd
    cases ht : Erlang.queue.«to_list/1» q with
    | error e => simp [ht] at bz
    | ok v =>
      simp [ht] at bz bl bs
      obtain ⟨R, F, rfl, rfl⟩ := to_list_ok ht
      obtain ⟨ns, hns, hnn⟩ := sizes_inv _ bz
      rw [hns] at bl bs
      rw [sum_list] at bs
      simp [Term.true, Term.false] at bl bs
      exact ⟨es, rc, hd, t, w, b, u, _, ns, rfl, lr, lh, lt, lw, lb, lu, lq, ⟨R, F, rfl, hns⟩,
        hnn, by omega, bs, g1, g2, g3, g4, g5, g6⟩
  · simp at h

theorem recv_true {es : List (Term × Term)} {rc hd t w b u : Int} {q : Term} {ns : List Int}
    (R : Recv es rc hd t w b u q ns) : «receiver?/1» (.map es) = .ok Term.true := by
  obtain ⟨lr, lh, lt, lw, lb, lu, lq, hq, hnn, hlen, rfl, h0, h1, h2, h3, h4, h5⟩ := R
  simp [«receiver?/1», Term.getMapKeys_map, lr, lh, lt, lw, lb, lu, lq, h0, h1, h2, h3, h4, h5,
    is_queue_Q hq, to_list_Q hq, sizes_true ns hnn, sum_list, hlen, Term.true]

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

/-- The receiver `arrived/3` returns when it takes a cast. -/
abbrev took (es : List (Term × Term)) (x : Term) (u z : Int) (q' : Term) : Term :=
  .map (Term.mapPut (.atom "sizes") q'
    (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "received") x es)))

theorem arrived_eq {es : List (Term × Term)} {rc hd t w b u : Int} {q : Term} {ns : List Int}
    (R : Recv es rc hd t w b u q ns) (x : Term) (z : Int) (hz : 0 ≤ z) (q' : Term)
    (ei : Erlang.queue.«in/2» (.integer z) q = .ok q') :
    Elixir.Hermetic.Casts.«arrived/3» (.map es) x (.integer z) =
      if x = .integer (rc + 1) then
        (if w ≤ rc - hd ∨ b < u + z then .ok (.tuple #[.atom "error", .atom "overloaded"])
         else .ok (.tuple #[.atom "ok", took es x u z q']))
      else .ok (.tuple #[.atom "error", .atom "gap"]) := by
  obtain ⟨lr, lh, lt, lw, lb, lu, lq, -⟩ := R
  have u1 := upd x lr
  have u2 : Erlang.maps.«update/3» (.atom "used") (.integer (u + z))
      (.map (Term.mapPut (.atom "received") x es)) =
      .ok (.map (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "received") x es))) :=
    upd (v := .integer u) _ (by simp [lu])
  have u3 : Erlang.maps.«update/3» (.atom "sizes") q'
      (.map (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "received") x es))) =
      .ok (took es x u z q') :=
    upd (v := q) _ (by simp [lq])
  simp [Elixir.Hermetic.Casts.«arrived/3», Term.getMapKeys_map, lr, lh, lw, lb, lu, lq, hz, ei, u1, u2,
    u3, nex_dec]
  by_cases e : x = .integer (rc + 1) <;> by_cases o1 : w ≤ rc - hd <;> by_cases o2 : b < u + z <;>
    simp [e, o1, o2, Term.true, Term.false]

theorem recv_took {es : List (Term × Term)} {rc hd t w b u : Int} {q : Term} {ns : List Int}
    (R : Recv es rc hd t w b u q ns) (z : Int) (hz : 0 ≤ z) (hb : u + z ≤ b) (q' : Term)
    (hq' : Q q' (ns.map .integer ++ [.integer z])) :
    Recv (Term.mapPut (.atom "sizes") q'
      (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "received") (.integer (rc + 1)) es)))
      (rc + 1) hd t w b (u + z) q' (ns ++ [z]) := by
  obtain ⟨lr, lh, lt, lw, lb, lu, lq, hq, hnn, hlen, hsum, h0, h1, h2, h3, h4, h5⟩ := R
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, by simpa using hq', ?_, ?_, ?_, h0, h1, by omega, h3, h4, hb⟩
  all_goals first
    | (simp [lr, lh, lt, lw, lb, lu, lq]; done)
    | (simp [lr, lh, lt, lw, lb, lu, lq] <;> decide)
    | skip
  · intro n hn; simp at hn; rcases hn with hn | rfl
    · exact hnn n hn
    · exact hz
  · simp; omega
  · simp [hsum]

theorem t_arrived_total (r x size : Term)
    (requires : «arrived_total:requires/3» r x size = .ok Term.true) :
    «arrived_total:ensures/3» r x size = .ok Term.true := by
  obtain ⟨hrq, z, rfl, hz⟩ := req_size requires
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, R⟩ := recv_shape r hrq
  obtain ⟨q', ei, -⟩ := in_Q R.2.2.2.2.2.2.2.1 (.integer z)
  simp only [«arrived_total:ensures/3», arrived_eq R x z hz q' ei]
  by_cases e : x = .integer (rc + 1) <;> by_cases o : w ≤ rc - hd ∨ b < u + z <;>
    simp [e, o, «arrived_result?/1»]

theorem t_check_total (r x : Term)
    (requires : «check_total:requires/2» r x = .ok Term.true) :
    «check_total:ensures/2» r x = .ok Term.true := by
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, hr, -⟩ := recv_shape r requires
  simp [«check_total:ensures/2», Elixir.Hermetic.Casts.«check/2», Term.getMapKeys_map, hr, eqx_dec]
  by_cases e : x = .integer rc <;> simp [e, «check_result?/1», Term.true, Term.false]

theorem t_arrived_window (r size : Term)
    (requires : «arrived_window:requires/2» r size = .ok Term.true) :
    «arrived_window:ensures/2» r size = .ok Term.true := by
  simp only [«arrived_window:requires/2»] at requires
  obtain ⟨hs, g⟩ := andAlso_true requires
  obtain ⟨hrq, z, rfl, hz⟩ := req_size hs
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, R⟩ := recv_shape r hrq
  obtain ⟨q', ei, -⟩ := in_Q R.2.2.2.2.2.2.2.1 (.integer z)
  have R' := R
  obtain ⟨hr, hh, ht, hw, -⟩ := R'
  simp [Term.getMapKeys_map, hr, hh, hw] at g
  simp [«arrived_window:ensures/2», arrived_eq R _ z hz q' ei, Term.getMapKeys_map, hr, g]

theorem t_arrived_bytes (r size : Term)
    (requires : «arrived_bytes:requires/2» r size = .ok Term.true) :
    «arrived_bytes:ensures/2» r size = .ok Term.true := by
  simp only [«arrived_bytes:requires/2»] at requires
  obtain ⟨hs, g⟩ := andAlso_true requires
  obtain ⟨hrq, z, rfl, hz⟩ := req_size hs
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, R⟩ := recv_shape r hrq
  obtain ⟨q', ei, -⟩ := in_Q R.2.2.2.2.2.2.2.1 (.integer z)
  have R' := R
  obtain ⟨hr, hh, ht, hw, hb, hu, -⟩ := R'
  simp [Term.getMapKeys_map, hb, hu] at g
  simp [«arrived_bytes:ensures/2», arrived_eq R _ z hz q' ei, Term.getMapKeys_map, hr, g]

theorem t_arrived_order (r x size : Term)
    (requires : «arrived_order:requires/3» r x size = .ok Term.true) :
    «arrived_order:ensures/3» r x size = .ok Term.true := by
  simp only [«arrived_order:requires/3»] at requires
  obtain ⟨hs, hok⟩ := andAlso_true requires
  obtain ⟨hrq, z, rfl, hz⟩ := req_size hs
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, R⟩ := recv_shape r hrq
  obtain ⟨q', ei, hq'⟩ := in_Q R.2.2.2.2.2.2.2.1 (.integer z)
  rw [arrived_eq R x z hz q' ei] at hok
  simp only [«arrived_order:ensures/3», arrived_eq R x z hz q' ei]
  have R' := R
  obtain ⟨hr, hh, ht, hw, hb, hu, hsq, hq, -⟩ := R'
  by_cases e : x = .integer (rc + 1) <;> by_cases o : w ≤ rc - hd ∨ b < u + z <;>
    simp [e, o, «ok?/1»] at hok ⊢
  have st := recv_true (recv_took R z hz (by omega) q' hq')
  have u1 := upd (.integer (rc + 1)) hr
  have u2 : Erlang.maps.«update/3» (.atom "used") (.integer (u + z))
      (.map (Term.mapPut (.atom "received") (.integer (rc + 1)) es)) =
      .ok (.map (Term.mapPut (.atom "used") (.integer (u + z))
        (Term.mapPut (.atom "received") (.integer (rc + 1)) es))) :=
    upd (v := .integer u) _ (by simp [hu])
  have u3 : Erlang.maps.«update/3» (.atom "sizes") q'
      (.map (Term.mapPut (.atom "used") (.integer (u + z))
        (Term.mapPut (.atom "received") (.integer (rc + 1)) es))) =
      .ok (took es (.integer (rc + 1)) u z q') :=
    upd (v := q) _ (by simp [hsq])
  simp [«arrived_ok?/4», Term.getMapKeys_map, hr, hh, hw, hb, hu, hsq, u1, u2, u3, st,
    to_list_Q hq, to_list_Q hq', Term.true]
  refine ⟨by omega, by omega, ?_⟩
  rw [Erlang.erlang.«++/2_lists»]
  simp [Term.true]

theorem t_due_exact (r : Term)
    (requires : «due_exact:requires/1» r = .ok Term.true) :
    «due_exact:ensures/1» r = .ok Term.true := by
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, hr, hh, ht, hw, -, -, -, -, -, -, -, h0, h1, h2, h3, -⟩ :=
    recv_shape r requires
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
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, hr, hh, ht, hw, -⟩ := recv_shape r hrq
  simp [Term.getMapKeys_map, hr, hh, ht, Erlang.erlang.«==/2»] at g g'
  subst g
  simp [«due_caught_up:ensures/1», Elixir.Hermetic.Casts.«due/1», Term.getMapKeys_map, hr, hh, ht, hw,
    upd _ ht, «ack?/1», Erlang.erlang.«==/2», g']

theorem t_handled_next (r : Term)
    (requires : «handled_next:requires/1» r = .ok Term.true) :
    «handled_next:ensures/1» r = .ok Term.true := by
  simp only [«handled_next:requires/1»] at requires
  obtain ⟨hrq, g⟩ := andAlso_true requires
  obtain ⟨es, rc, hd, t, w, b, u, q, ns, rfl, R⟩ := recv_shape r hrq
  obtain ⟨hr, hh, ht, hw, hb, hu, hsq, hq, hnn, hlen, hsum, h0, h1, h2, h3, h4, h5⟩ := R
  simp [Term.getMapKeys_map, hr, hh] at g
  obtain ⟨n, ns, rfl⟩ : ∃ n ns', ns = n :: ns' := by
    cases ns with
    | nil => simp at hlen; omega
    | cons n ns' => exact ⟨n, ns', rfl⟩
  have hn : 0 ≤ n := hnn n (by simp)
  have hq0 : Q q (.integer n :: ns.map .integer) := by simpa using hq
  obtain ⟨q', ed, hq'⟩ := drop_Q hq0
  have R' : Recv (Term.mapPut (.atom "sizes") q'
      (Term.mapPut (.atom "used") (.integer (u - n)) (Term.mapPut (.atom "handled") (.integer (hd + 1)) es)))
      rc (hd + 1) t w b (u - n) q' ns := by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, hq', fun m hm => hnn m (by simp [hm]), ?_, ?_, h0, by omega,
      by omega, h3, h4, by omega⟩
    all_goals first
      | (simp [hr, hh, ht, hw, hb, hu, hsq]; done)
      | (simp [hr, hh, ht, hw, hb, hu, hsq] <;> decide)
      | skip
    · simp at hlen; omega
    · simp at hsum; omega
  have st := recv_true R'
  have u1 := upd (.integer (hd + 1)) hh
  have u2 : Erlang.maps.«update/3» (.atom "used") (.integer (u - n))
      (.map (Term.mapPut (.atom "handled") (.integer (hd + 1)) es)) =
      .ok (.map (Term.mapPut (.atom "used") (.integer (u - n))
        (Term.mapPut (.atom "handled") (.integer (hd + 1)) es))) :=
    upd (v := .integer u) _ (by simp [hu])
  have u3 : Erlang.maps.«update/3» (.atom "sizes") q'
      (.map (Term.mapPut (.atom "used") (.integer (u - n))
        (Term.mapPut (.atom "handled") (.integer (hd + 1)) es))) =
      .ok (.map (Term.mapPut (.atom "sizes") q' (Term.mapPut (.atom "used") (.integer (u - n))
        (Term.mapPut (.atom "handled") (.integer (hd + 1)) es)))) :=
    upd (v := q) _ (by simp [hsq])
  simp [«handled_next:ensures/1», Elixir.Hermetic.Casts.«handled/2», «handled_ok?/2», Term.getMapKeys_map,
    hr, hh, hu, hsq, peek_cons hq0, ed, u1, u2, u3, st, to_list_Q hq0, to_list_Q hq',
    Erlang.erlang.«==/2», Erlang.erlang.«hd/1», Erlang.erlang.«tl/1», show hd + 1 ≤ rc by omega,
    Term.true]

end Elixir.Hermetic.CastsLawsTest
