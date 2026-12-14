module

public import Lynx
public import Elixir.Hermetic.FrameLawsTest
public import Erlang.program

/-! Lemmas for the laws in `frame_laws_test.exs`. `D k` is the program's
dispatcher at call depth `k`; `FieldRes r` says a field read returns
`{:ok, value, rest}` or `:error` rather than raising. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.FrameLawsTest
open Lynx.Term.Bitstring

abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k
theorem D_succ (k : Nat) : D (k + 1) = Lynx.Dispatcher.step Erlang.program.fun_table (some (D k)) false := rfl

theorem match32_nonneg (x value rest : Lynx.Term)
    (h : matchInteger x (.integer 32) 1 false false = some (value, rest)) :
    ∃ n : Nat, value = .integer n ∧ ∃ b l v, rest = .bitstring b l v := by
  unfold matchInteger at h
  split at h
  · split at h
    · simp only at h
      split at h
      · simp at h
        obtain ⟨rfl, rfl⟩ := h
        refine ⟨_, rfl, ?_⟩
        unfold ofBits
        exact ⟨_, _, _, rfl⟩
      · simp at h
    · simp at h
  · simp at h

theorem bin_ok (b : ByteArray) (l : Fin 8) (v : Valid b l) (n : Nat)
    (ht : matchTail (.bitstring b l v) (.atom "all") 8 = true) (hn : n ≤ b.size) :
    ∃ val r', matchBinary (.bitstring b l v) (.integer n) 8 = some (val, r') ∧
      matchTail r' (.atom "all") 8 = true := by
  simp [matchTail, bitSize] at ht
  simp [matchBinary, bitSize]
  by_cases hl : l = 0
  · subst hl
    simp at ht ⊢
    refine ⟨_, _, ⟨?_, rfl, rfl⟩, ?_⟩
    · split <;> simp_all <;> omega
    · simp only [matchTail, bitSize]
      simp
      split <;> simp
  · by_cases hb : b = ByteArray.empty
    · subst hb
      simp at hn
      subst hn
      exact absurd (v.1 rfl) hl
    · exfalso
      simp [hb, hl] at ht
      have := l.isLt
      have : l.val ≠ 0 := fun h => hl (Fin.ext h)
      omega


def FieldRes (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.atom "error") ∨ ∃ v rest, r = .ok (.tuple #[.atom "ok", v, rest])

theorem field_bin (k : Nat) (bytes : Lynx.Term) (mn mx : Int) :
    FieldRes (Elixir.Hermetic.Frame.«field/2» (D (k + 1)) bytes (.tuple #[.atom "binary", .integer mn, .integer mx])) := by
  rw [Elixir.Hermetic.Frame.«field/2».eq_def]
  simp [D_succ, Lynx.Dispatcher.step, Lynx.Term.Bitstring.extract]
  repeat' split
  all_goals try simp [FieldRes]
  all_goals
    obtain ⟨n, rfl, b, l, vd, rfl⟩ := match32_nonneg _ _ _ (by assumption)
    first
    | (simp [Erlang.erlang.«byte_size/1», Erlang.erlang.«>=/2», Erlang.erlang.«=</2», Lynx.Except.andAlso,
          Lynx.Except.tryWith]
       by_cases h1 : (compare (n : Int) mn).isGE = true <;> by_cases h2 : (compare (n : Int) mx).isLE = true <;>
         by_cases h3 : (compare (b.size : Int) (n : Int)).isGE = true <;> simp [h1, h2, h3]
       done)
    | (by_cases hg : n ≤ b.size
       · exfalso
         obtain ⟨val, r', hm, ht'⟩ := bin_ok b l vd n (by assumption) hg
         first
         | (have e := (‹matchBinary (.bitstring b l vd) (.integer (n : Int)) 8 = none›)
            rw [hm] at e; exact absurd e (by simp))
         | (have e := (‹matchBinary (.bitstring b l vd) (.integer (n : Int)) 8 = some _›)
            rw [hm] at e; simp at e; obtain ⟨rfl, rfl⟩ := e
            simp_all)
       · left
         have hlt : compare (b.size : Int) (n : Int) = .lt := Int.compare_eq_lt.mpr (by omega)
         have hc : (compare (b.size : Int) (n : Int)).isGE = false := by simp [hlt]
         simp [Erlang.erlang.«byte_size/1», Erlang.erlang.«>=/2», Erlang.erlang.«=</2», Lynx.Except.andAlso,
           Lynx.Except.tryWith, hc]
         by_cases h1 : (compare (n : Int) mn).isGE = true <;> by_cases h2 : (compare (n : Int) mx).isLE = true <;>
           simp [h1, h2])

theorem field_int (k : Nat) (bytes : Lynx.Term) :
    FieldRes (Elixir.Hermetic.Frame.«field/2» (D (k + 1)) bytes (.atom "int")) := by
  rw [Elixir.Hermetic.Frame.«field/2».eq_def]
  simp [D_succ, Lynx.Dispatcher.step, Lynx.Term.Bitstring.extract]
  repeat' split
  all_goals simp [FieldRes]

theorem enum_reverse (k : Nat) (L : List Lynx.Term) :
    Elixir.Enum.«reverse/1» (D k) (Lynx.Term.list L) = .ok (Lynx.Term.list L.reverse) := by
  match L with
  | [] => rfl
  | [a] => rfl
  | [a, b] => rfl
  | a :: b :: c :: rest =>
    simp only [Lynx.Term.list, Elixir.Enum.«reverse/1»]
    have := Erlang.lists.«reverse/2_lists» (c :: rest) [b, a]
    simp only [Lynx.Term.list] at this
    rw [this]
    simp [Lynx.Term.list]

def PlainField (f : Lynx.Term) : Prop := f = .atom "int" ∨ ∃ mn mx : Int, f = .tuple #[.atom "binary", .integer mn, .integer mx]

def FieldsRes (n : Nat) (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.atom "error") ∨ ∃ (vals : List Lynx.Term) (rest : Lynx.Term), vals.length = n ∧
    r = .ok (.tuple #[.atom "ok", Lynx.Term.list vals, rest])

theorem fields_ok (k : Nat) (L : List Lynx.Term) (hL : ∀ f ∈ L, PlainField f) :
    ∀ bytes (acc : List Lynx.Term),
      FieldsRes (acc.length + L.length) (Elixir.Hermetic.Frame.«fields/3» (D (k + 1)) bytes (Lynx.Term.list L) (Lynx.Term.list acc)) := by
  induction L with
  | nil =>
    intro bytes acc
    right
    refine ⟨acc.reverse, bytes, by simp, ?_⟩
    simp [Lynx.Term.list, Elixir.Hermetic.Frame.«fields/3», enum_reverse]
  | cons f fs ih =>
    intro bytes acc
    have hf : FieldRes (Elixir.Hermetic.Frame.«field/2» (D (k + 1)) bytes f) := by
      rcases hL f (by simp) with rfl | ⟨mn, mx, rfl⟩
      · exact field_int k bytes
      · exact field_bin k bytes mn mx
    simp only [Lynx.Term.list]
    rw [Elixir.Hermetic.Frame.«fields/3»]
    rcases hf with e | ⟨v, rest, e⟩
    · left; simp [e]
    · have := ih (fun g hg => hL g (by simp [hg])) rest (v :: acc)
      simp only [Lynx.Term.list] at this
      simp [e]
      simp at this
      rcases this with e2 | ⟨vals, rest', hlen, e2⟩
      · left; exact e2
      · right; exact ⟨vals, rest', by omega, e2⟩

theorem match8_lt (x v r : Lynx.Term)
    (h : matchInteger x (.integer 8) 1 false false = some (v, r)) :
    ∃ n : Nat, v = .integer n ∧ n < 256 := by
  unfold matchInteger at h
  split at h
  · split at h
    · simp only at h
      split at h
      · rename_i heq _ _
        simp at h heq
        subst heq
        obtain ⟨rfl, rfl⟩ := h
        refine ⟨_, rfl, ?_⟩
        apply Nat.lt_of_lt_of_le (decodeInteger_lt _)
        simp
        exact Nat.le_trans (Nat.pow_le_pow_right (by decide) (Nat.min_le_left 8 _)) (by decide)
      · simp at h
    · simp at h
  · simp at h

theorem andAlso_true {a b : Except Lynx.Exception Lynx.Term} {bb : Bool}
    (h : Lynx.Except.andAlso a b bb = .ok (.atom "true")) :
    a = .ok (.atom "true") ∧ b = .ok (.atom "true") := by
  rcases a with e | v
  · simp [Lynx.Except.andAlso, bind, Except.bind] at h
  · simp only [Lynx.Except.andAlso, bind, Except.bind] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp at h
    · simp at h

theorem int_of_is_integer (x : Lynx.Term) (h : Erlang.erlang.«is_integer/1» x = .ok (.atom "true")) :
    ∃ n : Int, x = .integer n := by
  cases x <;> simp [Erlang.erlang.«is_integer/1»] at h ⊢

theorem plain_fields_shape (fs : Lynx.Term) (h : «plain_fields?/1» fs = .ok (.atom "true")) :
    ∃ L : List Lynx.Term, fs = Lynx.Term.list L ∧ ∀ f ∈ L, PlainField f := by
  induction fs with
  | nil => exact ⟨[], rfl, by simp⟩
  | cons f rest _ ih =>
    simp only [«plain_fields?/1»] at h
    cases hf : «plain_field?/1» f with
    | error e => simp [hf, Lynx.Except.andAlso] at h
    | ok b =>
      simp only [hf, Lynx.Except.andAlso, bind, Except.bind] at h
      split at h
      · obtain ⟨L, rfl, hL⟩ := ih h
        refine ⟨f :: L, by simp [Lynx.Term.list], ?_⟩
        intro g hg
        simp at hg
        rcases hg with rfl | hg
        · unfold «plain_field?/1» at hf
          split at hf
          · left; rfl
          · right
            obtain ⟨h1, h2⟩ := andAlso_true hf
            obtain ⟨mn, rfl⟩ := int_of_is_integer _ h1
            obtain ⟨mx, rfl⟩ := int_of_is_integer _ h2
            exact ⟨mn, mx, rfl⟩
          · simp_all
        · exact hL g hg
      · simp at h
      · simp at h
  | _ => simp [«plain_fields?/1»] at h

theorem t_read_total (frame fields : Lynx.Term)
    (requires : «read_total:requires/2» frame fields = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «read_total:ensures/2» Erlang.program.fun_table depth frame fields = Except.ok Lynx.Term.true := by
  simp only [«read_total:requires/2»] at requires
  obtain ⟨hb, hp⟩ := andAlso_true requires
  obtain ⟨L, rfl, hL⟩ := plain_fields_shape fields hp
  refine ⟨1, fun depth hd => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ k, depth = k + 1 := ⟨depth - 1, by omega⟩
  simp only [Lynx.apply, «read_total:ensures/2»]
  rw [Elixir.Hermetic.Frame.«read/2».eq_def]
  simp [Lynx.Term.Bitstring.extract]
  repeat' split
  all_goals try simp [«read_result?/1»]
  obtain ⟨a, rfl, ha⟩ := match8_lt _ _ _ ‹matchInteger _ (.integer 8) 1 false false = some (_, _)›
  have hf := fields_ok k L hL ‹Lynx.Term› []
  simp only [List.length_nil, Nat.zero_add] at hf
  by_cases hlen : (a : Int) = L.length
  · simp [Erlang.erlang.«==/2», hlen, Lynx.Except.tryWith]
    simp only [Lynx.Term.list] at hf
    rcases hf with e | ⟨vals, rest', hl, e⟩
    · simp [e, «read_result?/1»]
    · simp [e]
      split
      · rename_i vv _ heq
        simp at heq
        obtain ⟨rfl, -⟩ := heq
        have hsz : vals.length < 16777216 := by omega
        simp [Erlang.erlang.«list_to_tuple/1», hsz, «read_result?/1», Erlang.erlang.«is_tuple/1»]
      · simp [«read_result?/1»]
  · simp [Erlang.erlang.«==/2», hlen, Lynx.Except.tryWith, «read_result?/1»]

theorem t_head_total (frame arity fields : Lynx.Term)
    (requires : «head_total:requires/3» frame arity fields = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «head_total:ensures/3» Erlang.program.fun_table depth frame arity fields = Except.ok Lynx.Term.true := by
  simp only [«head_total:requires/3»] at requires
  obtain ⟨hb, hp⟩ := andAlso_true requires
  obtain ⟨L, rfl, hL⟩ := plain_fields_shape fields hp
  refine ⟨1, fun depth hd => ?_⟩
  obtain ⟨k, rfl⟩ : ∃ k, depth = k + 1 := ⟨depth - 1, by omega⟩
  simp only [Lynx.apply, «head_total:ensures/3»]
  rw [Elixir.Hermetic.Frame.«head/3».eq_def]
  simp [Lynx.Term.Bitstring.extract]
  repeat' split
  all_goals try simp [«head_result?/1»]
  obtain ⟨a, rfl, ha⟩ := match8_lt _ _ _ ‹matchInteger _ (.integer 8) 1 false false = some (_, _)›
  have hf := fields_ok k L hL ‹Lynx.Term› []
  simp only [List.length_nil, Nat.zero_add, Lynx.Term.list] at hf
  rcases hf with e | ⟨vals, rest', hl, e⟩
  · simp only [D] at e
    simp only [e, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», Erlang.erlang.«>=/2», Erlang.erlang.«and/2»]
    repeat' split
    all_goals first
      | (simp_all [«head_result?/1»]; done)
      | (rename_i hh; revert hh
         by_cases c2 : (compare (a : Int) (L.length : Int)).isGE = true <;> simp [c2] <;> split <;> simp)
  · simp only [D] at e
    simp only [e, Lynx.Except.tryWith, Erlang.erlang.«=:=/2», Erlang.erlang.«>=/2», Erlang.erlang.«and/2»]
    repeat' split
    all_goals first
      | (simp_all [«head_result?/1»]; done)
      | (rename_i hh; revert hh
         by_cases c2 : (compare (a : Int) (L.length : Int)).isGE = true <;> simp [c2] <;> split <;> simp)

end Elixir.Hermetic.FrameLawsTest
