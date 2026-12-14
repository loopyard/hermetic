module

public import Lynx
public import Elixir.Hermetic.CallsLawsTest
public import Erlang.program
public import MapLemmas
public import CallsLemmas

/-! `gone/2`: `Enum.split_with/2` over the waiting map folds over its
entries (`maps:fold/3`), and `Map.new/1` puts the others back one by one. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CallsLawsTest
open Lynx

abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k

def asker (e : Term × Term) : Term :=
  match e.2 with
  | .tuple ⟨[a, _]⟩ => a
  | t => t

def Mine (who : Term) (e : Term × Term) : Bool := Term.equalExact (Term.fuel (asker e) who) (asker e) who

def predF (who : Term) : Term := .function false "Elixir.Hermetic.Calls" "-gone/2-fun-0-" 1 #[who]
def splitF (who : Term) : Term := .function false "Elixir.Enum" "-split_with/2-fun-0-" 2 #[predF who]
def foldF (who : Term) : Term := .function false "Elixir.Enum" "-split_with/2-anonymous-2-" 3 #[splitF who]

theorem step_split (k : Nat) (who : Term) (n : Int) (e : Term × Term) (g : Good n e) (A B : List Term) :
    Dispatcher.pure (D (k + 2)) (foldF who) #[e.1, e.2, .tuple #[Term.list A, Term.list B]] =
      .ok (if Mine who e then .tuple #[Term.list (tup e :: A), Term.list B]
           else .tuple #[Term.list A, Term.list (tup e :: B)]) := by
  obtain ⟨key, w, kept, rfl, -⟩ := g
  simp [foldF, splitF, predF, D, Elixir.Enum.«-split_with/2-anonymous-2-/4»,
    Elixir.Enum.«-split_with/2-fun-0-/3», Elixir.Hermetic.Calls.«-gone/2-fun-0-/2», Erlang.erlang.«=:=/2»,
    Mine, asker, tup]
  by_cases m : Term.compareExact (Term.fuel w who) w who = .eq <;> simp [m, Term.isMember, Term.list, Term.true,
    Term.false]

theorem fold_lists (k : Nat) (who : Term) (n : Int) : ∀ (L : List (Term × Term)) (A B : List Term),
    (∀ e ∈ L, Good n e) →
    L.foldlM (fun acc entry => Dispatcher.pure (D (k + 2)) (foldF who) #[entry.1, entry.2, acc])
        (Term.tuple #[Term.list A, Term.list B]) =
      .ok (.tuple #[Term.list (((L.filter (Mine who)).map tup).reverse ++ A),
        Term.list (((L.filter (fun e => !Mine who e)).map tup).reverse ++ B)])
  | [], A, B, _ => by simp
  | e :: L, A, B, h => by
    rw [List.foldlM_cons, step_split k who n e (h e (by simp)) A B]
    by_cases m : Mine who e
    · have := fold_lists k who n L (tup e :: A) B (fun x mx => h x (by simp [mx]))
      simp [m, this]
    · have := fold_lists k who n L A (tup e :: B) (fun x mx => h x (by simp [mx]))
      simp [m, this]

theorem atom_absent {n : Int} {ws : List (Term × Term)} (hg : ∀ e ∈ ws, Good n e) (s : String) :
    Term.mapLookup ws (.atom s) = none := by
  apply lookup_none
  intro e m k
  obtain ⟨key, w, kept, rfl, -⟩ := hg e m
  simp [KEq] at k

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

theorem split_eq (k : Nat) (who : Term) {n : Int} {ws : List (Term × Term)} (hg : ∀ e ∈ ws, Good n e)
    (d : Dist ws) :
    Elixir.Enum.«split_with/2» (D (k + 2)) (.map ws) (predF who) =
      .ok (.tuple #[Term.list (((Term.mapEntries ws).filter (Mine who)).map tup),
        Term.list (((Term.mapEntries ws).filter (fun e => !Mine who e)).map tup)]) := by
  have hg' : ∀ e ∈ Term.mapEntries ws, Good n e := fun e m => hg e ((entries_perm d).subset m)
  have fl := fold_lists k who n (Term.mapEntries ws) [] [] hg'
  simp only [List.append_nil] at fl
  simp [D, foldF, splitF, Term.list] at fl
  simp [Elixir.Enum.«split_with/2», Term.getMapKeys_map, atom_absent hg, Erlang.maps.«fold/3», fl,
    Erlang.erlang.«is_list/1», splitF, foldF, reverse1]

theorem reduce_theirs (k : Nat) (n : Int) : ∀ (Q : List (Term × Term)) (acc : List Term), (∀ e ∈ Q, Good n e) →
    ∃ out : List Term, Elixir.Enum.«-reduce/3-lists^foldl/2-/3» (D k) (Term.list (Q.map tup)) (Term.list acc)
      (.function false "Elixir.Hermetic.Calls" "-gone/2-fun-1-" 2 #[]) = .ok (Term.list out)
  | [], acc, _ => ⟨acc, by
      simp [Elixir.Enum.«-reduce/3-lists^foldl/2-/3», Term.list, Erlang.erlang.«is_function/2», Term.true]⟩
  | e :: Q, acc, h => by
    obtain ⟨key, w, kept, rfl, -⟩ := h e (by simp)
    obtain ⟨out, ho⟩ := reduce_theirs k n Q (.tuple #[.integer key, kept] :: acc) (fun x mx => h x (by simp [mx]))
    refine ⟨out, ?_⟩
    rw [show Term.list ((((Term.integer key, Term.tuple #[w, kept]) :: Q).map tup)) =
      .cons (tup (Term.integer key, Term.tuple #[w, kept])) (Term.list (Q.map tup)) from rfl,
      Elixir.Enum.«-reduce/3-lists^foldl/2-/3»]
    simp [tup, Elixir.Hermetic.Calls.«-gone/2-fun-1-/2»]
    simpa [Term.list] using ho

theorem putAll_dist : ∀ (P acc : List (Term × Term)), Dist (acc ++ P) → Term.mapPutAll acc P = acc ++ P
  | [], acc, _ => by simp [Term.mapPutAll]
  | p :: P, acc, d => by
    have fresh : ∀ e ∈ acc, ¬ KEq p.1 e.1 := by
      intro e m k
      simp only [Dist, List.pairwise_append, List.pairwise_cons] at d
      exact d.2.2 e m p (by simp) (keq_symm k)
    have hp : Term.mapPut p.1 p.2 acc = acc ++ [p] := put_fresh acc fresh
    simp only [Term.mapPutAll, List.foldl_cons] at hp ⊢
    rw [hp]
    have := putAll_dist P (acc ++ [p]) (by simpa using d)
    simp only [Term.mapPutAll] at this
    rw [this]; simp

theorem is_list_list (l : List Term) : Erlang.erlang.«is_list/1» (Term.list l) = .ok (.atom "true") := by
  cases l <;> rfl

theorem new_dist (k : Nat) {P : List (Term × Term)} (d : Dist P) :
    Elixir.Map.«new/1» (D k) (Term.list (P.map tup)) = .ok (.map P) := by
  have pl : Term.pairList? (Term.list (P.map tup)) = some P := Term.pairList?_list P
  have pa := putAll_dist P [] (by simpa using d)
  simp [Elixir.Map.«new/1», is_list_list, Erlang.maps.«from_list/1», pl, pa]

theorem none_of_ok (who : Term) (n : Int) : ∀ (L : List (Term × Term)),
    (∀ e ∈ L, Good n e ∧ Mine who e = false) → «none_of?/2» (Term.list (L.map tup)) who = .ok (.atom "true")
  | [], _ => by simp [«none_of?/2», Term.list]
  | e :: L, h => by
    obtain ⟨⟨key, w, kept, rfl, -⟩, m⟩ := h e (by simp)
    have := none_of_ok who n L (fun x mx => h x (by simp [mx]))
    simp only [Mine, asker, Term.equalExact_eq_decide, decide_eq_false_iff_not] at m
    simp [«none_of?/2», Term.list, tup, Erlang.erlang.«=/=/2», m, Term.true] at this ⊢
    exact this

theorem kept_ok (who : Term) (n : Int) (P : List (Term × Term)) : ∀ (L : List (Term × Term)),
    (∀ e ∈ L, Good n e ∧ (Mine who e = true ∨ Term.mapLookup P e.1 = some e.2)) →
    «kept?/3» (Term.list (L.map tup)) (.map P) who = .ok (.atom "true")
  | [], _ => by simp [«kept?/3», Term.list]
  | e :: L, h => by
    obtain ⟨⟨key, w, kept, rfl, -⟩, m⟩ := h e (by simp)
    have := kept_ok who n P L (fun x mx => h x (by simp [mx]))
    simp only [Mine, asker, Term.equalExact_eq_decide, decide_eq_true_eq] at m
    rcases m with m | m
    · simp [«kept?/3», Term.list, tup, Erlang.erlang.«=:=/2», m, Term.true] at this ⊢
      exact this
    · by_cases m' : Term.compareExact (w.fuel who) w who = .eq <;>
        simp [«kept?/3», Term.list, tup, Erlang.erlang.«=:=/2», m, m', Erlang.maps.«find/2», Term.true,
          Term.false] at this ⊢ <;> exact this

theorem t_gone_theirs (c who : Term) (cc : Term.Canonical c)
    (requires : «gone_theirs:requires/2» c who = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «gone_theirs:ensures/2» Erlang.program.fun_table depth c who = .ok Term.true := by
  obtain ⟨es, n, l, ws, rfl, T⟩ := calls_shape c cc requires
  refine ⟨2, fun depth hd => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ k, depth = k + 2 := ⟨depth - 2, by omega⟩
  have T0 := T
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T0
  have pm := entries_perm d
  have hgL : ∀ e ∈ Term.mapEntries ws, Good n e := fun e m => hg e (pm.subset m)
  have dOt : Dist ((Term.mapEntries ws).filter (fun e => !Mine who e)) := (entries_dist ws).filter _
  have subOt : ∀ e ∈ (Term.mapEntries ws).filter (fun e => !Mine who e), e ∈ ws :=
    fun e m => pm.subset (List.mem_filter.mp m).1
  have lenOt : ((Term.mapEntries ws).filter (fun e => !Mine who e)).length ≤ ws.length := by
    rw [← pm.length_eq]; exact List.length_filter_le _ _
  have T' := tab_waiting T _ dOt subOt lenOt
  have ct := calls_true T'
  obtain ⟨ln', -, lw', -⟩ := T'
  obtain ⟨out, ho⟩ := reduce_theirs (k + 2) n ((Term.mapEntries ws).filter (Mine who)) []
    (fun e m => hgL e (List.mem_filter.mp m).1)
  have no := none_of_ok who n (Term.mapEntries ((Term.mapEntries ws).filter (fun e => !Mine who e)))
    (fun e m => by
      have m' := Term.mem_of_mem_mapEntries m
      have := List.mem_filter.mp m'
      exact ⟨hgL e this.1, by simpa using this.2⟩)
  have ke := kept_ok who n ((Term.mapEntries ws).filter (fun e => !Mine who e)) (Term.mapEntries ws)
    (fun e m => ⟨hgL e m, by
      by_cases me : Mine who e
      · exact Or.inl me
      · exact Or.inr (lookup_of_mem dOt (List.mem_filter.mpr ⟨m, by simpa using me⟩))⟩)
  have se := split_eq k who hg d
  have nd := new_dist (k + 2) dOt
  simp only [Term.list, D] at ho
  simp only [predF, D] at se nd
  simp [Lynx.apply_eq, «gone_theirs:ensures/2», Elixir.Hermetic.Calls.«gone/2», Term.getMapKeys_map, lw,
    se, Elixir.Enum.«reduce/3», is_list_list, ho, reverse1, nd,
    upd _ lw, «gone_ok?/3», ct, ln, ln', lw', size_dist d, size_dist dOt, lenOt, to_list_map, no, ke, Term.true]
  done

end Elixir.Hermetic.CallsLawsTest
