module

public import Lynx
public import Elixir.Hermetic.CastsLawsTest
public import Erlang.program
public import CastsLemmas
public import QueueLemmas

/-! Lemmas for the sender laws in `casts_laws_test.exs`. `Num L f t` says `L`
is the pairs `{f, _} .. {t, _}`, in order; `Snd es nx a w q L` says a map's
entries hold a well-formed sender whose queue `q` holds `L`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CastsLawsTest
open Lynx

def Num : List Term → Int → Int → Prop
  | [], f, t => f = t + 1
  | x :: L, f, t => ∃ m, x = .tuple #[.integer f, m] ∧ Num L (f + 1) t

def Snd (es : List (Term × Term)) (nx a w : Int) (q : Term) (L : List Term) : Prop :=
  Term.mapLookup es (.atom "next") = some (.integer nx) ∧
  Term.mapLookup es (.atom "acked") = some (.integer a) ∧
  Term.mapLookup es (.atom "window") = some (.integer w) ∧
  Term.mapLookup es (.atom "unacked") = some q ∧
  Q q L ∧ Num L (a + 1) nx ∧ 0 ≤ a ∧ a ≤ nx ∧ 0 < w

theorem numbered_of_Num : ∀ (L : List Term) (f t : Int), Num L f t →
    «numbered?/3» (Term.list L) (.integer f) (.integer t) = .ok (.atom "true")
  | [], f, t, h => by simp [Num] at h; simp [«numbered?/3», Term.list, h, Term.true]
  | x :: L, f, t, ⟨m, hx, h⟩ => by
    subst hx
    have := numbered_of_Num L (f + 1) t h
    simp [«numbered?/3», Term.list, Term.true] at this ⊢
    exact this

theorem Num_of_numbered : ∀ (L : List Term) (f t : Int),
    «numbered?/3» (Term.list L) (.integer f) (.integer t) = .ok (.atom "true") → Num L f t
  | [], f, t, h => by simp [«numbered?/3», Term.list, Term.true, Term.false] at h; exact h
  | x :: L, f, t, h => by
    simp only [Term.list] at h
    rw [«numbered?/3».eq_def] at h
    split at h
    next => simp at *
    next _ seq m rest heq =>
      simp at heq
      obtain ⟨rfl, rfl⟩ := heq
      obtain ⟨h1, h2⟩ := andAlso_true h
      rw [eqx_int] at h1
      subst h1
      simp at h2
      exact ⟨m, rfl, Num_of_numbered L (f + 1) t h2⟩
    next => simp [pure, Except.pure] at h

theorem foldr_cons_list (l X : List Term) : List.foldr Term.cons (Term.list X) l = Term.list (l ++ X) := by
  induction l <;> simp_all [Term.list]

theorem to_list_ok {q v : Term} (h : Erlang.queue.«to_list/1» q = .ok v) :
    ∃ R F, q = .tuple #[Term.list R, Term.list F] ∧ v = Term.list (F ++ R.reverse) := by
  unfold Erlang.queue.«to_list/1» at h
  simp only at h
  split at h
  · rename_i vIn vOut
    simp only [Except.guard_eq, Except.tryWith] at h
    split at h
    · split at h
      · cases hr : Erlang.lists.«reverse/2» vIn .nil with
        | error e => simp [hr] at h
        | ok r =>
          simp [hr] at h
          obtain ⟨Rl, rfl⟩ := rev_proper _ _ _ hr
          rw [Erlang.lists.«reverse/2_list_nil»] at hr
          cases hr
          obtain ⟨Fl, rfl, rfl⟩ := Erlang.erlang.«++/2_eq_ok».mp h
          refine ⟨Rl, Fl, rfl, ?_⟩
          exact foldr_cons_list _ _
      · simp [Erlang.erlang.«error/2»] at h
    · simp at h
    · simp [Erlang.erlang.«error/2»] at h
  · simp [Erlang.erlang.«error/2»] at h

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

theorem send_shape (s : Term) (h : «sender?/1» s = .ok (.atom "true")) :
    ∃ es nx a w q L, s = .map es ∧ Snd es nx a w q L := by
  unfold «sender?/1» at h
  simp only at h
  split at h
  · rename_i a nx q w hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨la, ln, lq, lw, -⟩ := hl
    obtain ⟨g, b⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨⟨nx, rfl⟩, ⟨a, rfl⟩, ⟨w, rfl⟩⟩ := And.intro (int_of _ i1) (And.intro (int_of _ i2) (int_of _ i3))
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g3⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3
    obtain ⟨-, b⟩ := andAlso_true b
    cases ht : Erlang.queue.«to_list/1» q with
    | error e => simp [ht] at b
    | ok v =>
      simp [ht] at b
      obtain ⟨R, F, rfl, rfl⟩ := to_list_ok ht
      exact ⟨es, nx, a, w, _, _, rfl, ln, la, lw, lq, ⟨R, F, rfl, rfl⟩,
        Num_of_numbered _ _ _ b, g1, g2, g3⟩
  · simp at h

theorem Num_length : ∀ (L : List Term) (f t : Int), Num L f t → (L.length : Int) = t - f + 1
  | [], f, t, h => by simp [Num] at h; simp; omega
  | x :: L, f, t, ⟨_, _, h⟩ => by have := Num_length L (f + 1) t h; simp; omega

theorem Num_drop : ∀ (L : List Term) (f t : Int) (j : Nat), Num L f t → j ≤ L.length →
    Num (L.drop j) (f + j) t
  | L, f, t, 0, h, _ => by simpa using h
  | [], f, t, j + 1, h, hj => by simp at hj
  | x :: L, f, t, j + 1, ⟨_, _, h⟩, hj => by
    have := Num_drop L (f + 1) t j h (by simp at hj; omega)
    simp only [List.drop_succ_cons]
    have e : f + 1 + (j : Int) = f + ((j + 1 : Nat) : Int) := by omega
    rwa [e] at this

theorem drop2 : ∀ (L : List Term) (q : Term) (f t n : Int), Q q L → Num L f t → f - 1 ≤ n → n ≤ t →
    ∃ q', Elixir.Hermetic.Casts.«drop/2» q (.integer n) = .ok q' ∧ Q q' (L.drop (n - f + 1).toNat)
  | [], q, f, t, n, hq, hn, h1, h2 => by
    refine ⟨q, ?_, by simpa using hq⟩
    rw [Elixir.Hermetic.Casts.«drop/2»]
    simp [peek_nil hq]
  | x :: L, q, f, t, n, hq, ⟨m, hx, hn⟩, h1, h2 => by
    subst hx
    rw [Elixir.Hermetic.Casts.«drop/2»]
    simp [peek_cons hq]
    by_cases c : f ≤ n
    · obtain ⟨q1, e1, hq1⟩ := drop_Q hq
      obtain ⟨q2, e2, hq2⟩ := drop2 L q1 (f + 1) t n hq1 hn (by omega) h2
      refine ⟨q2, ?_, ?_⟩
      · simp [c, e1, e2]
      · have : (n - f + 1).toNat = (n - (f + 1) + 1).toNat + 1 := by omega
        rw [this, List.drop_succ_cons]
        exact hq2
    · refine ⟨q, ?_, ?_⟩
      · simp [c]
      · have : (n - f + 1).toNat = 0 := by omega
        rw [this]; simpa using hq

theorem acked_good {es : List (Term × Term)} {nx a w : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w q L) (n : Int) (h1 : a ≤ n) (h2 : n ≤ nx) :
    ∃ q', Q q' (L.drop (n - a).toNat) ∧
      Elixir.Hermetic.Casts.«acked/2» (.map es) (.integer n) =
        .ok (.tuple #[.atom "ok", .map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es))]) := by
  obtain ⟨ln, la, lw, lq, hq, hn, g1, g2, g3⟩ := S
  obtain ⟨q', e, hq'⟩ := drop2 L q (a + 1) nx n hq hn (by omega) h2
  rw [show n - (a + 1) + 1 = n - a by omega] at hq'
  refine ⟨q', hq', ?_⟩
  have u1 := upd (.integer n) la
  have u2 : Erlang.maps.«update/3» (.atom "unacked") q' (.map (Term.mapPut (.atom "acked") (.integer n) es)) =
      .ok (.map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es))) :=
    upd (v := q) q' (by simp [lq])
  simp [Elixir.Hermetic.Casts.«acked/2», Term.getMapKeys_map, la, ln, lq, h1, h2, e, u1, u2]

theorem acked_bad {es : List (Term × Term)} {nx a w : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w q L) (x : Term) (h : ¬ ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx) :
    Elixir.Hermetic.Casts.«acked/2» (.map es) x = .ok (.tuple #[.atom "error", .atom "bad_ack"]) := by
  obtain ⟨ln, la, lw, lq, hq, hn, g1, g2, g3⟩ := S
  cases x <;> simp [Elixir.Hermetic.Casts.«acked/2», Term.getMapKeys_map, la, ln, Erlang.erlang.«is_integer/1»]
  rename_i n
  by_cases c1 : a ≤ n <;> by_cases c2 : n ≤ nx <;> simp [c1, c2] <;> simp_all

theorem send_true {es : List (Term × Term)} {nx a w : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w q L) : «sender?/1» (.map es) = .ok Term.true := by
  obtain ⟨ln, la, lw, lq, hq, hn, g1, g2, g3⟩ := S
  have nb := numbered_of_Num L (a + 1) nx hn
  simp [«sender?/1», Term.getMapKeys_map, la, ln, lq, lw, g1, g2, g3, is_queue_Q hq, to_list_Q hq, nb,
    Term.true]

theorem snd_acked {es : List (Term × Term)} {nx a w : Int} {q : Term} {L : List Term}
    (S : Snd es nx a w q L) (n : Int) (h1 : a ≤ n) (h2 : n ≤ nx) (q' : Term)
    (hq' : Q q' (L.drop (n - a).toNat)) :
    Snd (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "acked") (.integer n) es)) nx n w q'
      (L.drop (n - a).toNat) := by
  obtain ⟨ln, la, lw, lq, hq, hn, g1, g2, g3⟩ := S
  have hl := Num_length L (a + 1) nx hn
  have hd := Num_drop L (a + 1) nx (n - a).toNat hn (by omega)
  rw [show a + 1 + ((n - a).toNat : Int) = n + 1 by omega] at hd
  refine ⟨?_, ?_, ?_, ?_, hq', hd, by omega, h2, g3⟩ <;> simp [ln, la, lw, lq] <;> decide

theorem t_acked_total (s x : Term)
    (requires : «acked_total:requires/2» s x = .ok Term.true) :
    «acked_total:ensures/2» s x = .ok Term.true := by
  obtain ⟨es, nx, a, w, q, L, rfl, S⟩ := send_shape s requires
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
  obtain ⟨es, nx, a, w, q, L, rfl, S⟩ := send_shape s hs
  by_cases c : ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx
  · obtain ⟨n, rfl, h1, h2⟩ := c
    obtain ⟨q', hq', e⟩ := acked_good S n h1 h2
    have S' := snd_acked S n h1 h2 q' hq'
    have st := send_true S'
    obtain ⟨ln, la, -⟩ := S
    simp [«acked_range:ensures/2», e, «acked_ok?/3», Term.getMapKeys_map, ln, la, h1, h2, st]
    done
  · simp [acked_bad S x c, «ok?/1»] at hok

theorem t_next_busy (s : Term)
    (requires : «next_busy:requires/1» s = .ok Term.true) :
    «next_busy:ensures/1» s = .ok Term.true := by
  unfold «next_busy:requires/1» «counts?/1» at requires
  simp only at requires
  split at requires
  · rename_i a nx w hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨la, ln, lw, -⟩ := hl
    have g := guard_true requires
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨⟨nx, rfl⟩, ⟨a, rfl⟩, ⟨w, rfl⟩⟩ := And.intro (int_of _ i1) (And.intro (int_of _ i2) (int_of _ i3))
    simp [«next_busy:ensures/1», Elixir.Hermetic.Casts.«next/1», Term.getMapKeys_map, la, ln, lw]
    by_cases c : w ≤ nx - a <;> simp [c, Term.true, «next_ok?/2», Term.getMapKeys_map, la, ln, lw]
  · simp at requires

def snd2 : Term → Term
  | .tuple ⟨[_, m]⟩ => m
  | t => t

def Pairs (L : List Term) : Prop := ∀ x ∈ L, ∃ a b, x = .tuple #[a, b]

theorem Pairs_of_Num : ∀ (L : List Term) (f t : Int), Num L f t → Pairs L
  | [], _, _, _ => by simp [Pairs]
  | x :: L, f, t, ⟨m, hx, h⟩ => by
    have := Pairs_of_Num L (f + 1) t h
    intro y hy
    simp at hy
    rcases hy with rfl | hy
    · exact ⟨_, _, hx⟩
    · exact this y hy

abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k

theorem foldl_unack (k : Nat) : ∀ (L acc : List Term), Pairs L →
    Elixir.Enum.«-reduce/3-lists^foldl/2-/3» (D k) (Term.list L) (Term.list acc)
      (.function false "Elixir.Hermetic.Casts" "-unacknowledged/1-fun-0-" 2 #[]) =
      .ok (Term.list ((L.map snd2).reverse ++ acc))
  | [], acc, _ => by
    simp [Elixir.Enum.«-reduce/3-lists^foldl/2-/3», Term.list, Erlang.erlang.«is_function/2», Term.true]
  | x :: L, acc, hp => by
    obtain ⟨a, b, rfl⟩ := hp x (by simp)
    have ih := foldl_unack k L (b :: acc) (fun y hy => hp y (by simp [hy]))
    rw [show Term.list (.tuple #[a, b] :: L) = .cons (.tuple #[a, b]) (Term.list L) from rfl,
      Elixir.Enum.«-reduce/3-lists^foldl/2-/3»]
    simp [Elixir.Hermetic.Casts.«-unacknowledged/1-fun-0-/2», snd2]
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
    (lq : Term.mapLookup es (.atom "unacked") = some q) (hq : Q q L) (hp : Pairs L) :
    Elixir.Hermetic.Casts.«unacknowledged/1» (D k) (.map es) = .ok (Term.list (L.map snd2)) := by
  have f := foldl_unack k L [] hp
  simp [Term.list] at f
  simp [Elixir.Hermetic.Casts.«unacknowledged/1», Term.getMapKeys_map, lq, to_list_Q hq,
    Elixir.Enum.«reduce/3», is_list_list, f, reverse1]

theorem above_Num : ∀ (L : List Term) (f t n : Int), Num L f t →
    «above/2» (Term.list L) (.integer n) = .ok (Term.list ((L.drop (n - f + 1).toNat).map snd2))
  | [], _, _, _, _ => by simp [«above/2», Term.list]
  | x :: L, f, t, n, ⟨m, hx, h⟩ => by
    subst hx
    have ih := above_Num L (f + 1) t n h
    rw [show Term.list (.tuple #[.integer f, m] :: L) = .cons (.tuple #[.integer f, m]) (Term.list L) from rfl]
    rw [«above/2».eq_def]
    by_cases c : n < f
    · simp [c, ih]
      have e1 : (n - f + 1).toNat = 0 := by omega
      have e2 : (n - (f + 1) + 1).toNat = 0 := by omega
      simp [e1, e2, snd2, Term.list]
    · simp [c, ih]
      have e1 : (n - f + 1).toNat = (n - (f + 1) + 1).toNat + 1 := by omega
      simp [e1]

theorem t_acked_unacknowledged (s x : Term)
    (requires : «acked_unacknowledged:requires/2» s x = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «acked_unacknowledged:ensures/2» Erlang.program.fun_table depth s x = .ok Term.true := by
  simp only [«acked_unacknowledged:requires/2»] at requires
  obtain ⟨hs, hok⟩ := andAlso_true requires
  obtain ⟨es, nx, a, w, q, L, rfl, S⟩ := send_shape s hs
  refine ⟨0, fun k _ => ?_⟩
  by_cases c : ∃ n, x = .integer n ∧ a ≤ n ∧ n ≤ nx
  · obtain ⟨n, rfl, h1, h2⟩ := c
    obtain ⟨q', hq', e⟩ := acked_good S n h1 h2
    have S' := snd_acked S n h1 h2 q' hq'
    obtain ⟨-, -, -, lq', hq2, hn2, -⟩ := S'
    have u := unack k lq' hq2 (Pairs_of_Num _ _ _ hn2)
    obtain ⟨ln, la, lw, lq, hq, hn, -⟩ := S
    have ab := above_Num L (a + 1) nx n hn
    rw [show n - (a + 1) + 1 = n - a by omega] at ab
    simp only [Lynx.apply_eq]
    simp [«acked_unacknowledged:ensures/2», e, «unacked_ok?/3», u, Term.getMapKeys_map, lq, to_list_Q hq, ab,
      Term.true]
  · simp [acked_bad S x c, «ok?/1»] at hok

theorem Num_append : ∀ (L : List Term) (f t : Int) (m : Term), Num L f t →
    Num (L ++ [.tuple #[.integer (t + 1), m]]) f (t + 1)
  | [], f, t, m, h => by simp only [Num] at h; subst h; exact ⟨m, rfl, rfl⟩
  | x :: L, f, t, m, ⟨m', hx, h⟩ => ⟨m', hx, Num_append L (f + 1) t m h⟩

theorem t_sent_appends (s m : Term)
    (requires : «sent_appends:requires/2» s m = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «sent_appends:ensures/2» Erlang.program.fun_table depth s m = .ok Term.true := by
  simp only [«sent_appends:requires/2»] at requires
  obtain ⟨es, nx, a, w, q, L, rfl, S⟩ := send_shape s requires
  refine ⟨0, fun k _ => ?_⟩
  have S0 := S
  obtain ⟨ln, la, lw, lq, hq, hn, g1, g2, g3⟩ := S0
  obtain ⟨q', ei, hq'⟩ := in_Q hq (.tuple #[.integer (nx + 1), m])
  have hn' := Num_append L (a + 1) nx m hn
  have S' : Snd (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "next") (.integer (nx + 1)) es))
      (nx + 1) a w q' (L ++ [.tuple #[.integer (nx + 1), m]]) := by
    refine ⟨?_, ?_, ?_, ?_, hq', hn', g1, by omega, g3⟩ <;> simp [ln, la, lw, lq] <;> decide
  have u1 := unack k lq hq (Pairs_of_Num _ _ _ hn)
  have u2 := unack k S'.2.2.2.1 hq' (Pairs_of_Num _ _ _ hn')
  have st := send_true S'
  have p1 := upd (.integer (nx + 1)) ln
  have p2 : Erlang.maps.«update/3» (.atom "unacked") q' (.map (Term.mapPut (.atom "next") (.integer (nx + 1)) es)) =
      .ok (.map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "next") (.integer (nx + 1)) es))) :=
    upd (v := q) q' (by simp [lq])
  have sent : Elixir.Hermetic.Casts.«sent/3» (.map es) (.integer (nx + 1)) m =
      .ok (.map (Term.mapPut (.atom "unacked") q' (Term.mapPut (.atom "next") (.integer (nx + 1)) es))) := by
    simp [Elixir.Hermetic.Casts.«sent/3», Term.getMapKeys_map, ln, lq, ei, p1, p2]
  simp only [Lynx.apply_eq]
  simp [«sent_appends:ensures/2», Term.getMapKeys_map, ln, sent, u1, u2, st, snd2, Term.true]
  rw [Erlang.erlang.«++/2_lists»]
  simp

end Elixir.Hermetic.CastsLawsTest
