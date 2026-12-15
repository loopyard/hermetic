module

public import Lynx
public import Elixir.Hermetic.RunningLawsTest
public import RunningMapLemmas

/-! Lemmas for the laws in `running_laws_test.exs`. `W es h l hs rs` says a
map's entries `es` hold a well-formed state: highest `h`, limit `l`,
handlers the map of entries `hs` and refs the map of entries `rs`, each with
distinct keys, every handler entry `Fw` (its number runs in refs under it)
and every refs entry `Bw` (its handler runs that number). -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.RunningLawsTest
open Lynx

def tup (e : Term × Term) : Term := .tuple #[e.1, e.2]

def Fw (rs : List (Term × Term)) (h : Int) (e : Term × Term) : Prop :=
  ∃ r kept v, e.2 = .tuple #[.integer r, kept] ∧ 0 ≤ r ∧ r ≤ h ∧
    Term.mapLookup rs (.integer r) = some v ∧ KEq v e.1

def Bw (hs : List (Term × Term)) (e : Term × Term) : Prop :=
  ∃ r kept, e.1 = .integer r ∧ Term.mapLookup hs e.2 = some (.tuple #[.integer r, kept])

def W (es : List (Term × Term)) (h l : Int) (hs rs : List (Term × Term)) : Prop :=
  Term.mapLookup es (.atom "handlers") = some (.map hs) ∧
  Term.mapLookup es (.atom "refs") = some (.map rs) ∧
  Term.mapLookup es (.atom "highest") = some (.integer h) ∧
  Term.mapLookup es (.atom "limit") = some (.integer l) ∧
  Dist hs ∧ Dist rs ∧ (∀ e ∈ hs, Fw rs h e) ∧ (∀ e ∈ rs, Bw hs e) ∧
  -1 ≤ h ∧ 0 < l ∧ (hs.length : Int) ≤ l ∧ rs.length = hs.length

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

theorem to_list_map (ws : List (Term × Term)) :
    Erlang.maps.«to_list/1» (.map ws) = .ok (Term.list ((Term.mapEntries ws).map tup)) := rfl

theorem dist_of_canonical {ws : List (Term × Term)} (c : Term.Canonical (.map ws)) : Dist ws := by
  cases c with
  | map _ p _ _ => exact p.imp fun {a b} h e => by simp [KEq, e] at h

theorem canonical_lookup {es : List (Term × Term)} (c : Term.Canonical (.map es)) {k v : Term}
    (h : Term.mapLookup es k = some v) : Term.Canonical v := by
  obtain ⟨e, m, -, rfl⟩ := lookup_mem h
  cases c with
  | map _ _ _ cv => exact cv e.1 e.2 m

theorem keq_refl (a : Term) : KEq a a := Term.compareExact_self a

theorem runs_good (rs : List (Term × Term)) (h : Int) : ∀ (P : List (Term × Term)),
    «runs?/3» (Term.list (P.map tup)) (.map rs) (.integer h) = .ok (.atom "true") ↔ ∀ e ∈ P, Fw rs h e
  | [] => by simp [«runs?/3», Term.list]
  | e :: P => by
    have ih := runs_good rs h P
    rw [show Term.list ((e :: P).map tup) = .cons (tup e) (Term.list (P.map tup)) from rfl]
    rw [«runs?/3».eq_def]
    simp only [List.forall_mem_cons]
    constructor
    · intro hh
      obtain ⟨e1, e2⟩ := e
      simp only [tup] at hh
      split at hh
      next _ _ hd r kept rest heq =>
        simp only [Term.cons.injEq, Term.tuple.injEq, List.cons.injEq, Array.mk.injEq] at heq
        obtain ⟨⟨rfl, rfl, -⟩, rfl⟩ := heq
        obtain ⟨g, b⟩ := guard_body hh
        obtain ⟨i, g⟩ := andAlso_true g
        obtain ⟨k, rfl⟩ := int_of _ i
        obtain ⟨g1, g2⟩ := andAlso_true g
        simp [Term.true, Term.false] at g1 g2
        simp only [Erlang.maps.«find/2»] at b
        cases lk : Term.mapLookup rs (.integer k) with
        | none => simp [lk] at b
        | some v =>
          simp only [lk, bind, Except.bind] at b
          obtain ⟨kv, b⟩ := andAlso_true b
          simp [Erlang.erlang.«=:=/2», Term.true, Term.false] at kv
          exact ⟨⟨k, kept, v, rfl, g1, g2, lk, kv⟩, ih.mp b⟩
      next => simp [pure, Except.pure] at hh
    · rintro ⟨⟨r, kept, v, he, g0, g1, lk, kv⟩, hp⟩
      obtain ⟨e1, e2⟩ := e
      simp only at he; subst he
      simp only [KEq] at kv
      simp [tup, g0, g1, Erlang.maps.«find/2», lk, Erlang.erlang.«=:=/2», kv, Term.true, ih.mpr hp]

def Bw' (hs : List (Term × Term)) (e : Term × Term) : Prop :=
  ∃ found kept, Term.mapLookup hs e.2 = some (.tuple #[found, kept]) ∧ KEq found e.1

theorem back_good (hs : List (Term × Term)) : ∀ (P : List (Term × Term)),
    «back?/2» (Term.list (P.map tup)) (.map hs) = .ok (.atom "true") ↔ ∀ e ∈ P, Bw' hs e
  | [] => by simp [«back?/2», Term.list]
  | e :: P => by
    have ih := back_good hs P
    rw [show Term.list ((e :: P).map tup) = .cons (tup e) (Term.list (P.map tup)) from rfl]
    simp only [List.forall_mem_cons]
    obtain ⟨e1, e2⟩ := e
    simp only [«back?/2», tup, Erlang.maps.«find/2»]
    cases lk : Term.mapLookup hs e2 with
    | none => simp [Bw', lk]
    | some v =>
      simp only [bind, Except.bind]
      split
      · rename_i found kept heq
        simp only [Term.tuple.injEq, List.cons.injEq, Array.mk.injEq] at heq
        obtain ⟨-, rfl, -⟩ := heq
        by_cases kv : KEq found e1
        · simp only [KEq] at kv
          simp [Erlang.erlang.«=:=/2», kv, Term.true, ih, Bw', lk, KEq]
        · simp only [KEq] at kv
          simp [Erlang.erlang.«=:=/2», kv, Term.true, Term.false, Bw', lk]
      · rename_i nm
        simp only [Bw', lk, Option.some.injEq]
        constructor
        · intro hh; simp at hh
        · rintro ⟨⟨found, kept, rfl, -⟩, -⟩
          exact absurd rfl (nm found kept)

theorem wf_shape (c : Term) (cc : Term.Canonical c) (h : «wf?/1» c = .ok (.atom "true")) :
    ∃ es hi l hs rs, c = .map es ∧ W es hi l hs rs := by
  unfold «wf?/1» at h
  simp only at h
  split at h
  · rename_i hm hh l rm hk
    obtain ⟨es, rfl, -, hl⟩ := Term.getMapKeys_eq_cons hk
    simp only [List.zip, List.zipWith, List.mem_cons, List.not_mem_nil, forall_eq_or_imp] at hl
    obtain ⟨lh, lhi, ll, lr, -⟩ := hl
    obtain ⟨g, b⟩ := guard_body h
    obtain ⟨i1, g⟩ := andAlso_true g
    obtain ⟨hi, rfl⟩ := int_of _ i1
    obtain ⟨g1, g⟩ := andAlso_true g
    obtain ⟨i2, g⟩ := andAlso_true g
    obtain ⟨l, rfl⟩ := int_of _ i2
    obtain ⟨g2, g⟩ := andAlso_true g
    obtain ⟨im1, g⟩ := andAlso_true g
    obtain ⟨hs, rfl⟩ : ∃ hs, hm = .map hs := by
      cases hm <;> simp [Erlang.erlang.«is_map/1», Term.true, Term.false] at im1 ⊢
    obtain ⟨im2, g⟩ := andAlso_true g
    obtain ⟨rs, rfl⟩ : ∃ rs, rm = .map rs := by
      cases rm <;> simp [Erlang.erlang.«is_map/1», Term.true, Term.false] at im2 ⊢
    have dh := dist_of_canonical (canonical_lookup cc lh)
    have dr := dist_of_canonical (canonical_lookup cc lr)
    simp only [size_dist dh, size_dist dr, bind, Except.bind] at g
    obtain ⟨g3, g4⟩ := andAlso_true g
    simp [Term.true, Term.false] at g1 g2 g3 g4
    simp only [to_list_map, bind, Except.bind] at b
    obtain ⟨b1, b2⟩ := andAlso_true b
    have fw := (runs_good rs hi _).mp b1
    have bw := (back_good hs _).mp b2
    have fw' : ∀ e ∈ hs, Fw rs hi e := fun e m => fw e ((entries_perm dh).symm.subset m)
    refine ⟨es, hi, l, hs, rs, rfl, lh, lr, lhi, ll, dh, dr, fw', ?_, g1, g2, g3, by exact_mod_cast g4⟩
    intro e m
    obtain ⟨found, kept, lk, kf⟩ := bw e ((entries_perm dr).symm.subset m)
    obtain ⟨x, mx, -, xv⟩ := lookup_mem lk
    obtain ⟨r, kept', v, hx, -, -, -, -⟩ := fw' x mx
    rw [xv] at hx
    simp only [Term.tuple.injEq, List.cons.injEq, Array.mk.injEq] at hx
    obtain ⟨rfl, rfl, -⟩ := hx
    exact ⟨r, kept, keq_int (keq_symm kf), lk⟩
  · simp at h

theorem wf_true {es : List (Term × Term)} {hi l : Int} {hs rs : List (Term × Term)} (T : W es hi l hs rs) :
    «wf?/1» (.map es) = .ok Term.true := by
  obtain ⟨lh, lr, lhi, ll, dh, dr, fw, bw, g1, g2, g3, g4⟩ := T
  have b1 := (runs_good rs hi (Term.mapEntries hs)).mpr fun e m => fw e ((entries_perm dh).subset m)
  have b2 := (back_good hs (Term.mapEntries rs)).mpr fun e m => by
    obtain ⟨r, kept, he, lk⟩ := bw e ((entries_perm dr).subset m)
    exact ⟨_, kept, lk, by rw [he]; exact keq_refl _⟩
  have g4' : ((rs.length : Nat) : Int) = (hs.length : Int) := by exact_mod_cast g4
  simp [«wf?/1», Term.getMapKeys_map, lh, lr, lhi, ll, size_dist dh, size_dist dr, g1, g2, g3, g4', to_list_map,
    b1, b2, Term.true, Erlang.erlang.«is_map/1»]

theorem upd {es : List (Term × Term)} {k v : Term} (x : Term) (h : Term.mapLookup es k = some v) :
    Erlang.maps.«update/3» k x (.map es) = .ok (.map (Term.mapPut k x es)) :=
  Erlang.maps.update_of_getMapKeys (found := v) (by simp [Term.getMapKeys_single, h])

theorem t_full_exact (c : Term) (cc : Term.Canonical c)
    (requires : «full_exact:requires/1» c = .ok Term.true) :
    «full_exact:ensures/1» c = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, lh, lr, lhi, ll, dh, -⟩ := wf_shape c cc requires
  by_cases f : l ≤ (hs.length : Int) <;>
    simp [«full_exact:ensures/1», Elixir.Hermetic.Running.«full?/1», Term.getMapKeys_map, lh, ll,
      size_dist dh, f, Term.true, Term.false]

theorem t_seen_once (c ref : Term) (cc : Term.Canonical c)
    (requires : «seen_once:requires/2» c ref = .ok Term.true) :
    «seen_once:ensures/2» c ref = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, T⟩ := wf_shape c cc requires
  have T0 := T
  obtain ⟨lh, lr, lhi, ll, dh, dr, fw, bw, g1, g2, g3, g4⟩ := T0
  by_cases go : ∃ n : Int, ref = .integer n ∧ hi < n
  · obtain ⟨n, rfl, lt⟩ := go
    have T' : W (Term.mapPut (.atom "highest") (.integer n) es) n l hs rs := by
      refine ⟨by simp [lh], by simp [lr], by simp, by simp [ll], dh, dr, ?_, bw, by omega, g2, g3, g4⟩
      intro e m
      obtain ⟨r, kept, v, a, b, c, d, f⟩ := fw e m
      exact ⟨r, kept, v, a, b, by omega, d, f⟩
    have wt := wf_true T'
    obtain ⟨-, -, lhi', -⟩ := T'
    simp [«seen_once:ensures/2», Elixir.Hermetic.Running.«seen/2», «seen_ok?/3», Term.getMapKeys_map, lhi, lt,
      upd _ lhi, wt, lhi', Term.true, Erlang.erlang.«is_map/1»]
  · simp only [not_exists, not_and] at go
    cases ref
    case integer n =>
      have := go n rfl
      simp [«seen_once:ensures/2», Elixir.Hermetic.Running.«seen/2», «seen_ok?/3», Term.getMapKeys_map, lhi,
        this, Term.true, Term.false, Erlang.erlang.«not/1»]
    all_goals simp [«seen_once:ensures/2», Elixir.Hermetic.Running.«seen/2», «seen_ok?/3», Term.getMapKeys_map,
      lhi, Term.true, Term.false]

/-! ### `finish/2`, `expire/2` and `cancel/2` -/

def NotKey (k : Term) (e : Term × Term) : Bool := !Term.equalExact (Term.fuel k e.1) k e.1

theorem filter_one {k : Term} : ∀ {ws : List (Term × Term)} {e : Term × Term}, Dist ws → e ∈ ws →
    KEq k e.1 → (ws.filter (NotKey k)).length + 1 = ws.length
  | [], _, _, m, _ => by simp at m
  | r :: rest, e, d, m, kk => by
    simp only [Dist, List.pairwise_cons] at d
    by_cases kr : KEq k r.1
    · have all : ∀ x ∈ rest, NotKey k x = true := by
        intro x mx
        have : ¬ KEq k x.1 := fun kx => d.1 x mx (keq_trans (keq_symm kr) kx)
        simp only [KEq] at this
        simp [NotKey, this]
      simp [List.filter_cons, NotKey, kr, List.filter_eq_self.mpr all]
    · have m' : e ∈ rest := by
        rcases List.mem_cons.mp m with rfl | m'
        · exact absurd kk kr
        · exact m'
      have := filter_one d.2 m' kk
      simp only [List.filter_cons, NotKey, Term.equalExact_eq_decide, kr, decide_false, Bool.not_false,
        ite_true, List.length_cons]
      omega

theorem lookup_filter (ws : List (Term × Term)) (k q : Term) :
    Term.mapLookup (ws.filter (NotKey k)) q = if KEq q k then none else Term.mapLookup ws q := by
  have e : NotKey k = fun entry => !decide (Term.compareExact (Term.fuel k entry.1) k entry.1 = .eq) := by
    funext entry; simp [NotKey, Term.equalExact_eq_decide]
  rw [e]
  exact Term.mapLookup_filter ws k q

theorem filter_none (k : Term) (ws : List (Term × Term)) :
    Term.mapLookup (ws.filter (NotKey k)) k = none := by
  simp [lookup_filter, keq_refl]

theorem remove_eq (k : Term) (ws : List (Term × Term)) :
    Erlang.maps.«remove/2» k (.map ws) = .ok (.map (ws.filter (NotKey k))) := rfl

def after (es hs rs : List (Term × Term)) : List (Term × Term) :=
  Term.mapPut (.atom "refs") (.map rs) (Term.mapPut (.atom "handlers") (.map hs) es)

theorem finish_some {es : List (Term × Term)} {hi l : Int} {hs rs : List (Term × Term)}
    (T : W es hi l hs rs) {x v : Term} (lk : Term.mapLookup hs x = some v) :
    ∃ r kept, v = .tuple #[.integer r, kept] ∧
      W (after es (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r)))) hi l
        (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r))) ∧
      (hs.filter (NotKey x)).length + 1 = hs.length ∧
      (rs.filter (NotKey (.integer r))).length + 1 = rs.length := by
  obtain ⟨lh, lr, lhi, ll, dh, dr, fw, bw, g1, g2, g3, g4⟩ := T
  obtain ⟨e, me, kx, rfl⟩ := lookup_mem lk
  obtain ⟨r, kept, w, he, r0, r1, lw, kw⟩ := fw e me
  refine ⟨r, kept, he, ?_⟩
  obtain ⟨f, mf, kf, rfl⟩ := lookup_mem lw
  have lh1 := filter_one dh me kx
  have lr1 := filter_one dr mf kf
  refine ⟨⟨?_, ?_, ?_, ?_, dh.filter _, dr.filter _, ?_, ?_, g1, g2, by omega, by omega⟩, lh1, lr1⟩
  · simp [after]
  · simp [after]
  · simp [after, lhi]
  · simp [after, ll]
  · intro e' m'
    obtain ⟨m', ne⟩ := List.mem_filter.mp m'
    simp only [NotKey, Term.equalExact_eq_decide, Bool.not_eq_eq_eq_not, Bool.not_true,
      decide_eq_false_iff_not] at ne
    obtain ⟨r', kept', w', he', r0', r1', lw', kw'⟩ := fw e' m'
    refine ⟨r', kept', w', he', r0', r1', ?_, kw'⟩
    rw [lookup_filter]
    have : ¬ KEq (.integer r') (.integer r) := by
      intro kk
      have rr : r' = r := by simpa [KEq] using kk
      subst rr
      rw [lw] at lw'
      cases lw'
      have := eq_of_keq dh m' me (keq_trans (keq_symm kw') kw)
      subst this
      exact ne kx
    simp [this, lw']
  · intro f' m'
    obtain ⟨m', ne⟩ := List.mem_filter.mp m'
    simp only [NotKey, Term.equalExact_eq_decide, Bool.not_eq_eq_eq_not, Bool.not_true,
      decide_eq_false_iff_not] at ne
    obtain ⟨r', kept', hf, lf⟩ := bw f' m'
    refine ⟨r', kept', hf, ?_⟩
    rw [lookup_filter]
    have : ¬ KEq f'.2 x := by
      intro kk
      rw [Term.mapLookup_congr kk, lk, he] at lf
      simp only [Option.some.injEq, Term.tuple.injEq, List.cons.injEq, Array.mk.injEq, Term.integer.injEq] at lf
      obtain ⟨rfl, -⟩ := lf
      exact ne (by rw [hf]; exact keq_refl _)
    simp [this, lf]

theorem finish_eval_some {es : List (Term × Term)} {hs rs : List (Term × Term)}
    (lh : Term.mapLookup es (.atom "handlers") = some (.map hs))
    (lr : Term.mapLookup es (.atom "refs") = some (.map rs))
    {x : Term} {r : Int} {kept : Term} (lk : Term.mapLookup hs x = some (.tuple #[.integer r, kept])) :
    Elixir.Hermetic.Running.«finish/2» (.map es) x =
      .ok (.tuple #[.tuple #[.integer r, kept],
        .map (after es (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r))))]) := by
  have u1 := upd (.map (hs.filter (NotKey x))) lh
  have u2 : Erlang.maps.«update/3» (.atom "refs") (.map (rs.filter (NotKey (.integer r))))
      (.map (Term.mapPut (.atom "handlers") (.map (hs.filter (NotKey x))) es)) =
      .ok (.map (after es (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r))))) :=
    upd (v := .map rs) _ (by simp [lr])
  simp [Elixir.Hermetic.Running.«finish/2», Term.getMapKeys_map, lh, lr, Term.getMapKeys_single, lk, remove_eq,
    u1, u2, Erlang.erlang.«is_map/1»]

theorem finish_eval_none {es : List (Term × Term)} {hs rs : List (Term × Term)}
    (lh : Term.mapLookup es (.atom "handlers") = some (.map hs))
    (lr : Term.mapLookup es (.atom "refs") = some (.map rs))
    {x : Term} (lk : Term.mapLookup hs x = none) :
    Elixir.Hermetic.Running.«finish/2» (.map es) x = .ok (.tuple #[.atom "nil", .map es]) := by
  simp [Elixir.Hermetic.Running.«finish/2», Term.getMapKeys_map, lh, lr, Term.getMapKeys_single, lk]

theorem kept_ok (x : Term) (P : List (Term × Term)) : ∀ (L : List (Term × Term)),
    (∀ e ∈ L, KEq e.1 x ∨ Term.mapLookup P e.1 = some e.2) →
    «kept?/3» (Term.list (L.map tup)) (.map P) x = .ok (.atom "true")
  | [], _ => by simp [«kept?/3», Term.list]
  | e :: L, h => by
    have ih := kept_ok x P L (fun y my => h y (by simp [my]))
    rw [show Term.list ((e :: L).map tup) = .cons (tup e) (Term.list (L.map tup)) from rfl]
    rcases h e (by simp) with m | m
    · simp only [KEq] at m
      simp [«kept?/3», tup, Erlang.erlang.«=:=/2», m, Term.true, ih]
    · by_cases m' : KEq e.1 x
      · simp only [KEq] at m'
        simp [«kept?/3», tup, Erlang.erlang.«=:=/2», m', Term.true, ih]
      · simp only [KEq] at m'
        simp [«kept?/3», tup, Erlang.erlang.«=:=/2», m, m', Erlang.maps.«find/2», Term.true, Term.false, ih]

theorem finish_ok_some {es : List (Term × Term)} {hi l : Int} {hs rs : List (Term × Term)}
    (T : W es hi l hs rs) {x : Term} {r : Int} {kept : Term}
    (lk : Term.mapLookup hs x = some (.tuple #[.integer r, kept]))
    (T' : W (after es (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r)))) hi l
        (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r))))
    (n1 : (hs.filter (NotKey x)).length + 1 = hs.length)
    (n2 : (rs.filter (NotKey (.integer r))).length + 1 = rs.length) :
    «finish_ok?/3» (.map es) x (.tuple #[.tuple #[.integer r, kept],
        .map (after es (hs.filter (NotKey x)) (rs.filter (NotKey (.integer r))))]) = .ok Term.true := by
  obtain ⟨lh, lr, lhi, ll, dh, dr, -⟩ := T
  have wt := wf_true T'
  obtain ⟨lh', lr', lhi', ll', dh', dr', -⟩ := T'
  have fn := finish_eval_none lh' lr' (filter_none x hs)
  have ke := kept_ok x (hs.filter (NotKey x)) (Term.mapEntries hs) fun e m => by
    by_cases k : KEq e.1 x
    · exact Or.inl k
    · refine Or.inr ?_
      rw [lookup_filter]
      simp [k, lookup_of_mem dh ((entries_perm dh).subset m)]
  have i1 : ((hs.filter (NotKey x)).length : Int) = (hs.length : Int) - 1 := by omega
  have i2 : ((rs.filter (NotKey (.integer r))).length : Int) = (rs.length : Int) - 1 := by omega
  simp [«finish_ok?/3», Term.getMapKeys_map, lh, lr, lhi, ll, lh', lr', lhi', ll', Erlang.maps.«find/2», lk,
    wt, size_dist dh, size_dist dr, size_dist dh', size_dist dr', i1, i2, Erlang.erlang.«is_map_key/2»,
    filter_none, Erlang.erlang.«not/1», to_list_map, ke, fn, Term.true, Term.false]

theorem finish_good {es : List (Term × Term)} {hi l : Int} {hs rs : List (Term × Term)}
    (T : W es hi l hs rs) (x : Term) :
    ∃ R, Elixir.Hermetic.Running.«finish/2» (.map es) x = .ok R ∧ «finish_ok?/3» (.map es) x R = .ok Term.true := by
  have T0 := T
  obtain ⟨lh, lr, -⟩ := T0
  cases lk : Term.mapLookup hs x with
  | none =>
    refine ⟨_, finish_eval_none lh lr lk, ?_⟩
    simp [«finish_ok?/3», Term.getMapKeys_map, lh, Erlang.erlang.«is_map_key/2», lk, Erlang.erlang.«not/1»,
      Term.true, Term.false]
  | some v =>
    obtain ⟨r, kept, rfl, T', n1, n2⟩ := finish_some T lk
    exact ⟨_, finish_eval_some lh lr lk, finish_ok_some T lk T' n1 n2⟩

theorem t_finish_once (c h : Term) (cc : Term.Canonical c)
    (requires : «finish_once:requires/2» c h = .ok Term.true) :
    «finish_once:ensures/2» c h = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, T⟩ := wf_shape c cc requires
  obtain ⟨R, e1, e2⟩ := finish_good T h
  simp [«finish_once:ensures/2», e1, e2]

theorem t_expire_once (c h : Term) (cc : Term.Canonical c)
    (requires : «expire_once:requires/2» c h = .ok Term.true) :
    «expire_once:ensures/2» c h = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, T⟩ := wf_shape c cc requires
  obtain ⟨R, e1, e2⟩ := finish_good T h
  simp [«expire_once:ensures/2», Elixir.Hermetic.Running.«expire/2», e1, e2]

theorem t_cancel_once (c ref : Term) (cc : Term.Canonical c)
    (requires : «cancel_once:requires/2» c ref = .ok Term.true) :
    «cancel_once:ensures/2» c ref = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, T⟩ := wf_shape c cc requires
  have T0 := T
  obtain ⟨lh, lr, lhi, ll, dh, dr, fw, bw, -⟩ := T0
  cases lk : Term.mapLookup rs ref with
  | none =>
    simp [«cancel_once:ensures/2», Elixir.Hermetic.Running.«cancel/2», Term.getMapKeys_map, lr,
      Term.getMapKeys_single, lk, «cancel_ok?/3», Erlang.erlang.«is_map_key/2», Erlang.erlang.«not/1»,
      Term.true, Term.false]
  | some w =>
    obtain ⟨f, mf, kf, rfl⟩ := lookup_mem lk
    obtain ⟨r, kept, hf, lw⟩ := bw f mf
    rw [hf] at kf
    have := keq_int kf
    subst this
    obtain ⟨r', kept', he, T', n1, n2⟩ := finish_some T lw
    simp only [Term.tuple.injEq, List.cons.injEq, Array.mk.injEq, Term.integer.injEq] at he
    obtain ⟨rfl, rfl, -⟩ := he
    have fe := finish_eval_some lh lr lw
    have fo := finish_ok_some T lw T' n1 n2
    obtain ⟨lh', lr', -⟩ := T'
    have cn : Elixir.Hermetic.Running.«cancel/2»
        (.map (after es (hs.filter (NotKey f.2)) (rs.filter (NotKey (.integer r))))) (.integer r) =
        .ok (.tuple #[.atom "nil", .map (after es (hs.filter (NotKey f.2)) (rs.filter (NotKey (.integer r))))]) := by
      simp [Elixir.Hermetic.Running.«cancel/2», Term.getMapKeys_map, lr', Term.getMapKeys_single, filter_none]
    simp [«cancel_once:ensures/2», Elixir.Hermetic.Running.«cancel/2», Term.getMapKeys_map, lr,
      Term.getMapKeys_single, lk, fe, «cancel_ok?/3», Erlang.maps.«find/2», fo, cn, lr', filter_none, Term.true]

/-! ### `start/4` -/

theorem put_fresh {k v : Term} : ∀ (ws : List (Term × Term)), (∀ e ∈ ws, ¬ KEq k e.1) →
    Term.mapPut k v ws = ws ++ [(k, v)]
  | [], _ => rfl
  | r :: rest, h => by
    have hr := h r (by simp)
    simp only [KEq] at hr
    simp [Term.mapPut, hr, put_fresh rest (fun e m => h e (by simp [m]))]

theorem fresh_of_none {ws : List (Term × Term)} {k : Term} (h : Term.mapLookup ws k = none) :
    ∀ e ∈ ws, ¬ KEq k e.1 := by
  intro e m kk
  have i : (Term.mapLookup ws k).isSome := (Term.mapLookup_isSome ws k).mpr ⟨e, m, kk⟩
  rw [h] at i
  simp at i

theorem dist_snoc {ws : List (Term × Term)} {k v : Term} (d : Dist ws) (fr : ∀ e ∈ ws, ¬ KEq k e.1) :
    Dist (ws ++ [(k, v)]) := by
  simp only [Dist, List.pairwise_append]
  refine ⟨d, by simp, ?_⟩
  intro a ma b mb
  simp at mb; subst mb
  exact fun kk => fr a ma (keq_symm kk)

theorem ex_ft : Erlang.erlang.«=:=/2» (.atom "false") (.atom "true") = .ok (.atom "false") := by
  simp [Erlang.erlang.«=:=/2», Term.false]

theorem ex_tt : Erlang.erlang.«=:=/2» (.atom "true") (.atom "true") = .ok (.atom "true") := by
  simp [Erlang.erlang.«=:=/2», Term.true]

theorem t_start_bounded (c ref handler kept : Term) (cc : Term.Canonical c)
    (requires : «start_bounded:requires/4» c ref handler kept = .ok Term.true) :
    «start_bounded:ensures/4» c ref handler kept = .ok Term.true := by
  obtain ⟨es, hi, l, hs, rs, rfl, T⟩ := wf_shape c cc requires
  have T0 := T
  obtain ⟨lh, lr, lhi, ll, dh, dr, fw, bw, g1, g2, g3, g4⟩ := T0
  by_cases k : KEq ref (.integer hi)
  · have := keq_int k
    subst this
    by_cases go : 0 ≤ hi ∧ (hs.length : Int) < l ∧ Term.mapLookup rs (.integer hi) = none ∧
        Term.mapLookup hs handler = none
    · obtain ⟨h0, room, hr, hh⟩ := go
      have frh := fresh_of_none hh
      have frr := fresh_of_none hr
      have ph := put_fresh (v := .tuple #[.integer hi, kept]) hs frh
      have pr := put_fresh (v := handler) rs frr
      have dh2 := dist_snoc (v := .tuple #[.integer hi, kept]) dh frh
      have dr2 := dist_snoc (v := handler) dr frr
      have T2 : W (after es (hs ++ [(handler, .tuple #[.integer hi, kept])]) (rs ++ [(.integer hi, handler)]))
          hi l (hs ++ [(handler, .tuple #[.integer hi, kept])]) (rs ++ [(.integer hi, handler)]) := by
        refine ⟨by simp [after], by simp [after], by simp [after, lhi], by simp [after, ll], dh2, dr2, ?_, ?_,
          g1, g2, by simp; omega, by simp; omega⟩
        · intro e m
          simp only [List.mem_append, List.mem_singleton] at m
          rcases m with m | rfl
          · obtain ⟨r, kp, v, a, b, c, d, f⟩ := fw e m
            exact ⟨r, kp, v, a, b, c, by rw [Term.mapLookup_append, d]; rfl, f⟩
          · refine ⟨hi, kept, handler, rfl, h0, Int.le_refl _, ?_, keq_refl _⟩
            rw [Term.mapLookup_append, hr]
            simp [Term.mapLookup]
        · intro f m
          simp only [List.mem_append, List.mem_singleton] at m
          rcases m with m | rfl
          · obtain ⟨r, kp, a, b⟩ := bw f m
            exact ⟨r, kp, a, by rw [Term.mapLookup_append, b]; rfl⟩
          · refine ⟨hi, kept, rfl, ?_⟩
            rw [Term.mapLookup_append, hh]
            simp [Term.mapLookup]
      have u1 := upd (.map (hs ++ [(handler, .tuple #[.integer hi, kept])])) lh
      have u2 : Erlang.maps.«update/3» (.atom "refs") (.map (rs ++ [(.integer hi, handler)]))
          (.map (Term.mapPut (.atom "handlers") (.map (hs ++ [(handler, .tuple #[.integer hi, kept])])) es)) =
          .ok (.map (after es (hs ++ [(handler, .tuple #[.integer hi, kept])]) (rs ++ [(.integer hi, handler)]))) :=
        upd (v := .map rs) _ (by simp [lr])
      have lh2 : Term.mapLookup (after es (hs ++ [(handler, .tuple #[.integer hi, kept])]) (rs ++ [(.integer hi, handler)]))
          (.atom "handlers") = some (.map (hs ++ [(handler, .tuple #[.integer hi, kept])])) := by simp [after]
      have ll2 : Term.mapLookup (after es (hs ++ [(handler, .tuple #[.integer hi, kept])]) (rs ++ [(.integer hi, handler)]))
          (.atom "limit") = some (.integer l) := by simp [after, ll]
      have run : (Term.mapLookup (hs ++ [(handler, .tuple #[.integer hi, kept])]) handler).isSome := by
        rw [Term.mapLookup_append, hh]; simp [Term.mapLookup]
      have room' : (hs.length : Int) + 1 ≤ l := by omega
      have wt := wf_true T2
      simp [«start_bounded:ensures/4», «start_safe?/4», Elixir.Hermetic.Running.«start/4», Term.getMapKeys_map,
        lh, lr, lhi, ll, size_dist dh, room, Erlang.erlang.«is_map_key/2», hr, hh, Erlang.erlang.«not/1»,
        Erlang.erlang.«and/2», Erlang.maps.«put/3», ph, pr, u1, u2, lh2, ll2, size_dist dh2, room',
        Elixir.Hermetic.Running.«running?/2», run, h0, wt, Term.true, Term.false, Erlang.erlang.«is_map/1»]
    · by_cases h0 : 0 ≤ hi <;>
      by_cases room : (hs.length : Int) < l <;>
      cases hr : Term.mapLookup rs (.integer hi) <;>
      cases hh : Term.mapLookup hs handler <;>
      simp [h0, hr, hh, room] at go <;>
      simp [«start_bounded:ensures/4», «start_safe?/4», Elixir.Hermetic.Running.«start/4», Term.getMapKeys_map,
        lh, lr, lhi, ll, size_dist dh, room, h0, Erlang.erlang.«is_map_key/2», hr, hh, Erlang.erlang.«not/1»,
        Erlang.erlang.«and/2», Erlang.erlang.«=:=/2», Term.true, Term.false, Lynx.Exception.classTerm, Lynx.Exception.reason]
  · have ne : Erlang.erlang.«=:=/2» ref (.integer hi) = .ok (.atom "false") := by
      simp only [KEq] at k
      simp [Erlang.erlang.«=:=/2», k, Term.false]
    by_cases h0 : 0 ≤ hi <;>
    by_cases room : (hs.length : Int) < l <;>
    cases hr : Term.mapLookup rs (.integer hi) <;>
    cases hh : Term.mapLookup hs handler <;>
    simp [«start_bounded:ensures/4», «start_safe?/4», Elixir.Hermetic.Running.«start/4», Term.getMapKeys_map,
      lh, lr, lhi, ll, size_dist dh, room, h0, ne, Erlang.erlang.«is_map_key/2», hr, hh, Erlang.erlang.«not/1»,
      Erlang.erlang.«and/2», ex_ft, ex_tt, Term.true, Term.false, Lynx.Exception.classTerm, Lynx.Exception.reason]

end Elixir.Hermetic.RunningLawsTest
