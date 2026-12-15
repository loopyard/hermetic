module

public import CodecLemmas
public import Elixir.Hermetic.CodecLawsTest.Contract

/-! Lemmas for the reply, hello and message laws in `codec_laws_test.exs`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.CodecLawsTest

open Lynx

/-- A zipped field and value, as `Enum.zip/2` builds them. -/
def zipTerm (z : (Lynx.Term × Lynx.Term) × Lynx.Term) : Lynx.Term := .tuple #[pairTerm z.1, z.2]

theorem zip_list_eq (A : List (Lynx.Term × Lynx.Term)) (B acc : List Lynx.Term) :
    Elixir.Enum.«zip_list/3» (Lynx.Term.list (A.map pairTerm)) (Lynx.Term.list B) (Lynx.Term.list acc) =
      .ok (Lynx.Term.list (acc.reverse ++ (A.zip B).map zipTerm)) := by
  induction A generalizing B acc with
  | nil => cases B <;> simp [Lynx.Term.list, Elixir.Enum.«zip_list/3», reverse1_list]
  | cons a as ih =>
    cases B with
    | nil => simp [Lynx.Term.list, Elixir.Enum.«zip_list/3», reverse1_list]
    | cons b bs =>
      have := ih bs (zipTerm (a, b) :: acc)
      simp only [List.map, Lynx.Term.list, Elixir.Enum.«zip_list/3»] at this ⊢
      simp only [zipTerm] at this
      rw [this]
      simp [zipTerm]

theorem zip_eq (k : Nat) (A : List (Lynx.Term × Lynx.Term)) (B : List Lynx.Term) :
    Elixir.Enum.«zip/2» (D k) (Lynx.Term.list (A.map pairTerm)) (Lynx.Term.list B) =
      .ok (Lynx.Term.list ((A.zip B).map zipTerm)) := by
  have := zip_list_eq A B []
  simp only [Elixir.Enum.«zip/2», is_list_list, Lynx.Except.andAlso, Lynx.Except.guard_eq]
  simpa [Lynx.Term.list] using this

def fieldsFun : Lynx.Term := .function false "Elixir.Hermetic.Codec" "-fields/2-fun-0-" 2 #[]

def badField (n : Lynx.Term) : Lynx.Term :=
  .tuple #[.atom "error", .tuple #[.atom "bad_field", n]]

theorem fields_reduce (j : Nat) (Z : List ((Lynx.Term × Lynx.Term) × Lynx.Term))
    (h : ∀ z ∈ Z, IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2)) :
    (Elixir.Enumerable.List.«reduce/3» (D (j + 1)) (Lynx.Term.list (Z.map zipTerm))
        (.tuple #[.atom "cont", .atom "ok"]) fieldsFun = .ok (.tuple #[.atom "done", .atom "ok"]) ∧
      ∀ z ∈ Z, Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2 = .ok (.atom "true")) ∨
    ∃ n, Elixir.Enumerable.List.«reduce/3» (D (j + 1)) (Lynx.Term.list (Z.map zipTerm))
        (.tuple #[.atom "cont", .atom "ok"]) fieldsFun = .ok (.tuple #[.atom "halted", badField n]) := by
  induction Z with
  | nil => left; simp [Lynx.Term.list, Elixir.Enumerable.List.«reduce/3»]
  | cons z zs ih =>
    have ht := ih (fun y hy => h y (by simp [hy]))
    rcases h z (by simp) with e | e
    · rcases ht with ⟨ht, hall⟩ | ⟨n, ht⟩
      · left
        refine ⟨?_, ?_⟩
        · rw [Elixir.Enumerable.List.«reduce/3».eq_def]
          simp [fieldsFun, zipTerm, pairTerm, Lynx.Term.list, Elixir.Hermetic.Codec.«-fields/2-fun-0-/2», e]
          simpa [fieldsFun] using ht
        · intro y hy
          simp at hy
          rcases hy with rfl | hy
          · exact e
          · exact hall y hy
      · right; refine ⟨n, ?_⟩
        rw [Elixir.Enumerable.List.«reduce/3».eq_def]
        simp [fieldsFun, zipTerm, pairTerm, Lynx.Term.list, Elixir.Hermetic.Codec.«-fields/2-fun-0-/2», e]
        simpa [fieldsFun] using ht
    · right; refine ⟨z.1.1, ?_⟩
      rw [Elixir.Enumerable.List.«reduce/3».eq_def]
      simp [fieldsFun, zipTerm, pairTerm, Lynx.Term.list, Elixir.Hermetic.Codec.«-fields/2-fun-0-/2», e,
        Elixir.Enumerable.List.«reduce/3», badField]

/-- What `fields/2` returns, at a depth where every value's check returns a boolean. -/
def FieldsRes (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (Vs : List Lynx.Term)
    (r : Except Lynx.Exception Lynx.Term) : Prop :=
  r = .ok (.tuple #[.atom "error", .atom "wrong_number_of_fields"]) ∨ (∃ n, r = .ok (badField n)) ∨
    (r = .ok (.atom "ok") ∧ L.length = Vs.length ∧
      ∀ z ∈ L.zip Vs, Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2 = .ok (.atom "true"))

theorem fields_spec (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (Vs : List Lynx.Term)
    (h : ∀ z ∈ L.zip Vs, IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2)) :
    FieldsRes j L Vs (Elixir.Hermetic.Codec.«fields/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm))
      (Lynx.Term.list Vs)) := by
  rw [Elixir.Hermetic.Codec.«fields/2»]
  by_cases len : L.length = Vs.length
  · simp [Lynx.Except.tryWith, len, zip_eq]
    simp only [Elixir.Enum.«reduce_while/3», Elixir.Enumerable.«reduce/3», Elixir.Enumerable.«impl_for!/1»,
      Elixir.Enumerable.«impl_for/1»]
    rcases fields_reduce j (L.zip Vs) h with ⟨e, hall⟩ | ⟨n, e⟩
    · cases hz : (L.zip Vs).map zipTerm with
      | nil =>
        simp [Lynx.Term.list, Elixir.Enumerable.List.«reduce/3», Erlang.erlang.«element/2»]
        exact Or.inr (Or.inr ⟨rfl, len, hall⟩)
      | cons y ys =>
        rw [hz] at e
        simp [Lynx.Term.list] at e ⊢
        simp [fieldsFun] at e
        simp [e, Erlang.erlang.«element/2»]
        exact Or.inr (Or.inr ⟨rfl, len, hall⟩)
    · cases hz : (L.zip Vs).map zipTerm with
      | nil =>
        rw [hz] at e
        simp [Lynx.Term.list, Elixir.Enumerable.List.«reduce/3»] at e
      | cons y ys =>
        rw [hz] at e
        simp [Lynx.Term.list] at e ⊢
        simp [fieldsFun] at e
        simp [e, Erlang.erlang.«element/2»]
        exact Or.inr (Or.inl ⟨n, rfl⟩)
  · have len' : ¬ (L.length : Int) = Vs.length := by omega
    simp [Lynx.Except.tryWith, len', FieldsRes]

theorem predicate_list_true (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, Lynx.Dispatcher.pure (D k) f #[x] = .ok (.atom "true")) :
    Elixir.Enum.«predicate_list/3» (D k) (Lynx.Term.list l) (.atom "true") f = .ok (.atom "true") := by
  induction l with
  | nil => simp [Lynx.Term.list, Elixir.Enum.«predicate_list/3»]
  | cons x xs ih =>
    rw [Elixir.Enum.«predicate_list/3».eq_def]
    simp [Lynx.Term.list, h x (by simp), Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2»]
    simpa [Lynx.Term.list] using ih (fun y hy => h y (by simp [hy]))

theorem all_list_true (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, Lynx.Dispatcher.pure (D k) f #[x] = .ok (.atom "true")) :
    Elixir.Enum.«all?/2» (D k) (Lynx.Term.list l) f = .ok (.atom "true") := by
  have := predicate_list_true k f l h
  cases l <;> simpa [Elixir.Enum.«all?/2»] using this

theorem fields_allowed_true (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (Vs : List Lynx.Term)
    (len : L.length = Vs.length)
    (hall : ∀ z ∈ L.zip Vs, Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2 = .ok (.atom "true")) :
    «fields_allowed?/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) (Lynx.Term.list Vs) =
      .ok (.atom "true") := by
  have all := all_list_true (j + 1)
    (.function false "Elixir.Hermetic.CodecLawsTest" "-fields_allowed?/2-fun-0-" 1 #[])
    ((L.zip Vs).map zipTerm) (by
      intro x hx
      simp only [List.mem_map] at hx
      obtain ⟨z, hz, rfl⟩ := hx
      simp [zipTerm, pairTerm, «-fields_allowed?/2-fun-0-/1», hall z hz])
  simp [«fields_allowed?/2», len, zip_eq, all, Lynx.Except.andAlso]

theorem fields_ok (l : Lynx.Term) (h : «fields?/1» l = .ok (.atom "true")) : FieldsOK l := by
  induction l with
  | nil => exact ⟨[], rfl, by simp⟩
  | cons x xs _ ih =>
    rw [«fields?/1».eq_def] at h
    split at h
    · simp at *
    · rename_i n t rest heq
      simp at heq
      obtain ⟨rfl, rfl⟩ := heq
      obtain ⟨h1, h2⟩ := andAlso_true h
      obtain ⟨L, rfl, hL⟩ := ih h2
      refine ⟨(n, t) :: L, by simp [Lynx.Term.list, pairTerm], ?_⟩
      intro p hp
      simp at hp
      rcases hp with rfl | hp
      · exact type_ok _ h1
      · exact hL p hp
    · simp at h
  | _ => rw [«fields?/1».eq_def] at h; simp at h

def notMessage : Lynx.Term := .tuple #[.atom "error", .atom "not_a_message"]

theorem split_cases (r : Lynx.Term) :
    Elixir.Hermetic.Codec.«split/1» r = .ok notMessage ∨
    (∃ a, r = .atom a ∧ a ≠ "nil" ∧ a ≠ "true" ∧ a ≠ "false" ∧
      Elixir.Hermetic.Codec.«split/1» r = .ok (.tuple #[.atom "ok", r, .nil])) ∨
    (∃ a rest, rest ≠ [] ∧ r = .tuple ⟨.atom a :: rest⟩ ∧
      Elixir.Hermetic.Codec.«split/1» r = .ok (.tuple #[.atom "ok", .atom a, Lynx.Term.list rest])) := by
  cases r with
  | atom a =>
    by_cases h1 : a = "nil"
    · subst h1; left; simp [Elixir.Hermetic.Codec.«split/1», Erlang.erlang.«=:=/2», Lynx.Except.andAlso, notMessage]
    by_cases h2 : a = "true"
    · subst h2; left; simp [Elixir.Hermetic.Codec.«split/1», Erlang.erlang.«=:=/2», Lynx.Except.andAlso, notMessage]
    by_cases h3 : a = "false"
    · subst h3; left; simp [Elixir.Hermetic.Codec.«split/1», Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2», Lynx.Except.andAlso, notMessage]
    right; left
    refine ⟨a, rfl, h1, h2, h3, ?_⟩
    simp [Elixir.Hermetic.Codec.«split/1», Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2», Lynx.Except.andAlso, h1, h2, h3]
  | tuple xs =>
    obtain ⟨l⟩ := xs
    match l with
    | [] => left; simp [Elixir.Hermetic.Codec.«split/1», Lynx.Except.andAlso, notMessage,
        Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith]
    | [x] => left; simp [Elixir.Hermetic.Codec.«split/1», Lynx.Except.andAlso, notMessage,
        Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith]
    | x :: y :: rest =>
      have big : (1 : Int) < (rest.length : Int) + 1 + 1 := by omega
      cases x
      case atom a =>
        right; right
        refine ⟨a, y :: rest, by simp, rfl, ?_⟩
        simp [Elixir.Hermetic.Codec.«split/1», Lynx.Except.andAlso, Erlang.erlang.«tuple_to_list/1»,
          Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith, big]
      all_goals
        left
        simp [Elixir.Hermetic.Codec.«split/1», Lynx.Except.andAlso, notMessage, Erlang.erlang.«tuple_to_list/1»,
          Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith]
        try split <;> rfl
  | _ => left; simp [Elixir.Hermetic.Codec.«split/1», Lynx.Except.andAlso, notMessage]

section reply
variable (k : Nat) (es rs : List (Lynx.Term × Lynx.Term)) (N r : Lynx.Term)
    (hR : Lynx.Term.mapLookup es (.atom "replies") = some (.map rs))
    (hN : Lynx.Term.mapLookup es (.atom "name") = some N)
include hR hN

omit rs hR hN in
theorem reply_not (hs : Elixir.Hermetic.Codec.«split/1» r = .ok notMessage) :
    Elixir.Hermetic.Codec.«reply/2» (D k) (.map es) r = .ok notMessage := by
  simp only [Elixir.Hermetic.Codec.«reply/2», hs]
  simp [notMessage]

theorem reply_found (name vals F : Lynx.Term)
    (hs : Elixir.Hermetic.Codec.«split/1» r = .ok (.tuple #[.atom "ok", name, vals]))
    (hl : Lynx.Term.mapLookup rs name = some F) :
    Elixir.Hermetic.Codec.«reply/2» (D k) (.map es) r = Elixir.Hermetic.Codec.«fields/2» (D k) F vals := by
  simp [Elixir.Hermetic.Codec.«reply/2», hs, Lynx.Term.getMapKeys_single, hR, hN, Erlang.maps.«find/2», hl,
    Elixir.Hermetic.Codec.«or_error/2»]

theorem reply_missing (name vals : Lynx.Term)
    (hs : Elixir.Hermetic.Codec.«split/1» r = .ok (.tuple #[.atom "ok", name, vals]))
    (hl : Lynx.Term.mapLookup rs name = none) :
    Elixir.Hermetic.Codec.«reply/2» (D k) (.map es) r =
      .ok (.tuple #[.atom "error", .tuple #[.atom "no_such_reply", N]]) := by
  simp [Elixir.Hermetic.Codec.«reply/2», hs, Lynx.Term.getMapKeys_single, hR, hN, Erlang.maps.«find/2», hl,
    Elixir.Hermetic.Codec.«or_error/2»]

end reply

theorem allowed_atom (k : Nat) (rs : List (Lynx.Term × Lynx.Term)) (a : String)
    (h1 : a ≠ "nil") (h2 : a ≠ "true") (h3 : a ≠ "false")
    (hl : Lynx.Term.mapLookup rs (.atom a) = some .nil) :
    «reply_allowed?/2» (D k) (.map rs) (.atom a) = .ok (.atom "true") := by
  simp [«reply_allowed?/2», Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2», Lynx.Except.andAlso, h1, h2, h3,
    Erlang.maps.«find/2», hl]

theorem allowed_tuple (k : Nat) (rs : List (Lynx.Term × Lynx.Term)) (a : String) (rest : List Lynx.Term)
    (hne : rest ≠ []) (F : Lynx.Term) (hl : Lynx.Term.mapLookup rs (.atom a) = some F) :
    «reply_allowed?/2» (D k) (.map rs) (.tuple ⟨.atom a :: rest⟩) =
      «fields_allowed?/2» (D k) F (Lynx.Term.list rest) := by
  obtain ⟨y, rest, rfl⟩ : ∃ y ys, rest = y :: ys := by
    cases rest with
    | nil => exact absurd rfl hne
    | cons y ys => exact ⟨y, ys, rfl⟩
  have big : (1 : Int) < (rest.length : Int) + 1 + 1 := by omega
  simp [«reply_allowed?/2», Lynx.Except.andAlso, Erlang.erlang.«tuple_to_list/1»,
    Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith, big, Erlang.maps.«find/2», hl]

theorem lookup_mem (rs : List (Lynx.Term × Lynx.Term)) (key v : Lynx.Term)
    (hl : Lynx.Term.mapLookup rs key = some v) : ∃ e ∈ Lynx.Term.mapEntries rs, e.2 = v := by
  rw [← Lynx.Term.mapLookup_mapEntries] at hl
  simp only [Lynx.Term.mapLookup, Option.map_eq_some_iff] at hl
  obtain ⟨e, he, rfl⟩ := hl
  exact ⟨e, List.mem_of_find?_eq_some he, rfl⟩

theorem outcome_error (x : Lynx.Term) :
    «outcome?/1» (.tuple #[.atom "error", x]) = .ok (.atom "true") := by
  simp [«outcome?/1»]

def ReplyRes (j : Nat) (rs : List (Lynx.Term × Lynx.Term)) (r : Lynx.Term)
    (res : Except Lynx.Exception Lynx.Term) : Prop :=
  ∃ v, res = .ok v ∧ «outcome?/1» v = .ok (.atom "true") ∧
    (v = .atom "ok" → «reply_allowed?/2» (D (j + 1)) (.map rs) r = .ok (.atom "true"))

theorem reply_main (es rs : List (Lynx.Term × Lynx.Term)) (N : Lynx.Term)
    (hR : Lynx.Term.mapLookup es (.atom "replies") = some (.map rs))
    (hN : Lynx.Term.mapLookup es (.atom "name") = some N)
    (hF : ∀ e ∈ Lynx.Term.mapEntries rs, FieldsOK e.2) (r : Lynx.Term) :
    ∃ K, ∀ j, K ≤ j → ReplyRes j rs r (Elixir.Hermetic.Codec.«reply/2» (D (j + 1)) (.map es) r) := by
  have found : ∀ key F, Lynx.Term.mapLookup rs key = some F → FieldsOK F := by
    intro key F hl
    obtain ⟨e, he, rfl⟩ := lookup_mem rs key F hl
    exact hF e he
  rcases split_cases r with hs | ⟨a, rfl, h1, h2, h3, hs⟩ | ⟨a, rest, hne, rfl, hs⟩
  · refine ⟨0, fun j _ => ⟨notMessage, reply_not (j + 1) es r hs, ?_, ?_⟩⟩
    · simp [notMessage, «outcome?/1»]
    · intro h; simp [notMessage] at h
  · cases hl : Lynx.Term.mapLookup rs (.atom a) with
    | none =>
      refine ⟨0, fun j _ => ⟨_, reply_missing (j + 1) es rs N _ hR hN _ _ hs hl, outcome_error _, ?_⟩⟩
      intro h; simp at h
    | some F =>
      obtain ⟨L, rfl, _⟩ := found _ _ hl
      refine ⟨0, fun j _ => ?_⟩
      rw [reply_found (j + 1) es rs N _ hR hN _ _ _ hs hl]
      have spec := fields_spec j L [] (by simp)
      rcases spec with e | ⟨n, e⟩ | ⟨e, len, _⟩
      · exact ⟨_, e, outcome_error _, fun h => by simp at h⟩
      · exact ⟨_, e, outcome_error _, fun h => by simp [badField] at h⟩
      · refine ⟨_, e, by simp [«outcome?/1»], fun _ => ?_⟩
        simp at len
        subst len
        exact allowed_atom (j + 1) rs a h1 h2 h3 (by simpa [Lynx.Term.list] using hl)
  · cases hl : Lynx.Term.mapLookup rs (.atom a) with
    | none =>
      refine ⟨0, fun j _ => ⟨_, reply_missing (j + 1) es rs N _ hR hN _ _ hs hl, outcome_error _, ?_⟩⟩
      intro h; simp at h
    | some F =>
      obtain ⟨L, rfl, hL⟩ := found _ _ hl
      obtain ⟨K, hK⟩ := eventually_all (L.zip rest)
        (fun k z => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) z.1.2 z.2))
        (fun z hz => hL z.1 (List.of_mem_zip hz).1 z.2)
      refine ⟨K, fun j hj => ?_⟩
      rw [reply_found (j + 1) es rs N _ hR hN _ _ _ hs hl]
      have spec := fields_spec j L rest (hK j hj)
      rcases spec with e | ⟨n, e⟩ | ⟨e, len, hall⟩
      · exact ⟨_, e, outcome_error _, fun h => by simp at h⟩
      · exact ⟨_, e, outcome_error _, fun h => by simp [badField] at h⟩
      · refine ⟨_, e, by simp [«outcome?/1»], fun _ => ?_⟩
        rw [allowed_tuple (j + 1) rs a rest hne _ hl]
        exact fields_allowed_true j L rest len hall

theorem replies_ok (E : List (Lynx.Term × Lynx.Term))
    (h : «replies?/1» (Lynx.Term.list (E.map fun e => .tuple #[e.1, e.2])) = .ok (.atom "true")) :
    ∀ e ∈ E, FieldsOK e.2 := by
  induction E with
  | nil => simp
  | cons e es ih =>
    simp only [List.map, Lynx.Term.list] at h
    rw [«replies?/1».eq_def] at h
    simp only at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    intro x hx
    simp at hx
    rcases hx with rfl | hx
    · exact fields_ok _ h1
    · exact ih h2 x hx

theorem entry_ok (entry : Lynx.Term) (h : «entry?/1» entry = .ok (.atom "true")) :
    ∃ es rs N, entry = .map es ∧ Lynx.Term.mapLookup es (.atom "replies") = some (.map rs) ∧
      Lynx.Term.mapLookup es (.atom "name") = some N ∧ ∀ e ∈ Lynx.Term.mapEntries rs, FieldsOK e.2 := by
  simp only [«entry?/1»] at h
  obtain ⟨h1, h2⟩ := andAlso_true h
  obtain ⟨h1, h3⟩ := andAlso_true h1
  obtain ⟨h1, h4⟩ := andAlso_true h1
  obtain ⟨h1, h5⟩ := andAlso_true h1
  obtain ⟨es, rfl⟩ : ∃ es, entry = .map es := by
    cases entry <;> simp [Erlang.erlang.«is_map/1»] at h1; exact ⟨_, rfl⟩
  simp only [Erlang.erlang.«is_map_key/2»] at h4 h5
  cases hn : Lynx.Term.mapLookup es (.atom "name") with
  | none => simp [hn] at h5
  | some N =>
    cases hr : Lynx.Term.mapLookup es (.atom "replies") with
    | none => simp [hr] at h4
    | some R =>
      simp [Erlang.erlang.«map_get/2», hr] at h3 h2
      obtain ⟨rs, rfl⟩ : ∃ rs, R = .map rs := by
        cases R <;> simp [Erlang.erlang.«is_map/1»] at h3; exact ⟨_, rfl⟩
      simp [Erlang.maps.«to_list/1»] at h2
      exact ⟨es, rs, N, rfl, hr, hn, replies_ok _ h2⟩

theorem t_reply_total (entry r : Lynx.Term)
    (requires : «reply_total:requires/2» entry r = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «reply_total:ensures/2» Erlang.program.fun_table depth entry r = Except.ok Lynx.Term.true := by
  obtain ⟨es, rs, N, rfl, hR, hN, hF⟩ := entry_ok entry requires
  obtain ⟨K, hK⟩ := reply_main es rs N hR hN hF r
  refine ⟨K + 1, fun d hd => ?_⟩
  obtain ⟨j, rfl⟩ : ∃ j, d = j + 1 := ⟨d - 1, by omega⟩
  obtain ⟨v, e, ho, _⟩ := hK j (by omega)
  simp only [Lynx.apply, «reply_total:ensures/2»]
  simp only [D] at e
  simp [e, ho]

theorem t_reply_sound (entry r : Lynx.Term)
    (requires : «reply_sound:requires/2» entry r = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «reply_sound:ensures/2» Erlang.program.fun_table depth entry r = Except.ok Lynx.Term.true := by
  obtain ⟨es, rs, N, rfl, hR, hN, hF⟩ := entry_ok entry requires
  obtain ⟨K, hK⟩ := reply_main es rs N hR hN hF r
  refine ⟨K + 1, fun d hd => ?_⟩
  obtain ⟨j, rfl⟩ : ∃ j, d = j + 1 := ⟨d - 1, by omega⟩
  obtain ⟨v, e, _, ha⟩ := hK j (by omega)
  simp only [Lynx.apply, «reply_sound:ensures/2»]
  simp only [D] at e ha
  by_cases hv : v = .atom "ok"
  · subst hv
    simp [e, Erlang.erlang.«=/=/2», Lynx.Except.orElse, Erlang.erlang.«map_get/2», hR, ha rfl]
  · have : Lynx.Term.equalExact (Lynx.Term.fuel v (.atom "ok")) v (.atom "ok") = false := by
      cases hq : Lynx.Term.equalExact (Lynx.Term.fuel v (.atom "ok")) v (.atom "ok")
      · rfl
      · exfalso; apply hv
        cases v <;> simp_all [Lynx.Term.equalExact_eq_decide, Lynx.Term.compareExact_step, Lynx.Term.Compare.compareStep]
    simp only [e, Erlang.erlang.«=/=/2»]
    simp only [Lynx.Except.orElse, bind, Except.bind]
    split
    · rfl
    · rename_i hx; split at hx <;> simp_all
    · rename_i hx; split at hx <;> simp_all

theorem predicate_list_inv (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, IsBool (Lynx.Dispatcher.pure (D k) f #[x])) :
    (Elixir.Enum.«predicate_list/3» (D k) (Lynx.Term.list l) (.atom "true") f = .ok (.atom "true") ∧
      ∀ x ∈ l, Lynx.Dispatcher.pure (D k) f #[x] = .ok (.atom "true")) ∨
    Elixir.Enum.«predicate_list/3» (D k) (Lynx.Term.list l) (.atom "true") f = .ok (.atom "false") := by
  induction l with
  | nil => left; simp [Lynx.Term.list, Elixir.Enum.«predicate_list/3»]
  | cons x xs ih =>
    rcases h x (by simp) with hx | hx
    · rcases ih (fun y hy => h y (by simp [hy])) with ⟨e, hall⟩ | e
      · left
        refine ⟨?_, ?_⟩
        · rw [Elixir.Enum.«predicate_list/3».eq_def]
          simp [Lynx.Term.list, hx, Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2»]
          simpa [Lynx.Term.list] using e
        · intro y hy; simp at hy; rcases hy with rfl | hy
          · exact hx
          · exact hall y hy
      · right
        rw [Elixir.Enum.«predicate_list/3».eq_def]
        simp [Lynx.Term.list, hx, Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2»]
        simpa [Lynx.Term.list] using e
    · right
      rw [Elixir.Enum.«predicate_list/3».eq_def]
      simp [Lynx.Term.list, hx, Lynx.Term.isMember, Lynx.Except.guard, Erlang.erlang.«==/2», Erlang.erlang.«not/1»]

theorem all_list_inv (k : Nat) (f : Lynx.Term) (l : List Lynx.Term)
    (h : ∀ x ∈ l, IsBool (Lynx.Dispatcher.pure (D k) f #[x])) :
    (Elixir.Enum.«all?/2» (D k) (Lynx.Term.list l) f = .ok (.atom "true") ∧
      ∀ x ∈ l, Lynx.Dispatcher.pure (D k) f #[x] = .ok (.atom "true")) ∨
    Elixir.Enum.«all?/2» (D k) (Lynx.Term.list l) f = .ok (.atom "false") := by
  have := predicate_list_inv k f l h
  cases l <;> simpa [Elixir.Enum.«all?/2»] using this

theorem find_value_res (k : Nat) (f : Lynx.Term) (L : List (Lynx.Term × Lynx.Term))
    (Q : Lynx.Term × Lynx.Term → Prop)
    (h : ∀ p ∈ L, (Lynx.Dispatcher.pure (D k) f #[pairTerm p] = .ok (.atom "nil") ∧ Q p) ∨
      ∃ x, Lynx.Dispatcher.pure (D k) f #[pairTerm p] = .ok (.tuple #[.atom "error", x])) :
    (Elixir.Enum.«find_value/3» (D k) (Lynx.Term.list (L.map pairTerm)) (.atom "ok") f = .ok (.atom "ok") ∧
      ∀ p ∈ L, Q p) ∨
    ∃ x, Elixir.Enum.«find_value/3» (D k) (Lynx.Term.list (L.map pairTerm)) (.atom "ok") f =
      .ok (.tuple #[.atom "error", x]) := by
  have : (Elixir.Enum.«find_value_list/3» (D k) (Lynx.Term.list (L.map pairTerm)) (.atom "ok") f = .ok (.atom "ok") ∧
      ∀ p ∈ L, Q p) ∨
    ∃ x, Elixir.Enum.«find_value_list/3» (D k) (Lynx.Term.list (L.map pairTerm)) (.atom "ok") f =
      .ok (.tuple #[.atom "error", x]) := by
    induction L with
    | nil => left; simp [Lynx.Term.list, Elixir.Enum.«find_value_list/3»]
    | cons p ps ih =>
      rcases h p (by simp) with ⟨hp, q⟩ | ⟨x, hp⟩
      · rcases ih (fun y hy => h y (by simp [hy])) with ⟨e, hall⟩ | ⟨x, e⟩
        · left
          refine ⟨?_, ?_⟩
          · rw [Elixir.Enum.«find_value_list/3».eq_def]
            simp [Lynx.Term.list, hp, Lynx.Term.isMember, Lynx.Except.guard]
            simpa [Lynx.Term.list] using e
          · intro y hy; simp at hy; rcases hy with rfl | hy
            · exact q
            · exact hall y hy
        · right; refine ⟨x, ?_⟩
          rw [Elixir.Enum.«find_value_list/3».eq_def]
          simp [Lynx.Term.list, hp, Lynx.Term.isMember, Lynx.Except.guard]
          simpa [Lynx.Term.list] using e
      · right; refine ⟨x, ?_⟩
        rw [Elixir.Enum.«find_value_list/3».eq_def]
        simp [Lynx.Term.list, hp, Lynx.Term.isMember, Lynx.Except.guard]
  cases L <;> simpa [Elixir.Enum.«find_value/3», Lynx.Term.list] using this

def helloFun (h : Lynx.Term) : Lynx.Term := .function false "Elixir.Hermetic.Codec" "-hello/2-fun-1-" 1 #[h]

theorem hello_step (j : Nat) (es : List (Lynx.Term × Lynx.Term)) (p : Lynx.Term × Lynx.Term)
    (hb : IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) p.2 ((Lynx.Term.mapLookup es p.1).getD .nil))) :
    (Lynx.Dispatcher.pure (D (j + 1)) (helloFun (.map es)) #[pairTerm p] = .ok (.atom "nil") ∧
      «hello_field_ok?/3» (D j) (.map es) p.1 p.2 = .ok (.atom "true")) ∨
    ∃ x, Lynx.Dispatcher.pure (D (j + 1)) (helloFun (.map es)) #[pairTerm p] = .ok (.tuple #[.atom "error", x]) := by
  obtain ⟨f, t⟩ := p
  simp only [helloFun, pairTerm, Erlang.program.«Elixir.Hermetic.Codec:-hello/2-fun-1-/1».pure]
  simp only [Elixir.Hermetic.Codec.«-hello/2-fun-1-/2», «hello_field_ok?/3», Erlang.maps.«find/2»]
  cases hl : Lynx.Term.mapLookup es f with
  | some v =>
    simp [hl] at hb
    rcases hb with e | e <;> simp [e, Lynx.Term.isMember, Lynx.Except.guard]
  | none =>
    simp
    split <;> simp

def Named (L : List (Lynx.Term × Lynx.Term)) (k : Lynx.Term) : Prop :=
  ∃ p ∈ L, Lynx.Term.compareExact (Lynx.Term.fuel k p.1) k p.1 = .eq

theorem named_true (k : Lynx.Term) (L : List (Lynx.Term × Lynx.Term)) (hk : Named L k) :
    «named?/2» k (Lynx.Term.list (L.map pairTerm)) = .ok (.atom "true") := by
  induction L with
  | nil => obtain ⟨p, hp, _⟩ := hk; simp at hp
  | cons q qs ih =>
    simp only [List.map, Lynx.Term.list, pairTerm]
    rw [«named?/2».eq_def]
    by_cases e : Lynx.Term.compareExact (Lynx.Term.fuel k q.1) k q.1 = .eq
    · simp [Erlang.erlang.«=:=/2», e, Lynx.Except.orElse]
    · have : Named qs k := by
        obtain ⟨p, hp, hpe⟩ := hk
        simp at hp
        rcases hp with rfl | hp
        · exact absurd hpe e
        · exact ⟨p, hp, hpe⟩
      have := ih this
      try simp only [List.map, Lynx.Term.list, pairTerm] at this
      simp [Erlang.erlang.«=:=/2», e, Lynx.Except.orElse, this]

theorem all_named_true (keys : List Lynx.Term) (L : List (Lynx.Term × Lynx.Term))
    (h : ∀ k ∈ keys, Named L k) :
    «all_named?/2» (Lynx.Term.list keys) (Lynx.Term.list (L.map pairTerm)) = .ok (.atom "true") := by
  induction keys with
  | nil => simp [Lynx.Term.list, «all_named?/2»]
  | cons k ks ih =>
    simp only [Lynx.Term.list]
    rw [«all_named?/2».eq_def]
    have := ih (fun y hy => h y (by simp [hy]))
    try simp only [Lynx.Term.list] at this
    simp [named_true k L (h k (by simp)), this, Lynx.Except.andAlso]

theorem known_key (L : List (Lynx.Term × Lynx.Term)) (x : Lynx.Term) :
    (Erlang.erlang.«is_map_key/2» x (.map (Lynx.Term.mapPutAll [] L)) = .ok (.atom "true") ∧ Named L x) ∨
    Erlang.erlang.«is_map_key/2» x (.map (Lynx.Term.mapPutAll [] L)) = .ok (.atom "false") := by
  simp only [Erlang.erlang.«is_map_key/2»]
  by_cases hs : (Lynx.Term.mapLookup (Lynx.Term.mapPutAll [] L) x).isSome
  · left
    refine ⟨by simp [hs], ?_⟩
    rw [Lynx.Term.mapLookup_mapPutAll] at hs
    have e0 : Lynx.Term.mapLookup [] x = none := rfl
    rw [e0, Option.or_none] at hs
    have this := hs
    rw [Lynx.Term.mapLookup_isSome] at this
    obtain ⟨e, he, hc⟩ := this
    exact ⟨e, List.mem_reverse.mp he, hc⟩
  · right; simp [hs]

theorem pairList_pairs (L : List (Lynx.Term × Lynx.Term)) :
    Lynx.Term.pairList? (Lynx.Term.list (L.map pairTerm)) = some L := by
  have : L.map pairTerm = L.map fun pair => .tuple #[pair.1, pair.2] := rfl
  rw [this, Lynx.Term.pairList?_list]

def HelloRes (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (h : Lynx.Term)
    (res : Except Lynx.Exception Lynx.Term) : Prop :=
  ∃ v, res = .ok v ∧ «outcome?/1» v = .ok (.atom "true") ∧
    (v = .atom "ok" → «hello_allowed?/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) h = .ok (.atom "true"))

theorem allowed_hello (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (es : List (Lynx.Term × Lynx.Term))
    (ns : ∀ a, Lynx.Term.mapLookup es (.atom "__struct__") ≠ some (.atom a))
    (hn : ∀ x ∈ (Lynx.Term.mapEntries es).map Prod.fst, Named L x)
    (hq : ∀ p ∈ L, «hello_field_ok?/3» (D j) (.map es) p.1 p.2 = .ok (.atom "true")) :
    «hello_allowed?/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) (.map es) = .ok (.atom "true") := by
  have all := all_list_true (j + 1)
    (.function false "Elixir.Hermetic.CodecLawsTest" "-hello_allowed?/2-fun-0-" 1 #[.map es])
    (L.map pairTerm) (by
      intro x hx
      simp only [List.mem_map] at hx
      obtain ⟨p, hp, rfl⟩ := hx
      simp [pairTerm, «-hello_allowed?/2-fun-0-/2», hq p hp])
  have named := all_named_true _ L hn
  simp only [«hello_allowed?/2», Lynx.Term.getMapKeys_single, Erlang.erlang.«is_map/1», Erlang.maps.«keys/1»]
  cases hs : Lynx.Term.mapLookup es (.atom "__struct__") with
  | none => simp [Lynx.Except.andAlso, named, all]
  | some s =>
    cases s
    case atom a => exact absurd hs (ns a)
    all_goals simp [Lynx.Except.andAlso, Lynx.Except.guard, Lynx.Except.tryWith, named, all]

theorem hello_tail (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (es : List (Lynx.Term × Lynx.Term))
    (ns : ∀ a, Lynx.Term.mapLookup es (.atom "__struct__") ≠ some (.atom a))
    (hK : ∀ p ∈ L, IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) p.2 ((Lynx.Term.mapLookup es p.1).getD .nil))) :
    HelloRes j L (.map es)
      ((match (if L.length < (List.eraseDupsBy (fun a b => decide (Lynx.Term.compareExact (a.fuel b) a b = .eq))
            (es.map Prod.fst)).length then Lynx.Term.atom "true" else .atom "false") with
       | .atom "true" => .ok (.tuple #[.atom "error", .atom "bad_hello"])
       | .atom "false" => do
           let k ← Erlang.maps.«keys/1» (.map es)
           let g ← Elixir.Enum.«all?/2» (D (j + 1)) k
             (.function false "Elixir.Hermetic.Codec" "-hello/2-fun-0-" 1 #[.map (Lynx.Term.mapPutAll [] L)])
           (match g with
           | .atom "false" => .ok (.tuple #[.atom "error", .atom "bad_hello"])
           | .atom "true" => Elixir.Enum.«find_value/3» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) (.atom "ok")
               (.function false "Elixir.Hermetic.Codec" "-hello/2-fun-1-" 1 #[.map es])
           | _ => .error (.error (.atom "badarg")) : Except Lynx.Exception Lynx.Term)
       | x => .error (.error (.tuple #[.atom "case_clause", x]))) : Except Lynx.Exception Lynx.Term) := by
  by_cases big : L.length < (List.eraseDupsBy (fun a b => decide (Lynx.Term.compareExact (a.fuel b) a b = .eq))
      (es.map Prod.fst)).length
  · simp only [big, ite_true]
    exact ⟨_, rfl, outcome_error _, by simp⟩
  · simp only [big, ite_false, Erlang.maps.«keys/1»]
    have kb := all_list_inv (j + 1)
      (.function false "Elixir.Hermetic.Codec" "-hello/2-fun-0-" 1 #[.map (Lynx.Term.mapPutAll [] L)])
      ((Lynx.Term.mapEntries es).map Prod.fst) (by
        intro x _
        simp only [Erlang.program.«Elixir.Hermetic.Codec:-hello/2-fun-0-/1».pure,
          Elixir.Hermetic.Codec.«-hello/2-fun-0-/2»]
        rcases known_key L x with ⟨e, _⟩ | e
        · left; exact e
        · right; exact e)
    rcases kb with ⟨ek, hk⟩ | ek
    · simp only [D] at ek
      simp only [bind, Except.bind, ek]
      rcases find_value_res (j + 1) (helloFun (.map es)) L
          (fun p => «hello_field_ok?/3» (D j) (.map es) p.1 p.2 = .ok (.atom "true"))
          (fun p hp => hello_step j es p (hK p hp)) with ⟨ef, hq⟩ | ⟨x, ef⟩
      · simp only [helloFun, D] at ef
        refine ⟨_, ef, by simp [«outcome?/1»], fun _ => allowed_hello j L es ns ?_ hq⟩
        intro x hx
        have := hk x hx
        simp only [Erlang.program.«Elixir.Hermetic.Codec:-hello/2-fun-0-/1».pure,
          Elixir.Hermetic.Codec.«-hello/2-fun-0-/2»] at this
        rcases known_key L x with ⟨_, e⟩ | e
        · exact e
        · rw [e] at this; simp at this
      · simp only [helloFun, D] at ef
        exact ⟨_, ef, outcome_error _, fun h => by simp at h⟩
    · simp only [D] at ek
      simp only [bind, Except.bind, ek]
      exact ⟨_, rfl, outcome_error _, by simp⟩

theorem hello_map (j : Nat) (L : List (Lynx.Term × Lynx.Term)) (es : List (Lynx.Term × Lynx.Term))
    (hK : ∀ p ∈ L, IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) p.2 ((Lynx.Term.mapLookup es p.1).getD .nil))) :
    HelloRes j L (.map es) (Elixir.Hermetic.Codec.«hello/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) (.map es)) := by
  rw [Elixir.Hermetic.Codec.«hello/2».eq_def]
  split
  · rename_i heq; cases L <;> simp [Lynx.Term.list] at heq
  cases hs : Lynx.Term.mapLookup es (.atom "__struct__") with
  | some s =>
    cases s
    case atom a =>
      simp [Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2», hs, Lynx.Except.andAlso, Lynx.Except.tryWith,
        Erlang.erlang.«map_get/2», Erlang.erlang.«not/1»]
      exact ⟨_, rfl, outcome_error _, by simp⟩
    all_goals
      simp [Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2», hs, Lynx.Except.andAlso, Lynx.Except.tryWith,
        Erlang.erlang.«map_get/2», Erlang.erlang.«not/1»,
        Elixir.Map.«new/1», is_list_list, Erlang.maps.«from_list/1», pairList_pairs, Erlang.erlang.«map_size/1»]
      exact hello_tail j L es (by simp [hs]) hK
  | none =>
    simp [Erlang.erlang.«is_map/1», Erlang.erlang.«is_map_key/2», hs, Lynx.Except.andAlso, Lynx.Except.tryWith,
      Elixir.Map.«new/1», is_list_list, Erlang.maps.«from_list/1», pairList_pairs, Erlang.erlang.«map_size/1»]
    exact hello_tail j L es (by simp [hs]) hK

theorem hello_main (L : List (Lynx.Term × Lynx.Term)) (hL : ∀ p ∈ L, ValidOK p.2) (h : Lynx.Term) :
    ∃ K, ∀ j, K ≤ j →
      HelloRes j L h (Elixir.Hermetic.Codec.«hello/2» (D (j + 1)) (Lynx.Term.list (L.map pairTerm)) h) := by
  cases h
  case map es =>
    obtain ⟨K, hK⟩ := eventually_all L
      (fun k p => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) p.2 ((Lynx.Term.mapLookup es p.1).getD .nil)))
      (fun p hp => hL p hp _)
    exact ⟨K, fun j hj => hello_map j L es (hK j hj)⟩
  all_goals
    refine ⟨0, fun j _ => ?_⟩
    rw [Elixir.Hermetic.Codec.«hello/2».eq_def]
    split
    · rename_i heq; cases L <;> simp [Lynx.Term.list] at heq
    · simp [Erlang.erlang.«is_map/1», Lynx.Except.andAlso, Lynx.Except.tryWith]
      exact ⟨_, rfl, outcome_error _, by simp⟩

theorem t_hello_sound (fields hello : Lynx.Term)
    (requires : «hello_sound:requires/2» fields hello = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «hello_sound:ensures/2» Erlang.program.fun_table depth fields hello = Except.ok Lynx.Term.true := by
  obtain ⟨L, rfl, hL⟩ := fields_ok fields requires
  obtain ⟨K, hK⟩ := hello_main L hL hello
  refine ⟨K + 1, fun d hd => ?_⟩
  obtain ⟨j, rfl⟩ : ∃ j, d = j + 1 := ⟨d - 1, by omega⟩
  obtain ⟨v, e, _, ha⟩ := hK j (by omega)
  simp only [Lynx.apply, «hello_sound:ensures/2»]
  simp only [D] at e ha
  by_cases hv : v = .atom "ok"
  · subst hv
    simp [e, Erlang.erlang.«=/=/2», Lynx.Except.orElse, ha rfl]
  · simp only [e, Erlang.erlang.«=/=/2»]
    simp only [Lynx.Except.orElse, bind, Except.bind]
    split
    · rfl
    · rename_i hx; split at hx <;> simp_all
    · rename_i hx; split at hx <;> simp_all

theorem hello_nil_res (k : Nat) (h : Lynx.Term) :
    Elixir.Hermetic.Codec.«hello/2» (D k) (.atom "nil") h =
      .ok (if Lynx.Term.equal (Lynx.Term.fuel h (.map [])) h (.map []) then .atom "ok"
        else .tuple #[.atom "error", .atom "bad_hello"]) := by
  rw [Elixir.Hermetic.Codec.«hello/2».eq_def]
  simp only [Erlang.erlang.«==/2»]
  split <;> simp

theorem t_hello_total (fields hello : Lynx.Term)
    (requires : «hello_total:requires/2» fields hello = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «hello_total:ensures/2» Erlang.program.fun_table depth fields hello = Except.ok Lynx.Term.true := by
  by_cases hn : fields = .atom "nil"
  · subst hn
    refine ⟨0, fun d _ => ?_⟩
    simp only [Lynx.apply, «hello_total:ensures/2»]
    have := hello_nil_res d hello
    simp only [D] at this
    rw [this]
    split <;> simp [«outcome?/1»]
  · have req : «fields?/1» fields = .ok (.atom "true") := by
      simp only [«hello_total:requires/2», Erlang.erlang.«=:=/2», Lynx.Except.orElse] at requires
      have : Lynx.Term.equalExact (Lynx.Term.fuel fields (.atom "nil")) fields (.atom "nil") = false := by
        cases hq : Lynx.Term.equalExact (Lynx.Term.fuel fields (.atom "nil")) fields (.atom "nil")
        · rfl
        · exfalso; apply hn
          cases fields <;> simp_all [Lynx.Term.equalExact_eq_decide, Lynx.Term.compareExact_step,
            Lynx.Term.Compare.compareStep]
      simp only [Lynx.Term.equalExact_eq_decide, decide_eq_false_iff_not] at this
      simpa [this] using requires
    obtain ⟨L, rfl, hL⟩ := fields_ok fields req
    obtain ⟨K, hK⟩ := hello_main L hL hello
    refine ⟨K + 1, fun d hd => ?_⟩
    obtain ⟨j, rfl⟩ : ∃ j, d = j + 1 := ⟨d - 1, by omega⟩
    obtain ⟨v, e, ho, _⟩ := hK j (by omega)
    simp only [Lynx.apply, «hello_total:ensures/2»]
    simp only [D] at e
    simp [e, ho]

theorem equal_empty (h : Lynx.Term)
    (eq : Lynx.Term.equal (Lynx.Term.fuel h (.map [])) h (.map []) = true) : h = .map [] := by
  rw [Lynx.Term.equal_iff] at eq
  cases h
  case map es =>
    cases es with
    | nil => rfl
    | cons e rest =>
      exfalso
      have := Lynx.Term.lookup_of_map_compare_eq (e :: rest) [] eq e.1
      simp [Lynx.Term.mapLookup] at this
  all_goals
    rw [Lynx.Term.compare_step] at eq
    simp [Lynx.Term.Compare.compareStep] at eq

theorem t_hello_nil (hello : Lynx.Term) (canonical : Lynx.Term.Canonical hello) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «hello_nil:ensures/1» Erlang.program.fun_table depth hello = Except.ok Lynx.Term.true := by
  refine ⟨0, fun d _ => ?_⟩
  simp only [Lynx.apply, «hello_nil:ensures/1»]
  have := hello_nil_res d hello
  simp only [D] at this
  rw [this]
  by_cases he : hello = .map []
  · subst he
    simp [Erlang.erlang.«=:=/2»]
  · have ne : Lynx.Term.equal (Lynx.Term.fuel hello (.map [])) hello (.map []) = false := by
      cases hq : Lynx.Term.equal (Lynx.Term.fuel hello (.map [])) hello (.map [])
      · rfl
      · exact absurd (equal_empty hello hq) he
    have nx : Lynx.Term.equalExact (Lynx.Term.fuel hello (.map [])) hello (.map []) = false := by
      cases hq : Lynx.Term.equalExact (Lynx.Term.fuel hello (.map [])) hello (.map [])
      · rfl
      · rw [Lynx.Term.equalExact_iff] at hq
        exact absurd (Lynx.Term.eq_of_canonical canonical (by constructor <;> simp) hq) he
    simp only [Lynx.Term.equalExact_eq_decide, decide_eq_false_iff_not] at nx
    simp only [ne]
    simp [Erlang.erlang.«=:=/2», nx]

theorem contract_found :
    (Lynx.Dispatcher.find Erlang.program.fun_table "Elixir.Hermetic.CodecLawsTest.Contract" "__hermetic__" 1).isSome = true := by
  decide +kernel

theorem apply_messages (k : Nat) :
    Erlang.erlang.«apply/3» (D k) (.atom "Elixir.Hermetic.CodecLawsTest.Contract") (.atom "__hermetic__")
        (Lynx.Term.list [.atom "messages"]) =
      Elixir.Hermetic.CodecLawsTest.Contract.«__hermetic__/1» (.atom "messages") := by
  have hr : (D k).resolve = Lynx.Dispatcher.named Erlang.program.fun_table := by
    cases k <;> rfl
  simp [Erlang.erlang.«apply/3», hr, Lynx.Dispatcher.named, contract_found, Lynx.Term.properList?,
    Elixir.Enum.«Elixir.Hermetic.CodecLawsTest.Contract:__hermetic__/1»]

theorem eq_atom_iff (s : String) (x : Lynx.Term) :
    Lynx.Term.compare (Lynx.Term.fuel (.atom s) x) (.atom s) x = .eq ↔ x = .atom s := by
  cases x <;> rw [Lynx.Term.compare_step] <;> simp [Lynx.Term.Compare.compareStep]
  all_goals exact eq_comm

theorem eq_atom_same (s : String) :
    Erlang.erlang.«==/2» (.atom s) (.atom s) = .ok (.atom "true") := by
  simp [Erlang.erlang.«==/2»]

theorem eq_atom_other (s : String) (x : Lynx.Term) (h : x ≠ .atom s) :
    Erlang.erlang.«==/2» (.atom s) x = .ok (.atom "false") := by
  have : ¬ Lynx.Term.compare (Lynx.Term.fuel (.atom s) x) (.atom s) x = .eq := by rw [eq_atom_iff]; exact h
  simp [Erlang.erlang.«==/2», this]

def MsgRes (j : Nat) (kind sender m : Lynx.Term) (res : Except Lynx.Exception Lynx.Term) : Prop :=
  ∃ v, res = .ok v ∧ «message_allowed?/4» (D (j + 1)) v kind sender m = .ok (.atom "true")

theorem message_found (j : Nat) (kind sender m : Lynx.Term) (a : String) (Vs : List Lynx.Term)
    (ms ees : List (Lynx.Term × Lynx.Term)) (ks fs : String) (L : List (Lynx.Term × Lynx.Term))
    (hs : Elixir.Hermetic.Codec.«split/1» m = .ok (.tuple #[.atom "ok", .atom a, Lynx.Term.list Vs]))
    (hn : «name_values/1» m = .ok (.tuple #[.atom "ok", .atom a, Lynx.Term.list Vs]))
    (hM : Elixir.Hermetic.CodecLawsTest.Contract.«__hermetic__/1» (.atom "messages") = .ok (.map ms))
    (hl : Lynx.Term.mapLookup ms (.atom a) = some (.map ees))
    (hk : Lynx.Term.mapLookup ees (.atom "kind") = some (.atom ks))
    (hf : Lynx.Term.mapLookup ees (.atom "from") = some (.atom fs))
    (hfl : Lynx.Term.mapLookup ees (.atom "fields") = some (Lynx.Term.list (L.map pairTerm)))
    (hb : ∀ z ∈ L.zip Vs, IsBool (Elixir.Hermetic.Codec.«valid?/2» (D j) z.1.2 z.2)) :
    MsgRes j kind sender m
      (Elixir.Hermetic.Codec.«message/4» (D (j + 1)) (.atom "Elixir.Hermetic.CodecLawsTest.Contract") kind sender m) := by
  simp only [Elixir.Hermetic.Codec.«message/4», hs, Elixir.Hermetic.Codec.«entry/2»]
  rw [apply_messages]
  simp [Erlang.maps.«find/2», hM, hl, Elixir.Hermetic.Codec.«or_error/2», Lynx.Term.getMapKeys_single, hk]
  by_cases hkd : kind = .atom ks
  · subst hkd
    simp [eq_atom_same, hf, hfl]
    by_cases hsd : sender = .atom fs ∨ fs = "either"
    · have hm : ∃ x ∈ [sender, Lynx.Term.atom "either"], x = .atom fs := by
        rcases hsd with h | h
        · exact ⟨sender, by simp, h⟩
        · exact ⟨.atom "either", by simp, by rw [h]⟩
      rw [Erlang.lists.«member/2_list»]
      simp only [Lynx.Term.compareExact_eq_atom, hm]
      simp
      rcases fields_spec j L Vs hb with e | ⟨n, e⟩ | ⟨e, len, hall⟩
      · simp only [D] at e
        simp [e]
        exact ⟨_, rfl, by simp [«message_allowed?/4»]⟩
      · simp only [D] at e
        simp [e, badField]
        exact ⟨_, rfl, by simp [«message_allowed?/4»]⟩
      · simp only [D] at e
        simp [e]
        refine ⟨_, rfl, ?_⟩
        have fa := fields_allowed_true j L Vs len hall
        simp only [D] at fa
        simp [«message_allowed?/4», hn, hM, Erlang.maps.«find/2», hl, Erlang.erlang.«=:=/2»,
          Erlang.erlang.«map_get/2», hk, hf, hfl, fa, Lynx.Except.andAlso, Lynx.Except.orElse]
        rcases hsd with rfl | rfl
        · simp
        · by_cases c : Lynx.Term.compareExact ((Lynx.Term.atom "either").fuel sender) (.atom "either") sender = .eq
          · simp [c]
          · simp [c]
    · have hm : ¬ ∃ x ∈ [sender, Lynx.Term.atom "either"], x = .atom fs := by
        intro ⟨x, hx, e⟩
        simp at hx
        rcases hx with rfl | rfl
        · exact hsd (Or.inl e)
        · simp at e; exact hsd (Or.inr e.symm)
      rw [Erlang.lists.«member/2_list»]
      simp only [Lynx.Term.compareExact_eq_atom, hm]
      simp
      exact ⟨_, rfl, by simp [«message_allowed?/4»]⟩
  simp [eq_atom_other _ _ hkd]
  exact ⟨_, rfl, by simp [«message_allowed?/4»]⟩

/-- The entries of `Contract.__hermetic__(:messages)`, as the contract in the law file declares them. -/
def pingFields : List (Lynx.Term × Lynx.Term) := [(.atom "n", .tuple #[.atom "integer", .nil])]
def noteFields : List (Lynx.Term × Lynx.Term) :=
  [(.atom "text", .tuple #[.atom "string", Lynx.Term.list [.tuple #[.atom "max", .integer 64]]]),
   (.atom "tag", .tuple #[.atom "optional", .tuple #[.atom "integer", .nil]])]

def byeEntry : List (Lynx.Term × Lynx.Term) :=
  [(.atom "fields", .nil), (.atom "from", .atom "server"), (.atom "kind", .atom "cast"),
   (.atom "name", .atom "bye"), (.atom "replies", .atom "nil")]
def noteEntry : List (Lynx.Term × Lynx.Term) :=
  [(.atom "fields", Lynx.Term.list (noteFields.map pairTerm)), (.atom "from", .atom "either"),
   (.atom "kind", .atom "cast"), (.atom "name", .atom "note"), (.atom "replies", .atom "nil")]
def pingEntry : List (Lynx.Term × Lynx.Term) :=
  [(.atom "fields", Lynx.Term.list (pingFields.map pairTerm)), (.atom "from", .atom "client"),
   (.atom "kind", .atom "call"), (.atom "name", .atom "ping"),
   (.atom "replies", .map [(.atom "busy", .nil), (.atom "pong", Lynx.Term.list (pingFields.map pairTerm))])]
def messagesMap : List (Lynx.Term × Lynx.Term) :=
  [(.atom "bye", .map byeEntry), (.atom "note", .map noteEntry), (.atom "ping", .map pingEntry)]

theorem messages_eq :
    Elixir.Hermetic.CodecLawsTest.Contract.«__hermetic__/1» (.atom "messages") = .ok (.map messagesMap) := rfl

theorem lookup_messages (a : String) :
    Lynx.Term.mapLookup messagesMap (.atom a) = none ∨
    ∃ (ees : List (Lynx.Term × Lynx.Term)) (ks fs : String) (L : List (Lynx.Term × Lynx.Term)), Lynx.Term.mapLookup messagesMap (.atom a) = some (.map ees) ∧
      Lynx.Term.mapLookup ees (.atom "kind") = some (.atom ks) ∧
      Lynx.Term.mapLookup ees (.atom "from") = some (.atom fs) ∧
      Lynx.Term.mapLookup ees (.atom "fields") = some (Lynx.Term.list (L.map pairTerm)) ∧
      ∀ p ∈ L, ValidOK p.2 := by
  by_cases hb : a = "bye"
  · subst hb; right
    exact ⟨byeEntry, "cast", "server", [], by simp [messagesMap, Lynx.Term.mapLookup], by simp [byeEntry, Lynx.Term.mapLookup],
      by simp [byeEntry, Lynx.Term.mapLookup], by simp [byeEntry, Lynx.Term.mapLookup, Lynx.Term.list], by simp⟩
  by_cases hn : a = "note"
  · subst hn; right
    refine ⟨noteEntry, "cast", "either", noteFields, by simp [messagesMap, Lynx.Term.mapLookup],
      by simp [noteEntry, Lynx.Term.mapLookup], by simp [noteEntry, Lynx.Term.mapLookup],
      by simp [noteEntry, Lynx.Term.mapLookup], ?_⟩
    intro p hp
    simp [noteFields] at hp
    rcases hp with rfl | rfl <;> apply type_ok <;> simp [«type?/1», «options?/1», Lynx.Term.list]
  by_cases hp : a = "ping"
  · subst hp; right
    refine ⟨pingEntry, "call", "client", pingFields, by simp [messagesMap, Lynx.Term.mapLookup],
      by simp [pingEntry, Lynx.Term.mapLookup], by simp [pingEntry, Lynx.Term.mapLookup],
      by simp [pingEntry, Lynx.Term.mapLookup], ?_⟩
    intro p hp
    simp [pingFields] at hp
    subst hp; apply type_ok; simp [«type?/1», «options?/1»]
  left
  simp [messagesMap, Lynx.Term.mapLookup, hb, hn, hp]

theorem message_named (kind sender m : Lynx.Term) (a : String) (Vs : List Lynx.Term)
    (hs : Elixir.Hermetic.Codec.«split/1» m = .ok (.tuple #[.atom "ok", .atom a, Lynx.Term.list Vs]))
    (hn : «name_values/1» m = .ok (.tuple #[.atom "ok", .atom a, Lynx.Term.list Vs])) :
    ∃ K, ∀ j, K ≤ j → MsgRes j kind sender m
      (Elixir.Hermetic.Codec.«message/4» (D (j + 1)) (.atom "Elixir.Hermetic.CodecLawsTest.Contract") kind sender m) := by
  rcases lookup_messages a with hl | ⟨ees, ks, fs, L, hl, hk, hf, hfl, hL⟩
  · refine ⟨0, fun j _ => ⟨.tuple #[.atom "error", .tuple #[.atom "no_such_message", .atom a]], ?_,
      by simp [«message_allowed?/4»]⟩⟩
    simp only [Elixir.Hermetic.Codec.«message/4», hs, Elixir.Hermetic.Codec.«entry/2»]
    rw [apply_messages]
    simp [Erlang.maps.«find/2», messages_eq, hl, Elixir.Hermetic.Codec.«or_error/2»]
  · obtain ⟨K, hK⟩ := eventually_all (L.zip Vs)
      (fun k z => IsBool (Elixir.Hermetic.Codec.«valid?/2» (D k) z.1.2 z.2))
      (fun z hz => hL z.1 (List.of_mem_zip hz).1 z.2)
    exact ⟨K, fun j hj => message_found j kind sender m a Vs messagesMap ees ks fs L hs hn messages_eq hl hk hf hfl
      (hK j hj)⟩

theorem message_main (kind sender m : Lynx.Term) :
    ∃ K, ∀ j, K ≤ j → MsgRes j kind sender m
      (Elixir.Hermetic.Codec.«message/4» (D (j + 1)) (.atom "Elixir.Hermetic.CodecLawsTest.Contract") kind sender m) := by
  rcases split_cases m with hs | ⟨a, rfl, h1, h2, h3, hs⟩ | ⟨a, rest, hne, rfl, hs⟩
  · refine ⟨0, fun j _ => ⟨notMessage, ?_, by simp [notMessage, «message_allowed?/4»]⟩⟩
    simp only [Elixir.Hermetic.Codec.«message/4», hs]
    simp [notMessage]
  · apply message_named kind sender _ a [] hs
    simp [«name_values/1», Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2», Lynx.Except.andAlso, h1, h2, h3,
      Lynx.Term.list]
  · apply message_named kind sender _ a rest hs
    obtain ⟨y, rest, rfl⟩ : ∃ y ys, rest = y :: ys := by
      cases rest with
      | nil => exact absurd rfl hne
      | cons y ys => exact ⟨y, ys, rfl⟩
    have big : (1 : Int) < (rest.length : Int) + 1 + 1 := by omega
    simp [«name_values/1», Lynx.Except.andAlso, Erlang.erlang.«tuple_to_list/1»,
      Erlang.erlang.«tuple_size/1», Lynx.Except.tryWith, big]

theorem t_message_sound (kind sender message : Lynx.Term) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «message_sound:ensures/3» Erlang.program.fun_table depth kind sender message =
        Except.ok Lynx.Term.true := by
  obtain ⟨K, hK⟩ := message_main kind sender message
  refine ⟨K + 1, fun d hd => ?_⟩
  obtain ⟨j, rfl⟩ : ∃ j, d = j + 1 := ⟨d - 1, by omega⟩
  obtain ⟨v, e, ha⟩ := hK j (by omega)
  simp only [D] at e ha
  simp [Lynx.apply, «message_sound:ensures/3», e, ha]

end Elixir.Hermetic.CodecLawsTest
