module

public import Lynx
public import Elixir.Hermetic.AdmissionLawsTest
public import MapLemmas

/-! Lemmas for the laws in `admission_laws_test.exs`. `St es H l` says a map's
entries `es` hold a well-formed admission state: handshaking the map of
entries `H` (distinct keys, at most `l` of them) and limit `l > 0`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.AdmissionLawsTest
open Lynx

def St (es H : List (Term × Term)) (l : Int) : Prop :=
  Term.mapLookup es (.atom "handshaking") = some (.map H) ∧
  Term.mapLookup es (.atom "limit") = some (.integer l) ∧
  Dist H ∧ 0 < l ∧ (H.length : Int) ≤ l

@[simp] theorem cmp_gt {a b : Int} : compare a b = .gt ↔ b < a := by
  rw [Int.compare_eq_ite_lt]; split <;> (try split) <;> simp <;> omega

@[simp] theorem cmp_lt {a b : Int} : compare a b = .lt ↔ a < b := by
  rw [Int.compare_eq_ite_lt]; split <;> (try split) <;> simp <;> omega

@[simp] theorem cmp_le {a b : Int} : (compare a b).isLE = true ↔ a ≤ b := by
  rw [Int.compare_eq_ite_lt]; split <;> (try split) <;> simp [Ordering.isLE] <;> omega

@[simp] theorem cmp_ge {a b : Int} : (compare a b).isGE = true ↔ b ≤ a := by
  rw [Int.compare_eq_ite_lt]; split <;> (try split) <;> simp [Ordering.isGE] <;> omega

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

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

theorem int_of (x : Term) (h : Erlang.erlang.«is_integer/1» x = .ok (.atom "true")) :
    ∃ n : Int, x = .integer n := by
  cases x <;> simp [Erlang.erlang.«is_integer/1»] at h ⊢

theorem map_of (x : Term) (h : Erlang.erlang.«is_map/1» x = .ok (.atom "true")) :
    ∃ es, x = .map es := by
  cases x <;> simp [Erlang.erlang.«is_map/1», Term.true, Term.false] at h ⊢

theorem dist_of_canonical {ws : List (Term × Term)} (c : Term.Canonical (.map ws)) : Dist ws := by
  cases c with
  | map _ p _ _ => exact p.imp fun {a b} h e => by simp [KEq, e] at h

theorem canonical_lookup {es : List (Term × Term)} (c : Term.Canonical (.map es)) {k v : Term}
    (h : Term.mapLookup es k = some v) : Term.Canonical v := by
  obtain ⟨e, m, -, rfl⟩ := lookup_mem h
  cases c with
  | map _ _ _ cv => exact cv e.1 e.2 m

theorem st_shape (a : Term) (ca : Term.Canonical a) (h : «state?/1» a = .ok (.atom "true")) :
    ∃ es H l, a = .map es ∧ St es H l := by
  unfold «state?/1» at h
  simp only at h
  split at h
  · rename_i hm lm hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨lh, ll, -⟩ := hl
    obtain ⟨g, b⟩ := guard_body h
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g3⟩ := andAlso_true g
    obtain ⟨H, rfl⟩ := map_of _ g1
    obtain ⟨l, rfl⟩ := int_of _ g2
    have d := dist_of_canonical (canonical_lookup ca lh)
    simp [size_dist d, Erlang.erlang.«>/2», Erlang.erlang.«=</2», Term.true, Term.false] at g3 b
    exact ⟨es, H, l, rfl, lh, ll, d, g3, b⟩
  · simp at h

theorem st_true {es H : List (Term × Term)} {l : Int} (S : St es H l) : «state?/1» (.map es) = .ok Term.true := by
  obtain ⟨lh, ll, d, g, b⟩ := S
  simp [«state?/1», Term.getMapKeys_map, lh, ll, size_dist d, g, b, Erlang.erlang.«>/2», Erlang.erlang.«=</2»,
    Term.true, Term.false]

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem remove_eq (k : Term) (ws : List (Term × Term)) :
    Erlang.maps.«remove/2» k (.map ws) =
      .ok (.map (ws.filter fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq))) := by
  simp [Erlang.maps.«remove/2»]

theorem filter_put (k v : Term) : ∀ (H : List (Term × Term)),
    (Term.mapPut k v H).filter (fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq)) =
      H.filter (fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq))
  | [] => by simp [Term.mapPut]
  | e :: rest => by
    by_cases h : Term.compareExact (Term.fuel k e.1) k e.1 = .eq
    · simp [Term.mapPut, h]
    · simp [Term.mapPut, h, filter_put k v rest]

theorem filter_none (k : Term) (ws : List (Term × Term)) :
    Term.mapLookup (ws.filter fun e => !decide (Term.compareExact (Term.fuel k e.1) k e.1 = .eq)) k = none := by
  apply lookup_none
  intro x mx
  simp only [List.mem_filter, Bool.not_eq_eq_eq_not, Bool.not_true, decide_eq_false_iff_not] at mx
  exact mx.2

theorem length_put (k v : Term) : ∀ (H : List (Term × Term)), (Term.mapPut k v H).length ≤ H.length + 1
  | [] => by simp [Term.mapPut]
  | e :: rest => by
    have := length_put k v rest
    simp only [Term.mapPut]
    split <;> simp <;> omega

theorem dist_of_keys : ∀ {H : List (Term × Term)}, Term.keysDistinct H = true → Dist H
  | [], _ => List.Pairwise.nil
  | e :: rest, h => by
    simp only [Term.keysDistinct, Bool.and_eq_true, List.all_eq_true, Bool.not_eq_eq_eq_not, Bool.not_true,
      Term.equalExact_eq_decide, decide_eq_false_iff_not] at h
    exact List.Pairwise.cons (fun b mb => h.1 b mb) (dist_of_keys h.2)

theorem keys_of_dist : ∀ {H : List (Term × Term)}, Dist H → Term.keysDistinct H = true
  | [], _ => rfl
  | e :: rest, h => by
    simp only [Dist, List.pairwise_cons] at h
    simp only [Term.keysDistinct, Bool.and_eq_true, List.all_eq_true, Bool.not_eq_eq_eq_not, Bool.not_true,
      Term.equalExact_eq_decide, decide_eq_false_iff_not]
    exact ⟨fun b mb => h.1 b mb, keys_of_dist h.2⟩

theorem dist_put {H : List (Term × Term)} (d : Dist H) (k v : Term) : Dist (Term.mapPut k v H) :=
  dist_of_keys (Term.keysDistinct_mapPut k v H (keys_of_dist d))

theorem t_admit_exact (a : Term) (ca : Term.Canonical a)
    (requires : «admit_exact:requires/1» a = .ok Term.true) :
    «admit_exact:ensures/1» a = .ok Term.true := by
  obtain ⟨es, H, l, rfl, lh, ll, d, g, b⟩ := st_shape a ca requires
  by_cases h : (H.length : Int) < l <;>
  simp [«admit_exact:ensures/1», «admit_ok?/2», Elixir.Hermetic.Listener.Admission.«admit/1», Term.getMapKeys_map,
    Term.getMapKeys_single, lh, ll, size_dist d, h, Erlang.erlang.«</2», Erlang.erlang.«=:=/2», Term.compareExact_self, Term.equalExact_eq_decide, Term.true, Term.false]
  all_goals omega

theorem t_admitted_bounded (a pid : Term) (ca : Term.Canonical a)
    (requires : «admitted_bounded:requires/2» a pid = .ok Term.true) :
    «admitted_bounded:ensures/2» a pid = .ok Term.true := by
  obtain ⟨es, H, l, rfl, lh, ll, d, g, b⟩ := st_shape a ca (by simpa [«admitted_bounded:requires/2»] using requires)
  by_cases h : (H.length : Int) < l
  · have d' := dist_put d pid (.atom "true")
    have len := length_put pid (.atom "true") H
    have S : St (Term.mapPut (.atom "handshaking") (.map (Term.mapPut pid (.atom "true") H)) es)
        (Term.mapPut pid (.atom "true") H) l := ⟨by simp, by simp [ll], d', g, by omega⟩
    have st := st_true S
    simp [«admitted_bounded:ensures/2», «admitted_ok?/2», «only_pid?/3», Elixir.Hermetic.Listener.Admission.«admitted/2»,
      Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, size_dist d, size_dist d', h, st, Erlang.erlang.«</2»,
      Erlang.erlang.«=:=/2», Erlang.erlang.«=</2», Erlang.erlang.«+/2», Erlang.maps.«put/3», upd _ lh, remove_eq,
      filter_put, Erlang.maps.«find/2», Term.true, Term.false]
    all_goals omega
  · simp [«admitted_bounded:ensures/2», «admitted_ok?/2», Elixir.Hermetic.Listener.Admission.«admitted/2»,
      Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, size_dist d, h, Erlang.erlang.«</2», Erlang.erlang.«>=/2»,
      Exception.classTerm, Exception.reason, Term.true, Term.false]
    all_goals omega

theorem t_settled_removes (a pid : Term) (ca : Term.Canonical a)
    (requires : «settled_removes:requires/2» a pid = .ok Term.true) :
    «settled_removes:ensures/2» a pid = .ok Term.true := by
  obtain ⟨es, H, l, rfl, lh, ll, d, g, b⟩ := st_shape a ca (by simpa [«settled_removes:requires/2»] using requires)
  have d' : Dist (H.filter fun e => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq)) := d.filter _
  have len := List.length_filter_le (fun e : Term × Term => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq)) H
  have S : St (Term.mapPut (.atom "handshaking")
      (.map (H.filter fun e => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq))) es)
      (H.filter fun e => !decide (Term.compareExact (Term.fuel pid e.1) pid e.1 = .eq)) l :=
    ⟨by simp, by simp [ll], d', g, by omega⟩
  have st := st_true S
  simp [«settled_removes:ensures/2», «settled_ok?/3», «only_pid?/3», Elixir.Hermetic.Listener.Admission.«settled/2»,
    Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, size_dist d, size_dist d', st, Erlang.erlang.«=:=/2»,
    Erlang.erlang.«=</2», upd _ lh, remove_eq, filter_put, filter_none, Erlang.erlang.«is_map_key/2»,
    Erlang.erlang.«not/1», Term.true, Term.false, List.filter_filter]
  all_goals omega

theorem length_put_some (k v : Term) : ∀ (H : List (Term × Term)), (Term.mapLookup H k).isSome = true →
    (Term.mapPut k v H).length = H.length
  | [], h => by simp [Term.mapLookup] at h
  | e :: rest, h => by
    by_cases c : Term.compareExact (Term.fuel k e.1) k e.1 = .eq
    · simp [Term.mapPut, c]
    · have h' : (Term.mapLookup rest k).isSome = true := by
        simpa [Term.mapLookup, List.find?, c] using h
      simp [Term.mapPut, c, length_put_some k v rest h']

theorem t_arriving_keeps (a pid id : Term) (ca : Term.Canonical a)
    (requires : «arriving_keeps:requires/3» a pid id = .ok Term.true) :
    «arriving_keeps:ensures/3» a pid id = .ok Term.true := by
  obtain ⟨es, H, l, rfl, lh, ll, d, g, b⟩ := st_shape a ca (by simpa [«arriving_keeps:requires/3»] using requires)
  cases hp : Term.mapLookup H pid with
  | none =>
    simp [«arriving_keeps:ensures/3», «arriving_ok?/4», Elixir.Hermetic.Listener.Admission.«arriving/3»,
      Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, hp, Erlang.maps.«find/2», Erlang.erlang.«=:=/2»,
      Term.compareExact_self, Term.equalExact_eq_decide, Term.true, Term.false]
  | some v =>
    by_cases ho : v = .atom "overtaken"
    · subst ho
      simp [«arriving_keeps:ensures/3», «arriving_ok?/4», Elixir.Hermetic.Listener.Admission.«arriving/3»,
        Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, hp, Erlang.maps.«find/2», Erlang.erlang.«=:=/2»,
        Term.compareExact_self, Term.equalExact_eq_decide, Term.true, Term.false]
    · have d' := dist_put d pid (.tuple #[.atom "arriving", id])
      have len := length_put_some pid (.tuple #[.atom "arriving", id]) H (by simp [hp])
      have S : St (Term.mapPut (.atom "handshaking") (.map (Term.mapPut pid (.tuple #[.atom "arriving", id]) H)) es)
          (Term.mapPut pid (.tuple #[.atom "arriving", id]) H) l := ⟨by simp, by simp [ll], d', g, by omega⟩
      have st := st_true S
      simp [«arriving_keeps:ensures/3», «arriving_ok?/4», «only_pid?/3», Elixir.Hermetic.Listener.Admission.«arriving/3»,
        Term.getMapKeys_map, Term.getMapKeys_single, lh, ll, hp, ho, st, size_dist d, size_dist d', len,
        Erlang.maps.«find/2», Erlang.erlang.«=:=/2», Erlang.maps.«put/3», upd _ lh, remove_eq, filter_put,
        Term.compareExact_self, Term.equalExact_eq_decide, Term.true, Term.false]

end Elixir.Hermetic.AdmissionLawsTest
