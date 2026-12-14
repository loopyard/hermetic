module

public import Lynx
public import Elixir.Hermetic.CallsLawsTest
public import Erlang.program
public import MapLemmas
public import CallsLemmas
public import GoneLemmas

/-! `asked/4` for any ref, and `ended/1`: `lists:sort/1` over the waiting
map's pairs orders them by key, since the keys are distinct integers. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CallsLawsTest
open Lynx Classical

/-! ### `asked/4` -/

theorem t_asked_bounded (c ref who kept : Term) (cc : Term.Canonical c)
    (requires : «asked_bounded:requires/4» c ref who kept = .ok Term.true) :
    «asked_bounded:ensures/4» c ref who kept = .ok Term.true := by
  obtain ⟨es, n, l, ws, rfl, T⟩ := calls_shape c cc requires
  have T0 := T
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T0
  by_cases go : KEq ref (.integer n) ∧ (ws.length : Int) < l
  · obtain ⟨k, room⟩ := go
    have := keq_int k
    subst this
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
    have upd1 := upd (.integer (n + 1)) ln
    have upd2 : Erlang.maps.«update/3» (.atom "waiting") (.map ws2)
        (.map (Term.mapPut (.atom "next") (.integer (n + 1)) es)) =
        .ok (.map (Term.mapPut (.atom "waiting") (.map ws2) (Term.mapPut (.atom "next") (.integer (n + 1)) es))) :=
      upd (v := .map ws) _ (by simp [lw])
    rw [hw2] at pf upd2 ct
    simp [«asked_bounded:ensures/4», «asked_safe?/4», Elixir.Hermetic.Calls.«asked/4», Term.getMapKeys_map, ln,
      ll, lw, room, size_dist d, Erlang.erlang.«and/2», Erlang.maps.«put/3», pf, upd1, upd2, ct]
  · by_cases k : KEq ref (.integer n)
    · have := keq_int k
      subst this
      have room : ¬ (ws.length : Int) < l := fun r => go ⟨k, r⟩
      simp [«asked_bounded:ensures/4», «asked_safe?/4», Elixir.Hermetic.Calls.«asked/4», Term.getMapKeys_map,
        ln, ll, lw, room, size_dist d, Erlang.erlang.«and/2», Term.true, Term.false,
        Lynx.Exception.classTerm, Lynx.Exception.reason]
    · have ne : Erlang.erlang.«=:=/2» ref (.integer n) = .ok (.atom "false") := by
        simp only [KEq] at k
        simp [Erlang.erlang.«=:=/2», k, Term.false]
      have lt : ∃ b : Term, Erlang.erlang.«</2» (.integer ws.length) (.integer l) = .ok b ∧
          (b = .atom "true" ∨ b = .atom "false") := by
        by_cases r : (ws.length : Int) < l <;> simp [r, Term.true, Term.false]
      obtain ⟨b, hb, hb'⟩ := lt
      rcases hb' with rfl | rfl <;>
        simp [«asked_bounded:ensures/4», «asked_safe?/4», Elixir.Hermetic.Calls.«asked/4», Term.getMapKeys_map,
          ln, ll, lw, size_dist d, ne, hb, Erlang.erlang.«and/2», Lynx.Exception.classTerm,
          Lynx.Exception.reason]

/-! ### `ended/1` -/

def trip (e : Term × Term) : Term :=
  match e.2 with
  | .tuple ⟨[w, k]⟩ => .tuple #[e.1, w, k]
  | _ => .nil

def untup : Term → Term × Term
  | .tuple ⟨[a, b]⟩ => (a, b)
  | t => (t, t)

def endF : Term := .function false "Elixir.Hermetic.Calls" "-ended/1-fun-0-" 2 #[]

theorem reduce_ended (k : Nat) (n : Int) : ∀ (Q : List (Term × Term)) (acc : List Term), (∀ e ∈ Q, Good n e) →
    Elixir.Enum.«-reduce/3-lists^foldl/2-/3» (D k) (Term.list (Q.map tup)) (Term.list acc) endF =
      .ok (Term.list ((Q.map trip).reverse ++ acc))
  | [], acc, _ => by
      simp [Elixir.Enum.«-reduce/3-lists^foldl/2-/3», Term.list, Erlang.erlang.«is_function/2», Term.true, endF]
  | e :: Q, acc, h => by
    obtain ⟨key, w, kept, rfl, -⟩ := h e (by simp)
    have ho := reduce_ended k n Q (.tuple #[.integer key, w, kept] :: acc) (fun x mx => h x (by simp [mx]))
    rw [show Term.list ((((Term.integer key, Term.tuple #[w, kept]) :: Q).map tup)) =
      .cons (tup (Term.integer key, Term.tuple #[w, kept])) (Term.list (Q.map tup)) from rfl,
      Elixir.Enum.«-reduce/3-lists^foldl/2-/3»]
    simp [tup, endF, Elixir.Hermetic.Calls.«-ended/1-fun-0-/2»]
    simpa [Term.list, trip, endF] using ho

theorem length_trip : ∀ (Q : List (Term × Term)),
    Erlang.erlang.«length/1» (Term.list (Q.map trip)) = .ok (.integer Q.length)
  | [] => rfl
  | e :: Q => by
    have := length_trip Q
    simp only [List.map_cons, Term.list, Erlang.erlang.«length/1»] at this ⊢
    rw [this]
    simp

theorem found_ok {n : Int} {ws : List (Term × Term)} (d : Dist ws) : ∀ (Q : List (Term × Term)),
    (∀ e ∈ Q, Good n e ∧ e ∈ ws) → «found?/2» (Term.list (Q.map trip)) (.map ws) = .ok (.atom "true")
  | [], _ => by simp [«found?/2», Term.list]
  | e :: Q, h => by
    obtain ⟨⟨key, w, kept, rfl, -⟩, m⟩ := h e (by simp)
    have := found_ok d Q (fun x mx => h x (by simp [mx]))
    have look := lookup_of_mem d m
    simp only at look
    simp [«found?/2», Term.list, trip, Erlang.maps.«find/2», look, Erlang.erlang.«=:=/2», Term.true] at this ⊢
    exact this

theorem key_lt {i j : Int} {a b c e : Term}
    (h : Term.sortLE (tup (.integer i, .tuple #[a, b])) (tup (.integer j, .tuple #[c, e])) = true)
    (ne : ¬ KEq (.integer i) (.integer j)) : i < j := by
  simp [KEq] at ne
  simp [Term.sortLE, tup, Term.compare_tuple, List.compareLex_cons_cons] at h
  rcases Int.lt_trichotomy i j with r | r | r
  · exact r
  · exact absurd r ne
  · have : Ord.compare i j = .gt := by simp [Int.compare_eq_ite_lt, r]; omega
    simp [this] at h

def Before (a b : Term × Term) : Prop := Term.sortLE (tup a) (tup b) = true ∧ ¬ KEq a.1 b.1

theorem asc_ok (n : Int) : ∀ (Q : List (Term × Term)), (∀ e ∈ Q, Good n e) → Q.Pairwise Before →
    «ascending?/1» (Term.list (Q.map trip)) = .ok (.atom "true")
  | [], _, _ => by simp [«ascending?/1», Term.list]
  | [e], h, _ => by
    obtain ⟨key, w, kept, rfl, -⟩ := h e (by simp)
    simp [«ascending?/1», Term.list, trip]
  | e1 :: e2 :: Q, h, p => by
    have ih := asc_ok n (e2 :: Q) (fun x mx => h x (List.mem_cons_of_mem _ mx)) (List.pairwise_cons.mp p).2
    obtain ⟨k1, w1, kept1, rfl, -⟩ := h e1 (by simp)
    obtain ⟨k2, w2, kept2, rfl, -⟩ := h e2 (by simp)
    obtain ⟨le, ne⟩ := (List.pairwise_cons.mp p).1 (Term.integer k2, Term.tuple #[w2, kept2]) (by simp)
    have lt := key_lt le ne
    simp only [List.map_cons, Term.list, trip] at ih ⊢
    simp [«ascending?/1», Erlang.erlang.«is_integer/1», lt, Term.true] at ih ⊢
    exact ih

theorem untup_tup : (untup ∘ tup) = id := by
  funext e; simp [tup, untup]

theorem sorted_entries {ws : List (Term × Term)} (d : Dist ws) :
    ∃ Q : List (Term × Term), Term.sort ((Term.mapEntries ws).map tup) = Q.map tup ∧ Q.Perm ws ∧
      Q.Pairwise Before := by
  obtain ⟨Q, hQ⟩ : ∃ Q, Q = (Term.sort ((Term.mapEntries ws).map tup)).map untup := ⟨_, rfl⟩
  have hS : Term.sort ((Term.mapEntries ws).map tup) = Q.map tup := by
    rw [hQ, List.map_map]
    conv => lhs; rw [← List.map_id (Term.sort _)]
    apply List.map_congr_left
    intro x m
    rw [Term.mem_sort, List.mem_map] at m
    obtain ⟨e, -, rfl⟩ := m
    simp [tup, untup]
  have p1 : Q.Perm (Term.mapEntries ws) := by
    have p1 := (Term.sort_perm ((Term.mapEntries ws).map tup)).map untup
    rw [List.map_map, untup_tup, List.map_id] at p1
    rw [hQ]; exact p1
  refine ⟨Q, hS, p1.trans (entries_perm d), ?_⟩
  have dq : Dist Q := (List.Perm.pairwise_iff (fun h k => h (keq_symm k)) p1).mpr (entries_dist ws)
  have a := Term.ascending_sort ((Term.mapEntries ws).map tup)
  rw [hS, Term.Ascending, List.pairwise_map] at a
  exact a.and dq

theorem t_ended_all (c : Term) (cc : Term.Canonical c)
    (requires : «ended_all:requires/1» c = .ok Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «ended_all:ensures/1» Erlang.program.fun_table depth c = .ok Term.true := by
  obtain ⟨es, n, l, ws, rfl, T⟩ := calls_shape c cc requires
  refine ⟨2, fun depth hd => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ k, depth = k + 2 := ⟨depth - 2, by omega⟩
  have T0 := T
  obtain ⟨ln, ll, lw, d, hg, g1, g2, g3⟩ := T0
  obtain ⟨Q, hS, pQ, aQ⟩ := sorted_entries d
  have gQ : ∀ e ∈ Q, Good n e ∧ e ∈ ws := fun e m => ⟨hg e (pQ.subset m), pQ.subset m⟩
  have T' := tab_waiting T [] (by simp [Dist]) (by simp) (by simp)
  have ct := calls_true T'
  obtain ⟨ln', -, lw', -⟩ := T'
  have ho := reduce_ended (k + 2) n Q [] (fun e m => (gQ e m).1)
  have fo := found_ok d Q gQ
  have ao := asc_ok n Q (fun e m => (gQ e m).1) aQ
  have lq := length_trip Q
  simp only [Term.list, D, endF, List.append_nil] at ho
  simp [Lynx.apply_eq, «ended_all:ensures/1», Elixir.Hermetic.Calls.«ended/1», Term.getMapKeys_map, lw,
    to_list_map, Elixir.Enum.«sort/1», is_list_list, Erlang.lists.«sort/1», hS, Elixir.Enum.«reduce/3», ho,
    reverse1, upd _ lw, «ended_ok?/2», ct, ln, ln', lw', size_dist d, lq, pQ.length_eq, fo, ao, Term.true,
    size_dist (es := []) (by simp [Dist])]
  done

end Elixir.Hermetic.CallsLawsTest
