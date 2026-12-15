module

public import Lynx
public import Erlang.queue

/-! What `:queue` does, as Erlang's own `queue.erl` translates: `Q q L` says
`q` is a queue `{Rear, Front}` of proper lists holding `L`, front first. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CastsLawsTest
open Lynx

def Q (q : Term) (L : List Term) : Prop :=
  ∃ R F : List Term, q = .tuple #[Term.list R, Term.list F] ∧ F ++ R.reverse = L

theorem rev_proper : ∀ (R acc v : Term), Erlang.lists.«reverse/2» R acc = .ok v →
    ∃ Rl, R = Term.list Rl := by
  intro R acc v h
  fun_induction Erlang.lists.«reverse/2» R acc with
  | case1 => exact ⟨[], rfl⟩
  | case2 head rest tail ih =>
    obtain ⟨Rl, rfl⟩ := ih h
    exact ⟨head :: Rl, rfl⟩
  | case3 => simp at h

theorem is_list_list (l : List Term) : Erlang.erlang.«is_list/1» (Term.list l) = .ok (.atom "true") := by
  cases l <;> rfl

theorem to_list_Q {q : Term} {L : List Term} (h : Q q L) :
    Erlang.queue.«to_list/1» q = .ok (Term.list L) := by
  obtain ⟨R, F, rfl, rfl⟩ := h
  simp [Erlang.queue.«to_list/1», is_list_list, Erlang.erlang.«and/2»]

theorem is_queue_Q {q : Term} {L : List Term} (h : Q q L) :
    Erlang.queue.«is_queue/1» q = .ok (.atom "true") := by
  obtain ⟨R, F, rfl, rfl⟩ := h
  simp [Erlang.queue.«is_queue/1», is_list_list, Erlang.erlang.«and/2»]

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

theorem in_Q {q : Term} {L : List Term} (h : Q q L) (x : Term) :
    ∃ q', Erlang.queue.«in/2» x q = .ok q' ∧ Q q' (L ++ [x]) := by
  obtain ⟨R, F, rfl, rfl⟩ := h
  by_cases special : ∃ y, R = [y] ∧ F = []
  · obtain ⟨y, rfl, rfl⟩ := special
    exact ⟨_, rfl, [x], [y], rfl, by simp⟩
  · refine ⟨.tuple #[Term.list (x :: R), Term.list F], ?_, x :: R, F, rfl, by simp⟩
    rcases R with _ | ⟨y, _ | ⟨z, R⟩⟩ <;> rcases F with _ | ⟨f, F⟩ <;>
      simp_all [Erlang.queue.«in/2», Term.list, is_list_list, Erlang.erlang.«and/2»]

theorem last2 : ∀ (l : List Term) (e : Term),
    Erlang.lists.«last/2» e (Term.list l) = .ok ((e :: l).getLast (by simp))
  | [], e => by simp [Erlang.lists.«last/2», Term.list]
  | y :: l, e => by
    rw [show Term.list (y :: l) = .cons y (Term.list l) from rfl, Erlang.lists.«last/2»]
    rw [last2 l y]
    simp [List.getLast_cons]

theorem peek_nil {q : Term} (h : Q q []) : Erlang.queue.«peek/1» q = .ok (.atom "empty") := by
  obtain ⟨R, F, rfl, e⟩ := h
  simp at e
  obtain ⟨rfl, rfl⟩ := e
  rfl

theorem peek_cons {q x : Term} {L : List Term} (h : Q q (x :: L)) :
    Erlang.queue.«peek/1» q = .ok (.tuple #[.atom "value", x]) := by
  obtain ⟨R, F, rfl, e⟩ := h
  rcases F with _ | ⟨f, F⟩
  · rcases R with _ | ⟨y, _ | ⟨z, R⟩⟩
    · simp at e
    · simp at e
      obtain ⟨rfl, -⟩ := e
      rfl
    · simp only [List.nil_append] at e
      have hl := last2 R z
      simp only [Erlang.queue.«peek/1», Term.list, is_list_list] at hl ⊢
      have := congrArg List.head? e
      simp [List.head?_reverse] at this
      simp [Erlang.lists.«last/1», hl, ← this, List.getLast_cons, List.getLast?_eq_some_getLast]
      cases R with
      | nil => rfl
      | cons a R => simp [List.getLast?_eq_some_getLast]
  · simp at e
    obtain ⟨rfl, -⟩ := e
    rcases R with _ | ⟨y, R⟩ <;> simp [Erlang.queue.«peek/1», Term.list, is_list_list] <;> rfl

theorem split3 : ∀ (l acc : List Term) (k : Nat), k ≤ l.length →
    Erlang.lists.«split/3» (.integer k) (Term.list l) (Term.list acc) =
      .ok (.tuple #[Term.list (acc.reverse ++ l.take k), Term.list (l.drop k)])
  | l, acc, 0, _ => by
    cases l <;> simp [Erlang.lists.«split/3», Term.list]
  | [], acc, k + 1, h => by simp at h
  | y :: l, acc, k + 1, h => by
    have ih := split3 l (y :: acc) k (by simp at h; omega)
    rw [show Term.list (y :: l) = .cons y (Term.list l) from rfl, Erlang.lists.«split/3»]
    rotate_left
    · intro e; simp at e; omega
    simp only [List.length_cons] at h
    simp [show ((k : Int) + 1 - 1) = (k : Int) by omega, Term.list] at ih ⊢
    simpa [Term.list] using ih

theorem split2 (l : List Term) (k : Nat) (h : k ≤ l.length) :
    Erlang.lists.«split/2» (.integer k) (Term.list l) =
      .ok (.tuple #[Term.list (l.take k), Term.list (l.drop k)]) := by
  have := split3 l [] k h
  simp [Term.list] at this
  simp [Erlang.lists.«split/2», is_list_list, Erlang.erlang.«and/2», this, Term.list]

theorem drop_Q {q x : Term} {L : List Term} (h : Q q (x :: L)) :
    ∃ q', Erlang.queue.«drop/1» q = .ok q' ∧ Q q' L := by
  obtain ⟨R, F, rfl, e⟩ := h
  rcases F with _ | ⟨f, _ | ⟨g, F⟩⟩
  · rcases R with _ | ⟨y, _ | ⟨z, R⟩⟩
    · simp at e
    · simp at e
      obtain ⟨rfl, rfl⟩ := e
      exact ⟨_, rfl, [], [], rfl, rfl⟩
    · simp only [List.nil_append] at e
      obtain ⟨hd, vF, hr⟩ : ∃ hd vF, (z :: R).reverse = hd :: vF := by
        cases h' : (z :: R).reverse with
        | nil => simp at h'
        | cons a b => exact ⟨a, b, rfl⟩
      have e' : (y :: z :: R).reverse = hd :: (vF ++ [y]) := by
        rw [List.reverse_cons, hr]; rfl
      rw [e'] at e
      simp at e
      obtain ⟨rfl, rfl⟩ := e
      refine ⟨.tuple #[Term.list [y], Term.list vF], ?_, [y], vF, rfl, by simp⟩
      simp only [Erlang.queue.«drop/1», Term.list]
      have := Erlang.lists.«reverse/2_list_nil» (z :: R)
      rw [hr] at this
      simp only [Term.list] at this
      simp [this, Term.list]
  · simp at e
    obtain ⟨rfl, rfl⟩ := e
    rcases R with _ | ⟨a, _ | ⟨b, _ | ⟨c, R⟩⟩⟩
    · exact ⟨_, by simp [Erlang.queue.«drop/1», Term.list], [], [], rfl, rfl⟩
    · exact ⟨_, by simp [Erlang.queue.«drop/1», Term.list, is_list_list], [], [a], rfl, rfl⟩
    · exact ⟨_, by simp [Erlang.queue.«drop/1», Term.list, is_list_list], [a], [b], rfl, rfl⟩
    · generalize hl : a :: b :: c :: R = l
      have hk : l.length / 2 ≤ l.length := Nat.div_le_self _ _
      refine ⟨.tuple #[Term.list (l.take (l.length / 2)), Term.list (l.drop (l.length / 2)).reverse], ?_,
        l.take (l.length / 2), (l.drop (l.length / 2)).reverse, rfl, ?_⟩
      · have s2 := split2 l (l.length / 2) hk
        have ln := Erlang.erlang.«length/1_list» l
        have dv := Erlang.erlang.«div/2_nonneg» (l.length : Int) 2 (by omega) (by decide)
        have rv := Erlang.lists.«reverse/2_list_nil» (l.drop (l.length / 2))
        generalize l.length = n at s2 ln dv hk rv ⊢
        subst hl
        have cast : ((n : Int) / 2) = ((n / 2 : Nat) : Int) := by omega
        rw [cast] at dv
        simp only [Term.list] at s2 ln
        have il : Erlang.erlang.«is_list/1» (a.cons (b.cons (c.cons (Term.list R)))) = .ok (.atom "true") := rfl
        simp only [Erlang.queue.«drop/1», Term.list, is_list_list]
        simp only [Except.guard_eq, il, Except.tryWith_ok, ln, dv, s2, rv, bind, Except.bind, pure, Except.pure]
      · rw [← List.reverse_append, List.take_append_drop]
  · simp at e
    obtain ⟨rfl, rfl⟩ := e
    refine ⟨.tuple #[Term.list R, Term.list (g :: F)], ?_, R, g :: F, rfl, by simp⟩
    rcases R with _ | ⟨a, _ | ⟨b, R⟩⟩ <;> simp [Erlang.queue.«drop/1», Term.list, is_list_list]

end Elixir.Hermetic.CastsLawsTest
