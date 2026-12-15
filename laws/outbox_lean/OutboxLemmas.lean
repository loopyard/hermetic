module

public import Lynx
public import Elixir.Hermetic.OutboxLawsTest

/-! Lemmas for the laws in `outbox_laws_test.exs`. `WF es q w l` says a map's
entries `es` hold a well-formed outbox: queued `q`, written `w`, limit `l`,
integers with `0 ≤ w ≤ q` and `0 < l` (other keys allowed). -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.OutboxLawsTest
open Lynx

def WF (es : List (Term × Term)) (q w l : Int) : Prop :=
  Term.mapLookup es (.atom "queued") = some (.integer q) ∧
  Term.mapLookup es (.atom "written") = some (.integer w) ∧
  Term.mapLookup es (.atom "limit") = some (.integer l) ∧
  0 ≤ w ∧ w ≤ q ∧ 0 < l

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

theorem guard_body {c : Except Exception Term} {body : Unit → Except Exception Term}
    (h : Except.guard c body (fun _ => pure (Term.atom "false")) = .ok (.atom "true")) :
    c = .ok (.atom "true") ∧ body () = .ok (.atom "true") := by
  rcases c with e | v
  · cases e <;> simp [Except.tryWith] at h <;> simp_all [pure, Except.pure]
  · simp [Except.tryWith] at h
    split at h
    · exact ⟨rfl, h⟩
    · simp [pure, Except.pure] at h

theorem outbox_shape (o : Term) (h : «outbox?/1» o = .ok (.atom "true")) :
    ∃ es q w l, o = .map es ∧ WF es q w l := by
  unfold «outbox?/1» at h
  simp only at h
  split at h
  · rename_i l q w hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨ll, lq, lw, -⟩ := hl
    obtain ⟨g, -⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨q, rfl⟩ := int_of _ i1
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨w, rfl⟩ := int_of _ i2
    obtain ⟨i3, g⟩ := andAlso_true g
    obtain ⟨l, rfl⟩ := int_of _ i3
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨g2, g3⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3
    exact ⟨es, q, w, l, rfl, lq, lw, ll, g1, g2, g3⟩
  · simp at h

theorem outbox_true {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) :
    «outbox?/1» (.map es) = .ok Term.true := by
  obtain ⟨lq, lw, ll, g1, g2, g3⟩ := T
  simp [«outbox?/1», Term.getMapKeys_map, lq, lw, ll, g1, g2, g3, Term.true]

theorem pending_of {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) :
    Elixir.Hermetic.Outbox.«pending/1» (.map es) = .ok (.integer (q - w)) := by
  obtain ⟨lq, lw, ll, -⟩ := T
  simp [Elixir.Hermetic.Outbox.«pending/1», Term.getMapKeys_map, lq, lw]

theorem lim_of {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) :
    «lim/1» (.map es) = .ok (.integer l) := by
  obtain ⟨lq, lw, ll, -⟩ := T
  simp [«lim/1», Term.getMapKeys_map, ll]

theorem t_new_empty (limit : Term)
    (requires : «new_empty:requires/1» limit = .ok Term.true) :
    «new_empty:ensures/1» limit = .ok Term.true := by
  obtain ⟨i, g⟩ := andAlso_true requires
  obtain ⟨l, rfl⟩ := int_of _ i
  simp [Term.true, Term.false] at g
  have T : WF [(Term.atom "queued", Term.integer 0), (Term.atom "written", Term.integer 0),
      (Term.atom "limit", Term.integer l)] 0 0 l := by
    refine ⟨?_, ?_, ?_, Int.le_refl _, Int.le_refl _, g⟩ <;> simp [Term.mapLookup] <;> decide
  simp [«new_empty:ensures/1», Elixir.Hermetic.Outbox.«new/1», g, «new_ok?/2», outbox_true T,
    pending_of T, lim_of T, Term.true]

theorem t_over_exact (o : Term) (co : Term.Canonical o)
    (requires : «over_exact:requires/1» o = .ok Term.true) :
    «over_exact:ensures/1» o = .ok Term.true := by
  obtain ⟨es, q, w, l, rfl, T⟩ := outbox_shape o requires
  have T0 := T
  obtain ⟨lq, lw, ll, -⟩ := T0
  simp [«over_exact:ensures/1», Elixir.Hermetic.Outbox.«over?/1», Term.getMapKeys_map, ll, pending_of T,
    «over_ok?/2», lim_of T]

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem wf_queued {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) (b : Int) (hb : 0 ≤ b) :
    WF (Term.mapPut (.atom "queued") (.integer (q + b)) es) (q + b) w l := by
  obtain ⟨lq, lw, ll, g1, g2, g3⟩ := T
  refine ⟨?_, ?_, ?_, g1, by omega, g3⟩ <;> simp [lq, lw, ll] <;> decide

theorem wf_written {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) (b : Int) (hb : 0 ≤ b)
    (hb2 : b ≤ q - w) :
    WF (Term.mapPut (.atom "written") (.integer (w + b)) es) q (w + b) l := by
  obtain ⟨lq, lw, ll, g1, g2, g3⟩ := T
  refine ⟨?_, ?_, ?_, by omega, by omega, g3⟩ <;> simp [lq, lw, ll] <;> decide

theorem queued_eq {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) (b : Int) (hb : 0 ≤ b) :
    Elixir.Hermetic.Outbox.«queued/2» (.map es) (.integer b) =
      .ok (.map (Term.mapPut (.atom "queued") (.integer (q + b)) es)) := by
  obtain ⟨lq, lw, ll, -⟩ := T
  simp [Elixir.Hermetic.Outbox.«queued/2», Term.getMapKeys_single, lq, hb, upd _ lq]

theorem t_queued_grows (o bytes : Term) (co : Term.Canonical o)
    (requires : «queued_grows:requires/2» o bytes = .ok Term.true) :
    «queued_grows:ensures/2» o bytes = .ok Term.true := by
  obtain ⟨g, hb⟩ := andAlso_true requires
  obtain ⟨ho, i⟩ := andAlso_true g
  obtain ⟨b, rfl⟩ := int_of _ i
  simp [Term.true, Term.false] at hb
  obtain ⟨es, q, w, l, rfl, T⟩ := outbox_shape _ ho
  have T' := wf_queued T b hb
  simp [«queued_grows:ensures/2», queued_eq T b hb, «queued_ok?/3», outbox_true T', pending_of T,
    pending_of T', lim_of T, lim_of T', Term.true]
  omega

theorem t_written_exact (o bytes : Term) (co : Term.Canonical o)
    (requires : «written_exact:requires/2» o bytes = .ok Term.true) :
    «written_exact:ensures/2» o bytes = .ok Term.true := by
  obtain ⟨es, q, w, l, rfl, T⟩ := outbox_shape _ requires
  have T0 := T
  obtain ⟨lq, lw, ll, -⟩ := T0
  by_cases i : ∃ b : Int, bytes = .integer b
  · obtain ⟨b, rfl⟩ := i
    by_cases fit : 0 ≤ b ∧ b ≤ q - w
    · obtain ⟨h1, h2⟩ := fit
      have T' := wf_written T b h1 h2
      simp [«written_exact:ensures/2», «written_safe?/2», Elixir.Hermetic.Outbox.«written/2»,
        Term.getMapKeys_single, lw, h1, h2, Erlang.erlang.«map_get/2», lq,
        upd _ lw, «fits?/2», pending_of T, pending_of T', outbox_true T', lim_of T, lim_of T', Term.true]
      have e : q - (w + b) = q - w - b := by omega
      simp [e, Except.tryWith]
    · have hf : «fits?/2» (.map es) (.integer b) = .ok Term.false := by
        by_cases h1 : 0 ≤ b <;> simp [«fits?/2», h1, pending_of T, Term.true, Term.false] <;> omega
      simp [«written_exact:ensures/2», «written_safe?/2», Elixir.Hermetic.Outbox.«written/2»,
        Term.getMapKeys_single, lw, Erlang.erlang.«map_get/2», lq, hf, Except.tryWith]
      by_cases h1 : 0 ≤ b
      · have h2 : ¬ b ≤ q - w := fun h2 => fit ⟨h1, h2⟩
        simp [h1, h2, Lynx.Exception.classTerm, Lynx.Exception.reason, Term.true, Term.false,
          Erlang.erlang.«not/1»]
      · simp [h1, Lynx.Exception.classTerm, Lynx.Exception.reason, Term.true, Term.false,
          Erlang.erlang.«not/1»]
  · have hi : Erlang.erlang.«is_integer/1» bytes = .ok Term.false := by
      cases bytes <;> simp_all [Erlang.erlang.«is_integer/1», Term.false]
    have hf : «fits?/2» (.map es) bytes = .ok Term.false := by
      simp [«fits?/2», hi, Term.false]
    simp [«written_exact:ensures/2», «written_safe?/2», Elixir.Hermetic.Outbox.«written/2»,
      Term.getMapKeys_single, lw, hi, hf, Except.tryWith, Lynx.Exception.classTerm, Lynx.Exception.reason,
      Term.true, Term.false, Erlang.erlang.«not/1»]

theorem room_eq {es : List (Term × Term)} {q w l : Int} (T : WF es q w l) (b : Int) :
    Elixir.Hermetic.Outbox.«room?/2» (.map es) (.integer b) =
      .ok (if (q - w = 0 ∧ b ≤ 2 * l) ∨ q - w + b ≤ l then Term.true else Term.false) := by
  have T0 := T
  obtain ⟨lq, lw, ll, -⟩ := T0
  by_cases h0 : q - w = 0 <;> by_cases h2 : b ≤ 2 * l <;> by_cases h1 : q - w + b ≤ l <;>
    simp [Elixir.Hermetic.Outbox.«room?/2», Term.getMapKeys_single, ll, pending_of T, h0, h1, h2,
      Term.true, Term.false]

theorem t_room_bound (o bytes : Term) (co : Term.Canonical o)
    (requires : «room_bound:requires/2» o bytes = .ok Term.true) :
    «room_bound:ensures/2» o bytes = .ok Term.true := by
  obtain ⟨g, hb⟩ := andAlso_true requires
  obtain ⟨ho, i⟩ := andAlso_true g
  obtain ⟨b, rfl⟩ := int_of _ i
  simp [Term.true, Term.false] at hb
  obtain ⟨es, q, w, l, rfl, T⟩ := outbox_shape _ ho
  have T' := wf_queued T b hb
  have e1 : q + b - w = q - w + b := by omega
  obtain ⟨-, -, -, g1, g2, g3⟩ := id T
  by_cases h0 : q - w = 0
  · have e2 : q + b - w = b := by omega
    by_cases h2 : b ≤ 2 * l <;> by_cases h1 : b ≤ l <;>
      simp [«room_bound:ensures/2», room_eq T, h0, h1, h2, «room_ok?/3», queued_eq T b hb, pending_of T,
        pending_of T', lim_of T, e2, Term.true, Term.false, Erlang.erlang.«is_boolean/1»] <;> omega
  · by_cases h1 : q - w + b ≤ l <;>
      simp [«room_bound:ensures/2», room_eq T, h0, h1, «room_ok?/3», queued_eq T b hb, pending_of T,
        pending_of T', lim_of T, e1, Term.true, Term.false, Erlang.erlang.«is_boolean/1»]

theorem t_room_never_over (o bytes : Term) (co : Term.Canonical o)
    (requires : «room_never_over:requires/2» o bytes = .ok Term.true) :
    «room_never_over:ensures/2» o bytes = .ok Term.true := by
  simp only [«room_never_over:requires/2»] at requires
  obtain ⟨g, hr⟩ := andAlso_true requires
  obtain ⟨g, hb⟩ := andAlso_true g
  obtain ⟨ho, i⟩ := andAlso_true g
  obtain ⟨b, rfl⟩ := int_of _ i
  simp [Term.true, Term.false] at hb
  obtain ⟨es, q, w, l, rfl, T⟩ := outbox_shape _ ho
  have T' := wf_queued T b hb
  have T0 := T'
  obtain ⟨-, -, ll', -⟩ := T0
  have e1 : q + b - w = q - w + b := by omega
  obtain ⟨-, -, -, g1, g2, g3⟩ := id T
  have room : (q - w = 0 ∧ b ≤ 2 * l) ∨ q - w + b ≤ l := by
    by_cases h : (q - w = 0 ∧ b ≤ 2 * l) ∨ q - w + b ≤ l
    · exact h
    · simp [room_eq T, h, Term.true, Term.false] at hr
  have h1 : ¬ 2 * l < q - w + b := by omega
  simp [«room_never_over:ensures/2», queued_eq T b hb, Elixir.Hermetic.Outbox.«over?/1»,
    Term.getMapKeys_single, ll', pending_of T', e1, h1, Term.true, Term.false]

end Elixir.Hermetic.OutboxLawsTest
