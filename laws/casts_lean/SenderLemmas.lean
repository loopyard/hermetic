module

public import Lynx
public import Elixir.Hermetic.CastsLawsTest
public import Erlang.program
public import CastsLemmas
public import QueueLemmas

/-! Lemmas for the sender laws in `casts_laws_test.exs`. `Num L f t` says `L`
is the triples `{f, _, size} .. {t, _, size}`, in order, each size a
non-negative integer; `bytesOf L` adds up their sizes; `Snd es nx a w b u q L`
says a map's entries hold a well-formed sender whose queue `q` holds `L`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CastsLawsTest
open Lynx

def Num : List Term → Int → Int → Prop
  | [], f, t => f = t + 1
  | x :: L, f, t => ∃ m z, x = .tuple #[.integer f, m, .integer z] ∧ 0 ≤ z ∧ Num L (f + 1) t

def size3 : Term → Int
  | .tuple ⟨[_, _, .integer z]⟩ => z
  | _ => 0

def bytesOf (L : List Term) : Int := (L.map size3).sum

def Snd (es : List (Term × Term)) (nx a w b u : Int) (q : Term) (L : List Term) : Prop :=
  Term.mapLookup es (.atom "next") = some (.integer nx) ∧
  Term.mapLookup es (.atom "acked") = some (.integer a) ∧
  Term.mapLookup es (.atom "window") = some (.integer w) ∧
  Term.mapLookup es (.atom "bytes") = some (.integer b) ∧
  Term.mapLookup es (.atom "used") = some (.integer u) ∧
  Term.mapLookup es (.atom "unacked") = some q ∧
  Q q L ∧ Num L (a + 1) nx ∧ u = bytesOf L ∧ 0 ≤ a ∧ a ≤ nx ∧ 0 < w ∧ 0 < b ∧ u ≤ b

theorem bytesOf_cons (f : Int) (m : Term) (z : Int) (L : List Term) :
    bytesOf (.tuple #[.integer f, m, .integer z] :: L) = z + bytesOf L := by
  simp [bytesOf, size3]

theorem numbered_of_Num : ∀ (L : List Term) (f t : Int), Num L f t →
    «numbered?/3» (Term.list L) (.integer f) (.integer t) = .ok (.atom "true")
  | [], f, t, h => by simp [Num] at h; simp [«numbered?/3», Term.list, h, Term.true]
  | x :: L, f, t, ⟨m, z, hx, hz, h⟩ => by
    subst hx
    have := numbered_of_Num L (f + 1) t h
    simp [«numbered?/3», Term.list, Term.true, hz] at this ⊢
    exact this

theorem Num_of_numbered : ∀ (L : List Term) (f t : Int),
    «numbered?/3» (Term.list L) (.integer f) (.integer t) = .ok (.atom "true") → Num L f t
  | [], f, t, h => by simp [«numbered?/3», Term.list, Term.true, Term.false] at h; exact h
  | x :: L, f, t, h => by
    by_cases hx : ∃ s m z, x = .tuple #[s, m, .integer z] ∧ 0 ≤ z
    · obtain ⟨s, m, z, rfl, hz⟩ := hx
      have h' := h
      simp only [Term.list] at h'
      simp [«numbered?/3», hz, Erlang.erlang.«is_integer/1»] at h'
      obtain ⟨h1, h2⟩ := h'
      rw [eqx_int] at h1
      subst h1
      exact ⟨m, z, rfl, hz, Num_of_numbered L (f + 1) t h2⟩
    · exfalso
      by_cases h3 : ∃ s m sz, x = .tuple #[s, m, sz]
      · obtain ⟨s, m, sz, rfl⟩ := h3
        cases sz <;> simp_all [«numbered?/3», Term.list, Erlang.erlang.«is_integer/1»]
      · simp only [Term.list] at h
        rw [«numbered?/3».eq_def] at h
        split at h
        · simp at *
        · simp only at h
          split at h
          · rename_i heq
            simp at heq
            exact h3 ⟨_, _, _, heq.1⟩
          · simp [pure, Except.pure] at h

theorem total_Num : ∀ (L : List Term) (f t : Int), Num L f t →
    «total/1» (Term.list L) = .ok (.integer (bytesOf L))
  | [], _, _, _ => by simp [«total/1», Term.list, bytesOf]
  | x :: L, f, t, ⟨m, z, hx, _, h⟩ => by
    subst hx
    have ih := total_Num L (f + 1) t h
    simp [«total/1», Term.list, ih, bytesOf_cons]

theorem send_shape (s : Term) (h : «sender?/1» s = .ok (.atom "true")) :
    ∃ es nx a w b u q L, s = .map es ∧ Snd es nx a w b u q L := by
  unfold «sender?/1» at h
  simp only at h
  split at h
  · rename_i va vb vn q vu vw hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨la, lb, ln, lq, lu, lw, -⟩ := hl
    obtain ⟨g, bd⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨i4, g⟩ := andAlso_true g
    obtain ⟨i5, g⟩ := andAlso_true g
    obtain ⟨nx, rfl⟩ := int_of _ i1
    obtain ⟨a, rfl⟩ := int_of _ i2
    obtain ⟨w, rfl⟩ := int_of _ i3
    obtain ⟨b, rfl⟩ := int_of _ i4
    obtain ⟨u, rfl⟩ := int_of _ i5
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨g3, g⟩ := andAlso_true g
    obtain ⟨g4, g5⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3 g4 g5
    obtain ⟨bd, bt⟩ := andAlso_true bd
    obtain ⟨-, bn⟩ := andAlso_true bd
    cases ht : Erlang.queue.«to_list/1» q with
    | error e => simp [ht] at bn
    | ok v =>
      simp [ht] at bn bt
      obtain ⟨R, F, rfl, rfl⟩ := to_list_ok ht
      have hn := Num_of_numbered _ _ _ bn
      rw [total_Num _ _ _ hn] at bt
      simp [Term.true, Term.false] at bt
      exact ⟨es, nx, a, w, b, u, _, _, rfl, ln, la, lw, lb, lu, lq, ⟨R, F, rfl, rfl⟩,
        hn, bt, g1, g2, g3, g4, g5⟩
  · simp at h

theorem Num_length : ∀ (L : List Term) (f t : Int), Num L f t → (L.length : Int) = t - f + 1
  | [], f, t, h => by simp [Num] at h; simp; omega
  | x :: L, f, t, ⟨_, _, _, _, h⟩ => by have := Num_length L (f + 1) t h; simp; omega

theorem Num_drop : ∀ (L : List Term) (f t : Int) (j : Nat), Num L f t → j ≤ L.length →
    Num (L.drop j) (f + j) t
  | L, f, t, 0, h, _ => by simpa using h
  | [], f, t, j + 1, h, hj => by simp at hj
  | x :: L, f, t, j + 1, ⟨_, _, _, _, h⟩, hj => by
    have := Num_drop L (f + 1) t j h (by simp at hj; omega)
    simp only [List.drop_succ_cons]
    have e : f + 1 + (j : Int) = f + ((j + 1 : Nat) : Int) := by omega
    rwa [e] at this

/-- Letting casts go never adds bytes. -/
theorem bytes_drop_le : ∀ (L : List Term) (f t : Int) (j : Nat), Num L f t →
    bytesOf (L.drop j) ≤ bytesOf L
  | L, _, _, 0, _ => by simp
  | [], _, _, _ + 1, _ => by simp
  | x :: L, f, t, j + 1, ⟨m, z, hx, hz, h⟩ => by
    subst hx
    have := bytes_drop_le L (f + 1) t j h
    simp only [List.drop_succ_cons, bytesOf_cons]
    omega

theorem drop3 : ∀ (L : List Term) (q : Term) (f t n u : Int), Q q L → Num L f t → f - 1 ≤ n → n ≤ t →
    ∃ q' v, Elixir.Hermetic.Casts.«drop/3» q (.integer n) (.integer u) = .ok (.tuple #[q', .integer v]) ∧
      Q q' (L.drop (n - f + 1).toNat) ∧ v = u - bytesOf L + bytesOf (L.drop (n - f + 1).toNat)
  | [], q, f, t, n, u, hq, hn, h1, h2 => by
    refine ⟨q, u, ?_, by simpa using hq, by simp [bytesOf]⟩
    rw [Elixir.Hermetic.Casts.«drop/3»]
    simp [peek_nil hq]
  | x :: L, q, f, t, n, u, hq, ⟨m, z, hx, hz, hn⟩, h1, h2 => by
    subst hx
    by_cases c : f ≤ n
    · obtain ⟨q1, e1, hq1⟩ := drop_Q hq
      obtain ⟨q2, v, e2, hq2, hv⟩ := drop3 L q1 (f + 1) t n (u - z) hq1 hn (by omega) h2
      have k : (n - f + 1).toNat = (n - (f + 1) + 1).toNat + 1 := by omega
      refine ⟨q2, v, ?_, ?_, ?_⟩
      · rw [Elixir.Hermetic.Casts.«drop/3»]
        simp [peek_cons hq, c, e1, e2]
      · rw [k, List.drop_succ_cons]
        exact hq2
      · rw [k, List.drop_succ_cons, bytesOf_cons, hv]
        omega
    · have k : (n - f + 1).toNat = 0 := by omega
      refine ⟨q, u, ?_, ?_, ?_⟩
      · rw [Elixir.Hermetic.Casts.«drop/3»]
        simp [peek_cons hq, c]
      · rw [k]; simpa using hq
      · rw [k]; simp

/-- The sender `acked/2` returns when it lets go up to `n`. -/
abbrev acked_map (es : List (Term × Term)) (n : Int) (q' : Term) (v : Int) : Term :=
  .map (Term.mapPut (.atom "used") (.integer v)
    (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es)))

theorem acked_good {es : List (Term × Term)} {nx a w b u : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w b u q L) (n : Int) (h1 : a ≤ n) (h2 : n ≤ nx) :
    ∃ q', Q q' (L.drop (n - a).toNat) ∧
      Elixir.Hermetic.Casts.«acked/2» (.map es) (.integer n) =
        .ok (.tuple #[.atom "ok", acked_map es n q' (bytesOf (L.drop (n - a).toNat))]) := by
  obtain ⟨ln, la, lw, lb, lu, lq, hq, hn, hu, g1, g2, g3, g4, g5⟩ := S
  obtain ⟨q', v, e, hq', hv⟩ := drop3 L q (a + 1) nx n u hq hn (by omega) h2
  rw [show n - (a + 1) + 1 = n - a by omega] at hq' hv
  replace hv : v = bytesOf (L.drop (n - a).toNat) := by omega
  refine ⟨q', hq', ?_⟩
  have u1 := upd (.integer n) la
  have u2 : Erlang.maps.«update/3» (.atom "unacked") q' (.map (Term.mapPut (.atom "acked") (.integer n) es)) =
      .ok (.map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es))) :=
    upd (v := q) q' (by simp [lq])
  have u3 : Erlang.maps.«update/3» (.atom "used") (.integer v)
      (.map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es))) =
      .ok (acked_map es n q' v) :=
    upd (v := .integer u) _ (by simp [lu])
  rw [← hv]
  simp [Elixir.Hermetic.Casts.«acked/2», Term.getMapKeys_map, la, ln, lq, lu, h1, h2, e, u1, u2, u3]

theorem acked_bad {es : List (Term × Term)} {nx a w b u : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w b u q L) (x : Term) (h : ¬ ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx) :
    Elixir.Hermetic.Casts.«acked/2» (.map es) x = .ok (.tuple #[.atom "error", .atom "bad_ack"]) := by
  obtain ⟨ln, la, -⟩ := S
  cases x <;> simp [Elixir.Hermetic.Casts.«acked/2», Term.getMapKeys_map, la, ln, Erlang.erlang.«is_integer/1»]
  rename_i n
  by_cases c1 : a ≤ n <;> by_cases c2 : n ≤ nx <;> simp [c1, c2] <;> simp_all

theorem send_true {es : List (Term × Term)} {nx a w b u : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w b u q L) : «sender?/1» (.map es) = .ok Term.true := by
  obtain ⟨ln, la, lw, lb, lu, lq, hq, hn, rfl, g1, g2, g3, g4, g5⟩ := S
  have nb := numbered_of_Num L (a + 1) nx hn
  have tb := total_Num L (a + 1) nx hn
  simp [«sender?/1», Term.getMapKeys_map, la, ln, lq, lw, lb, lu, g1, g2, g3, g4, g5, is_queue_Q hq,
    to_list_Q hq, nb, tb, Term.true]

theorem snd_acked {es : List (Term × Term)} {nx a w b u : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w b u q L) (n : Int) (h1 : a ≤ n) (h2 : n ≤ nx) (q' : Term)
    (hq' : Q q' (L.drop (n - a).toNat)) :
    Snd (Term.mapPut (.atom "used") (.integer (bytesOf (L.drop (n - a).toNat)))
        (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es)))
      nx n w b (bytesOf (L.drop (n - a).toNat)) q' (L.drop (n - a).toNat) := by
  obtain ⟨ln, la, lw, lb, lu, lq, hq, hn, hu, g1, g2, g3, g4, g5⟩ := S
  have hl := Num_length L (a + 1) nx hn
  have hd := Num_drop L (a + 1) nx (n - a).toNat hn (by omega)
  have hle := bytes_drop_le L (a + 1) nx (n - a).toNat hn
  rw [show a + 1 + ((n - a).toNat : Int) = n + 1 by omega] at hd
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hq', hd, rfl, by omega, h2, g3, g4, by omega⟩ <;>
    simp [ln, la, lw, lb, lu, lq] <;> decide

theorem t_acked_total (s x : Term)
    (requires : «acked_total:requires/2» s x = .ok Term.true) :
    «acked_total:ensures/2» s x = .ok Term.true := by
  obtain ⟨es, nx, a, w, b, u, q, L, rfl, S⟩ := send_shape s requires
  by_cases c : ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx
  · obtain ⟨n, rfl, h1, h2⟩ := c
    obtain ⟨q', -, e⟩ := acked_good S n h1 h2
    simp [«acked_total:ensures/2», e, «acked_result?/1»]
  · simp [«acked_total:ensures/2», acked_bad S x c, «acked_result?/1»]

theorem t_acked_range (s x : Term)
    (requires : «acked_range:requires/2» s x = .ok Term.true) :
    «acked_range:ensures/2» s x = .ok Term.true := by
  simp only [«acked_range:requires/2»] at requires
  obtain ⟨hs, hok⟩ := andAlso_true requires
  obtain ⟨es, nx, a, w, b, u, q, L, rfl, S⟩ := send_shape s hs
  by_cases c : ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx
  · obtain ⟨n, rfl, h1, h2⟩ := c
    obtain ⟨q', hq', e⟩ := acked_good S n h1 h2
    have S' := snd_acked S n h1 h2 q' hq'
    have st := send_true S'
    obtain ⟨ln, la, -⟩ := S
    simp [«acked_range:ensures/2», e, «acked_ok?/3», Term.getMapKeys_map, ln, la, h1, h2, st]
    done
  · simp [acked_bad S x c, «ok?/1»] at hok

/-- What `next/2` says, from the counts it reads. -/
theorem next_eq {es : List (Term × Term)} {nx a w b u : Int}
    (ln : Term.mapLookup es (.atom "next") = some (.integer nx))
    (la : Term.mapLookup es (.atom "acked") = some (.integer a))
    (lw : Term.mapLookup es (.atom "window") = some (.integer w))
    (lb : Term.mapLookup es (.atom "bytes") = some (.integer b))
    (lu : Term.mapLookup es (.atom "used") = some (.integer u)) (z : Int) (hz : 0 ≤ z) :
    Elixir.Hermetic.Casts.«next/2» (.map es) (.integer z) =
      if b < z then .ok (.tuple #[.atom "error", .atom "too_big"])
      else if w ≤ nx - a ∨ b < u + z then .ok (.tuple #[.atom "error", .atom "busy"])
      else .ok (.tuple #[.atom "ok", .integer (nx + 1)]) := by
  simp [Elixir.Hermetic.Casts.«next/2», Term.getMapKeys_map, la, ln, lw, lb, lu, hz]
  by_cases c1 : b < z <;> by_cases c2 : w ≤ nx - a <;> by_cases c3 : b < u + z <;>
    simp [c1, c2, c3, Term.true, Term.false]

theorem t_next_busy (s size : Term)
    (requires : «next_busy:requires/2» s size = .ok Term.true) :
    «next_busy:ensures/2» s size = .ok Term.true := by
  obtain ⟨hc, z, rfl, hz⟩ := req_size requires
  unfold «counts?/1» at hc
  simp only at hc
  split at hc
  · rename_i hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨la, lb, ln, lu, lw, -⟩ := hl
    have g := guard_true hc
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨i4, g⟩ := andAlso_true g
    obtain ⟨i5, g⟩ := andAlso_true g
    obtain ⟨nx, rfl⟩ := int_of _ i1
    obtain ⟨a, rfl⟩ := int_of _ i2
    obtain ⟨w, rfl⟩ := int_of _ i3
    obtain ⟨b, rfl⟩ := int_of _ i4
    obtain ⟨u, rfl⟩ := int_of _ i5
    simp only [«next_busy:ensures/2», next_eq ln la lw lb lu z hz]
    by_cases c1 : b < z <;> by_cases c2 : w ≤ nx - a ∨ b < u + z <;>
      simp [c1, c2, «next_ok?/3», Term.getMapKeys_map, la, ln, lw, lb, lu, Term.true] <;> omega
  · simp at hc

def mid3 : Term → Term
  | .tuple ⟨[_, m, _]⟩ => m
  | t => t

def Triples (L : List Term) : Prop := ∀ x ∈ L, ∃ a b c, x = .tuple #[a, b, c]

theorem Triples_of_Num : ∀ (L : List Term) (f t : Int), Num L f t → Triples L
  | [], _, _, _ => by simp [Triples]
  | x :: L, f, t, ⟨m, z, hx, _, h⟩ => by
    have := Triples_of_Num L (f + 1) t h
    intro y hy
    simp at hy
    rcases hy with rfl | hy
    · exact ⟨_, _, _, hx⟩
    · exact this y hy

abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k

theorem foldl_unack (k : Nat) : ∀ (L acc : List Term), Triples L →
    Elixir.Enum.«-reduce/3-lists^foldl/2-/3» (D k) (Term.list L) (Term.list acc)
      (.function false "Elixir.Hermetic.Casts" "-unacknowledged/1-fun-0-" 2 #[]) =
      .ok (Term.list ((L.map mid3).reverse ++ acc))
  | [], acc, _ => by
    simp [Elixir.Enum.«-reduce/3-lists^foldl/2-/3», Term.list, Erlang.erlang.«is_function/2», Term.true]
  | x :: L, acc, hp => by
    obtain ⟨a, b, c, rfl⟩ := hp x (by simp)
    have ih := foldl_unack k L (b :: acc) (fun y hy => hp y (by simp [hy]))
    rw [show Term.list (.tuple #[a, b, c] :: L) = .cons (.tuple #[a, b, c]) (Term.list L) from rfl,
      Elixir.Enum.«-reduce/3-lists^foldl/2-/3»]
    simp [Elixir.Hermetic.Casts.«-unacknowledged/1-fun-0-/2», mid3]
    simpa [Term.list] using ih

theorem reverse1 (l : List Term) : Erlang.lists.«reverse/1» (Term.list l) = .ok (Term.list l.reverse) := by
  match l with
  | [] => rfl
  | [a] => rfl
  | [a, b] => rfl
  | a :: b :: c :: rest =>
    simp only [Term.list, Erlang.lists.«reverse/1»]
    have := Erlang.lists.«reverse/2_lists» (c :: rest) [b, a]
    simp only [Term.list] at this
    rw [this]
    simp [Term.list]

theorem unack (k : Nat) {es : List (Term × Term)} {q : Term} {L : List Term}
    (lq : Term.mapLookup es (.atom "unacked") = some q) (hq : Q q L) (hp : Triples L) :
    Elixir.Hermetic.Casts.«unacknowledged/1» (D k) (.map es) = .ok (Term.list (L.map mid3)) := by
  have f := foldl_unack k L [] hp
  simp [Term.list] at f
  simp [Elixir.Hermetic.Casts.«unacknowledged/1», Term.getMapKeys_map, lq, to_list_Q hq,
    Elixir.Enum.«reduce/3», is_list_list, f, reverse1]

theorem above_Num : ∀ (L : List Term) (f t n : Int), Num L f t →
    «above/2» (Term.list L) (.integer n) = .ok (Term.list ((L.drop (n - f + 1).toNat).map mid3))
  | [], _, _, _, _ => by simp [«above/2», Term.list]
  | x :: L, f, t, n, ⟨m, z, hx, _, h⟩ => by
    subst hx
    have ih := above_Num L (f + 1) t n h
    rw [show Term.list (.tuple #[.integer f, m, .integer z] :: L) =
      .cons (.tuple #[.integer f, m, .integer z]) (Term.list L) from rfl]
    rw [«above/2».eq_def]
    by_cases c : n < f
    · simp [c, ih]
      have e1 : (n - f + 1).toNat = 0 := by omega
      have e2 : (n - (f + 1) + 1).toNat = 0 := by omega
      simp [e1, e2, mid3, Term.list]
    · simp [c, ih]
      have e1 : (n - f + 1).toNat = (n - (f + 1) + 1).toNat + 1 := by omega
      simp [e1]

theorem t_acked_unacknowledged (s x : Term)
    (requires : «acked_unacknowledged:requires/2» s x = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «acked_unacknowledged:ensures/2» Erlang.program.fun_table depth s x = .ok Term.true := by
  simp only [«acked_unacknowledged:requires/2»] at requires
  obtain ⟨hs, hok⟩ := andAlso_true requires
  obtain ⟨es, nx, a, w, b, u, q, L, rfl, S⟩ := send_shape s hs
  refine ⟨0, fun k _ => ?_⟩
  by_cases c : ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx
  · obtain ⟨n, rfl, h1, h2⟩ := c
    obtain ⟨q', hq', e⟩ := acked_good S n h1 h2
    have S' := snd_acked S n h1 h2 q' hq'
    obtain ⟨-, -, -, -, -, lq', hq2, hn2, -⟩ := S'
    have u := unack k lq' hq2 (Triples_of_Num _ _ _ hn2)
    obtain ⟨ln, la, lw, lb, lu, lq, hq, hn, -⟩ := S
    have ab := above_Num L (a + 1) nx n hn
    rw [show n - (a + 1) + 1 = n - a by omega] at ab
    simp only [Lynx.apply_eq]
    simp [«acked_unacknowledged:ensures/2», e, «unacked_ok?/3», u, Term.getMapKeys_map, lq, to_list_Q hq, ab,
      Term.true]
  · simp [acked_bad S x c, «ok?/1»] at hok

theorem Num_append : ∀ (L : List Term) (f t : Int) (m : Term) (z : Int), 0 ≤ z → Num L f t →
    Num (L ++ [.tuple #[.integer (t + 1), m, .integer z]]) f (t + 1)
  | [], f, t, m, z, hz, h => by simp only [Num] at h; subst h; exact ⟨m, z, rfl, hz, rfl⟩
  | x :: L, f, t, m, z, hz, ⟨m', z', hx, hz', h⟩ => ⟨m', z', hx, hz', Num_append L (f + 1) t m z hz h⟩

theorem bytesOf_append (L : List Term) (x : Term) : bytesOf (L ++ [x]) = bytesOf L + size3 x := by
  simp [bytesOf]

theorem t_sent_appends (s m size : Term)
    (requires : «sent_appends:requires/3» s m size = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «sent_appends:ensures/3» Erlang.program.fun_table depth s m size = .ok Term.true := by
  simp only [«sent_appends:requires/3»] at requires
  obtain ⟨hs, hok⟩ := andAlso_true requires
  obtain ⟨hss, z, rfl, hz⟩ := req_size hs
  obtain ⟨es, nx, a, w, b, u, q, L, rfl, S⟩ := send_shape s hss
  refine ⟨0, fun k _ => ?_⟩
  have S0 := S
  obtain ⟨ln, la, lw, lb, lu, lq, hq, hn, hu, g1, g2, g3, g4, g5⟩ := S0
  have hb : u + z ≤ b := by
    rw [next_eq ln la lw lb lu z hz] at hok
    by_cases c1 : b < z <;> by_cases c2 : w ≤ nx - a ∨ b < u + z <;> simp [c1, c2, «ok?/1»] at hok
    omega
  obtain ⟨q', ei, hq'⟩ := in_Q hq (.tuple #[.integer (nx + 1), m, .integer z])
  have hn' := Num_append L (a + 1) nx m z hz hn
  have S' : Snd (Term.mapPut (.atom "unacked") q'
        (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "next") (.integer (nx + 1)) es)))
      (nx + 1) a w b (u + z) q' (L ++ [.tuple #[.integer (nx + 1), m, .integer z]]) := by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hq', hn', by simp [bytesOf_append, size3, hu], g1, by omega, g3, g4, hb⟩ <;>
      simp [ln, la, lw, lb, lu, lq] <;> decide
  have u1 := unack k lq hq (Triples_of_Num _ _ _ hn)
  have u2 := unack k S'.2.2.2.2.2.1 hq' (Triples_of_Num _ _ _ hn')
  have st := send_true S'
  have p1 := upd (.integer (nx + 1)) ln
  have p2 : Erlang.maps.«update/3» (.atom "used") (.integer (u + z))
      (.map (Term.mapPut (.atom "next") (.integer (nx + 1)) es)) =
      .ok (.map (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "next") (.integer (nx + 1)) es))) :=
    upd (v := .integer u) _ (by simp [lu])
  have p3 : Erlang.maps.«update/3» (.atom "unacked") q'
      (.map (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "next") (.integer (nx + 1)) es))) =
      .ok (.map (Term.mapPut (.atom "unacked") q'
        (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "next") (.integer (nx + 1)) es)))) :=
    upd (v := q) q' (by simp [lq])
  have sent : Elixir.Hermetic.Casts.«sent/4» (.map es) (.integer (nx + 1)) m (.integer z) =
      .ok (.map (Term.mapPut (.atom "unacked") q'
        (Term.mapPut (.atom "used") (.integer (u + z)) (Term.mapPut (.atom "next") (.integer (nx + 1)) es)))) := by
    simp [Elixir.Hermetic.Casts.«sent/4», Term.getMapKeys_map, ln, lu, lq, hz, ei, p1, p2, p3]
  simp only [Lynx.apply_eq]
  simp [«sent_appends:ensures/3», Term.getMapKeys_map, ln, sent, u1, u2, st, mid3, Term.true]
  rw [Erlang.erlang.«++/2_lists»]
  simp

end Elixir.Hermetic.CastsLawsTest
