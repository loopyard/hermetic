module

public import Lynx
public import Elixir.Hermetic.CanonicalLawsTest
public import Erlang.program

/-! Lemmas for the laws in the "canonical injective" group of
`canonical_laws_test.exs`.

`Enc t bs` says `Hermetic.Canonical` writes the bytes `bs` for `t`: a tag, a
32-bit size where there is one, then the contents, with a map's pairs in some
order of its entries. `enc_unique` shows that no two terms share an encoding,
nor is one encoding a prefix of another (prefix-freeness, by induction on
nesting); for maps it uses that a canonical map's entries are sorted, so a
permutation of them determines the map. `out_all` shows that for every
canonical term the requires admits, `iodata/1` returns iodata whose bytes are
an `Enc` of the term, given call depth three per level of nesting. -/

@[expose] public section
set_option linter.unusedSimpArgs false
namespace Elixir.Hermetic.CanonicalLawsTest
open Lynx Lynx.Term.Bitstring Lynx.Conversions

/-- The `w` bits of `n`, most significant first, as bytes. -/
def be (n w : Nat) : List UInt8 := (pack (integerBits (n : Int) w false)).data.toList

theorem be_length (n w : Nat) : (be n w).length = (w + 7) / 8 := by
  have := pack_size (integerBits (n : Int) w false)
  simp only [integerBits_length] at this
  simp only [be, Array.length_toList]
  exact this

theorem bytes_ext {a b : ByteArray} (h : a.data.toList = b.data.toList) : a = b := by
  cases a; cases b; simp_all

theorem be_inj {n m w : Nat} (hn : n < 2 ^ w) (hm : m < 2 ^ w) (e : be n w = be m w) : n = m := by
  have hp : pack (integerBits (n : Int) w false) = pack (integerBits (m : Int) w false) := bytes_ext e
  have t1 := pack_toBits (integerBits (n : Int) w false)
  have t2 := pack_toBits (integerBits (m : Int) w false)
  simp only [integerBits_length] at t1 t2
  rw [hp] at t1
  have hb : integerBits (n : Int) w false = integerBits (m : Int) w false := t1.symm.trans t2
  have d := congrArg (fun b => decodeInteger b false) hb
  simp only [decodeInteger_integerBits] at d
  rwa [Nat.mod_eq_of_lt hn, Nat.mod_eq_of_lt hm] at d

theorem split_be {n m w : Nat} {R R' : List UInt8} (hn : n < 2 ^ w) (hm : m < 2 ^ w)
    (e : be n w ++ R = be m w ++ R') : n = m ∧ R = R' := by
  obtain ⟨h1, h2⟩ := List.append_inj e (by simp [be_length])
  exact ⟨be_inj hn hm h1, h2⟩

def floatCode (f : Term.FiniteFloat) : Nat :=
  (if f.negative then 2 ^ 63 else 0) + f.exponent.val * 2 ^ 52 + f.fraction.val

theorem floatCode_lt (f : Term.FiniteFloat) : floatCode f < 2 ^ 64 := by
  have := f.exponent.isLt; have := f.fraction.isLt
  unfold floatCode; split <;> omega

theorem floatCode_inj {f g : Term.FiniteFloat} (e : floatCode f = floatCode g) : f = g := by
  obtain ⟨n1, e1, f1⟩ := f
  obtain ⟨n2, e2, f2⟩ := g
  have := e1.isLt; have := f1.isLt; have := e2.isLt; have := f2.isLt
  simp only [floatCode] at e
  have h1 : e1.val = e2.val := by cases n1 <;> cases n2 <;> simp at e <;> omega
  have h2 : f1.val = f2.val := by cases n1 <;> cases n2 <;> simp at e <;> omega
  have h3 : n1 = n2 := by cases n1 <;> cases n2 <;> simp at e <;> first | rfl | omega
  rw [Fin.ext h1, Fin.ext h2, h3]

/-! Decimal digits. -/

def decv (a : Nat) (l : List UInt8) : Nat := l.foldl (fun a d => 10 * a + (d.toNat - 48)) a

theorem digit_toNat (v : Nat) : (radixDigit (v % 10)).toNat = 48 + v % 10 := by
  have : v % 10 < 10 := Nat.mod_lt _ (by omega)
  simp [radixDigit, this]
  omega

theorem radix_dec : ∀ fuel v acc, v < fuel → decv 0 (radixBytes 10 fuel v acc) = decv v acc
  | 0, v, acc, h => absurd h (by omega)
  | fuel + 1, v, acc, h => by
    simp only [radixBytes]
    split
    · simp only [decv, List.foldl_cons, digit_toNat]
      congr 1; omega
    · rw [radix_dec fuel (v / 10) _ (by omega)]
      simp only [decv, List.foldl_cons, digit_toNat]
      congr 1; omega

theorem radix_digits : ∀ fuel v acc, ∀ d ∈ radixBytes 10 fuel v acc, d ∈ acc ∨ 48 ≤ d.toNat
  | 0, v, acc, d, h => Or.inl h
  | fuel + 1, v, acc, d, h => by
    simp only [radixBytes] at h
    have hd : 48 ≤ (radixDigit (v % 10)).toNat := by rw [digit_toNat]; omega
    split at h
    · rcases List.mem_cons.mp h with rfl | h
      · exact Or.inr hd
      · exact Or.inl h
    · rcases radix_digits fuel (v / 10) _ d h with h | h
      · rcases List.mem_cons.mp h with rfl | h
        · exact Or.inr hd
        · exact Or.inl h
      · exact Or.inr h

theorem decimal_inj {a b : Int} (e : signedRadix 10 a = signedRadix 10 b) : a = b := by
  have da := radix_dec (a.natAbs + 1) a.natAbs [] (by omega)
  have db := radix_dec (b.natAbs + 1) b.natAbs [] (by omega)
  have ga := radix_digits (a.natAbs + 1) a.natAbs []
  have gb := radix_digits (b.natAbs + 1) b.natAbs []
  simp only [decv, List.foldl_nil] at da db
  simp only [List.not_mem_nil, false_or] at ga gb
  unfold signedRadix at e
  simp only at e
  have abs_eq : ∀ {x y : Int}, x.natAbs = y.natAbs → (x < 0 ↔ y < 0) → x = y := by
    intro x y h s
    rcases Int.natAbs_eq x with hx | hx <;> rcases Int.natAbs_eq y with hy | hy <;> omega
  split at e <;> split at e
  · simp only [List.cons.injEq, true_and] at e
    apply abs_eq _ (by omega)
    rw [← da, ← db, e]
  · exfalso
    have := gb 45 (by rw [← e]; simp)
    simp at this
  · exfalso
    have := ga 45 (by rw [e]; simp)
    simp at this
  · apply abs_eq _ (by omega)
    rw [← da, ← db, e]


/-! Nesting. -/

theorem nesting_list_lt : ∀ (L : List Term), ∀ x ∈ L, Term.nesting x < Term.nesting (Term.list L)
  | [], x, h => by simp at h
  | y :: ys, x, h => by
    simp only [Term.list_cons, Term.nesting]
    rcases List.mem_cons.mp h with rfl | h
    · omega
    · have := nesting_list_lt ys x h; omega

theorem nestingList_le : ∀ (L : List Term), ∀ x ∈ L, Term.nesting x ≤ Term.nestingList L
  | [], x, h => by simp at h
  | y :: ys, x, h => by
    simp only [Term.nestingList]
    rcases List.mem_cons.mp h with rfl | h
    · omega
    · have := nestingList_le ys x h; omega

theorem nesting_tuple_lt (xs : Array Term) (x : Term) (h : x ∈ xs.toList) :
    Term.nesting x < Term.nesting (.tuple xs) := by
  have := nestingList_le _ x h
  simp only [Term.nesting]; omega

theorem nestingEntries_le : ∀ (es : List (Term × Term)), ∀ p ∈ es,
    Term.nesting p.1 ≤ Term.nestingEntries es ∧ Term.nesting p.2 ≤ Term.nestingEntries es
  | [], p, h => by simp at h
  | (k, v) :: es, p, h => by
    simp only [Term.nestingEntries]
    rcases List.mem_cons.mp h with rfl | h
    · simp only; omega
    · have := nestingEntries_le es p h; omega

theorem nesting_map_lt (es : List (Term × Term)) (p : Term × Term) (h : p ∈ es) :
    Term.nesting p.1 < Term.nesting (.map es) ∧ Term.nesting p.2 < Term.nesting (.map es) := by
  have := nestingEntries_le es p h
  simp only [Term.nesting]; omega

/-! What `Canonical.encode/1` writes, as a relation. -/

def KeyLt (a b : Term × Term) : Prop := Term.compareExact (Term.fuel a.1 b.1) a.1 b.1 = .lt

inductive Enc : Term → List UInt8 → Prop
  | atom (s : String) : s.toUTF8.size < 2 ^ 32 →
      Enc (.atom s) (97 :: be s.toUTF8.size 32 ++ s.toUTF8.data.toList)
  | integer (i : Int) : (signedRadix 10 i).length < 2 ^ 32 →
      Enc (.integer i) (105 :: be (signedRadix 10 i).length 32 ++ signedRadix 10 i)
  | float (f : Term.FiniteFloat) : Enc (.float f) (102 :: be (floatCode f) 64)
  | binary (b : ByteArray) (v : Valid b 0) : b.size < 2 ^ 32 →
      Enc (.bitstring b 0 v) (98 :: be b.size 32 ++ b.data.toList)
  | list (L : List Term) (cs : List (List UInt8)) : L.length < 2 ^ 32 → L.length = cs.length →
      (∀ p ∈ L.zip cs, Enc p.1 p.2) → Enc (Term.list L) (108 :: be L.length 32 ++ cs.flatten)
  | tuple (xs : Array Term) (cs : List (List UInt8)) : xs.size < 2 ^ 32 → xs.toList.length = cs.length →
      (∀ p ∈ xs.toList.zip cs, Enc p.1 p.2) → Enc (.tuple xs) (116 :: be xs.size 32 ++ cs.flatten)
  | map (es P : List (Term × Term)) (cs : List (List UInt8 × List UInt8)) : es.length < 2 ^ 32 →
      P.Perm es → es.Pairwise KeyLt → P.length = cs.length →
      (∀ p ∈ P.zip cs, Enc p.1.1 p.2.1) → (∀ p ∈ P.zip cs, Enc p.1.2 p.2.2) →
      Enc (.map es) (109 :: be es.length 32 ++ (cs.map fun c => c.1 ++ c.2).flatten)

def Unique (a : Term) : Prop :=
  ∀ xa b xb (r s : List UInt8), Enc a xa → Enc b xb → xa ++ r = xb ++ s → a = b ∧ r = s

theorem seq_unique : ∀ (L : List Term), (∀ x ∈ L, Unique x) →
    ∀ (cs : List (List UInt8)) (L' : List Term) (cs' : List (List UInt8)) (r s : List UInt8),
    L.length = cs.length → L'.length = cs'.length → L.length = L'.length →
    (∀ p ∈ L.zip cs, Enc p.1 p.2) → (∀ p ∈ L'.zip cs', Enc p.1 p.2) →
    cs.flatten ++ r = cs'.flatten ++ s → L = L' ∧ r = s
  | [], _, cs, L', cs', r, s, h1, h2, h3, _, _, e => by
    cases cs <;> cases L' <;> cases cs' <;> simp_all
  | x :: xs, ih, cs, L', cs', r, s, h1, h2, h3, e1, e2, e => by
    cases cs with
    | nil => simp at h1
    | cons c cs =>
    cases L' with
    | nil => simp at h3
    | cons x' xs' =>
    cases cs' with
    | nil => simp at h2
    | cons c' cs' =>
    simp only [List.flatten_cons, List.append_assoc] at e
    obtain ⟨rfl, e⟩ := ih x (by simp) c x' c' _ _ (e1 (x, c) (by simp)) (e2 (x', c') (by simp)) e
    obtain ⟨rfl, rfl⟩ := seq_unique xs (fun y hy => ih y (by simp [hy])) cs xs' cs' r s
      (by simpa using h1) (by simpa using h2) (by simpa using h3)
      (fun p hp => e1 p (by simp [hp])) (fun p hp => e2 p (by simp [hp])) e
    exact ⟨rfl, rfl⟩

theorem pairs_unique : ∀ (P : List (Term × Term)), (∀ p ∈ P, Unique p.1 ∧ Unique p.2) →
    ∀ (cs : List (List UInt8 × List UInt8)) (P' : List (Term × Term)) (cs' : List (List UInt8 × List UInt8))
      (r s : List UInt8),
    P.length = cs.length → P'.length = cs'.length → P.length = P'.length →
    (∀ p ∈ P.zip cs, Enc p.1.1 p.2.1) → (∀ p ∈ P.zip cs, Enc p.1.2 p.2.2) →
    (∀ p ∈ P'.zip cs', Enc p.1.1 p.2.1) → (∀ p ∈ P'.zip cs', Enc p.1.2 p.2.2) →
    (cs.map fun c => c.1 ++ c.2).flatten ++ r = (cs'.map fun c => c.1 ++ c.2).flatten ++ s → P = P' ∧ r = s
  | [], _, cs, P', cs', r, s, h1, h2, h3, _, _, _, _, e => by
    cases cs <;> cases P' <;> cases cs' <;> simp_all
  | x :: xs, ih, cs, P', cs', r, s, h1, h2, h3, k1, v1, k2, v2, e => by
    cases cs with
    | nil => simp at h1
    | cons c cs =>
    cases P' with
    | nil => simp at h3
    | cons x' xs' =>
    cases cs' with
    | nil => simp at h2
    | cons c' cs' =>
    simp only [List.map_cons, List.flatten_cons, List.append_assoc] at e
    have hx := ih x (by simp)
    obtain ⟨hk, e⟩ := hx.1 c.1 x'.1 c'.1 _ _ (k1 (x, c) (by simp)) (k2 (x', c') (by simp)) e
    obtain ⟨hv, e⟩ := hx.2 c.2 x'.2 c'.2 _ _ (v1 (x, c) (by simp)) (v2 (x', c') (by simp)) e
    obtain ⟨rfl, rfl⟩ := pairs_unique xs (fun y hy => ih y (by simp [hy])) cs xs' cs' r s
      (by simpa using h1) (by simpa using h2) (by simpa using h3)
      (fun p hp => k1 p (by simp [hp])) (fun p hp => v1 p (by simp [hp]))
      (fun p hp => k2 p (by simp [hp])) (fun p hp => v2 p (by simp [hp])) e
    refine ⟨?_, rfl⟩
    rw [show x = (x.1, x.2) from rfl, show x' = (x'.1, x'.2) from rfl, hk, hv]

theorem sorted_perm_eq : ∀ (l1 l2 : List (Term × Term)), l1.Pairwise KeyLt → l2.Pairwise KeyLt →
    l1.Perm l2 → l1 = l2
  | [], l2, _, _, p => List.Perm.nil_eq p
  | a :: t1, [], _, _, p => absurd p.length_eq (by simp)
  | a :: t1, b :: t2, s1, s2, p => by
    rw [List.pairwise_cons] at s1 s2
    by_cases hab : a = b
    · subst hab
      rw [sorted_perm_eq t1 t2 s1.2 s2.2 (List.Perm.cons_inv p)]
    · exfalso
      have ha : a ∈ t2 := by
        have := p.mem_iff.mp (List.mem_cons_self)
        rcases List.mem_cons.mp this with h | h
        · exact absurd h hab
        · exact h
      have hb : b ∈ t1 := by
        have := p.mem_iff.mpr (List.mem_cons_self)
        rcases List.mem_cons.mp this with h | h
        · exact absurd h.symm hab
        · exact h
      have r1 : KeyLt a b := s1.1 b hb
      have r2 : KeyLt b a := s2.1 a ha
      unfold KeyLt at r1 r2
      have := Term.compareExact_gt_iff_lt.mpr r2
      rw [this] at r1
      cases r1

theorem enc_unique : ∀ n a, Term.nesting a < n → Unique a
  | 0, a, h => absurd h (by omega)
  | n + 1, a, h => by
    intro xa b xb r s h1 h2 e
    cases h1 <;> cases h2 <;> simp only [List.cons_append, List.cons.injEq, List.append_assoc] at e <;>
      (try simp at e) <;> (try (obtain ⟨_, e⟩ := e))
    case atom.atom s1 b1 s2 b2 =>
      obtain ⟨hn, e⟩ := split_be b1 b2 e
      obtain ⟨h1, h2⟩ := List.append_inj e (by simpa using hn)
      exact ⟨by rw [String.toByteArray_inj.mp (bytes_ext h1)], h2⟩
    case integer.integer i1 b1 i2 b2 =>
      obtain ⟨hn, e⟩ := split_be b1 b2 e
      obtain ⟨h1, h2⟩ := List.append_inj e hn
      exact ⟨by rw [decimal_inj h1], h2⟩
    case float.float f1 f2 =>
      obtain ⟨h1, h2⟩ := List.append_inj e (by simp [be_length])
      exact ⟨by rw [floatCode_inj (be_inj (floatCode_lt _) (floatCode_lt _) h1)], h2⟩
    case binary.binary b1 v1 l1 b2 v2 l2 =>
      obtain ⟨hn, e⟩ := split_be l1 l2 e
      obtain ⟨h1, h2⟩ := List.append_inj e (by simp [hn])
      have := bytes_ext h1
      subst this
      exact ⟨rfl, h2⟩
    case list.list L1 cs1 l1 c1 e1 L2 cs2 l2 c2 e2 =>
      obtain ⟨hn, e⟩ := split_be l1 l2 e
      obtain ⟨rfl, rfl⟩ := seq_unique L1
        (fun x hx => enc_unique n x (by have := nesting_list_lt L1 x hx; omega))
        cs1 L2 cs2 r s c1 c2 hn e1 e2 e
      exact ⟨rfl, rfl⟩
    case tuple.tuple x1 cs1 l1 c1 e1 x2 cs2 l2 c2 e2 =>
      obtain ⟨hn, e⟩ := split_be l1 l2 e
      obtain ⟨h, rfl⟩ := seq_unique x1.toList
        (fun x hx => enc_unique n x (by have := nesting_tuple_lt x1 x hx; omega))
        cs1 x2.toList cs2 r s c1 c2 (by simpa using hn) e1 e2 e
      exact ⟨by rw [Array.toList_inj.mp h], rfl⟩
    case map.map es1 P1 cs1 l1 p1 s1 c1 k1 v1 es2 P2 cs2 l2 p2 s2 c2 k2 v2 =>
      obtain ⟨hn, e⟩ := split_be l1 l2 e
      obtain ⟨rfl, rfl⟩ := pairs_unique P1
        (fun p hp => by
          have := nesting_map_lt es1 p (p1.mem_iff.mp hp)
          exact ⟨enc_unique n p.1 (by omega), enc_unique n p.2 (by omega)⟩)
        cs1 P2 cs2 r s c1 c2 (by rw [p1.length_eq, p2.length_eq, hn]) k1 v1 k2 v2 e
      exact ⟨by rw [sorted_perm_eq es1 es2 s1 s2 (p1.symm.trans p2)], rfl⟩


abbrev D (k : Nat) : Lynx.Dispatcher := Lynx.Dispatcher.ofTable Erlang.program.fun_table k
theorem D_succ (k : Nat) : D (k + 1) = Lynx.Dispatcher.step Erlang.program.fun_table (some (D k)) false := rfl

theorem lt32 (n : Int) (h : Erlang.erlang.«</2» (.integer n) (.integer 4294967296) = .ok (.atom "true")) :
    n < 2 ^ 32 := by
  simp [Erlang.erlang.«</2»] at h
  have := Int.compare_eq_lt.mp h
  omega

theorem size_ok (n : Nat) (h : n < 2 ^ 32) :
    Elixir.Hermetic.Canonical.«size/1» (.integer (n : Int)) = .ok (.bitstring ⟨(be n 32).toArray⟩ 0 (valid_aligned _)) := by
  unfold Elixir.Hermetic.Canonical.«size/1»
  have h' : (n : Int) < 4294967296 := by omega
  simp only [Erlang.erlang.«</2», Lynx.Term.compare_integers, Int.compare_eq_lt.mpr h', Lynx.Except.guard_eq]
  simp [Lynx.Term.true, integerSegment, ofBits, be]
  done


def ioL (t : Term) : Option (List UInt8) := (iodataBytes t).map fun b => b.data.toList

@[simp] theorem ioL_nil : ioL .nil = some [] := rfl
@[simp] theorem ioL_bin (b : ByteArray) (v : Valid b 0) : ioL (.bitstring b 0 v) = some b.data.toList := by
  simp [ioL, iodataBytes]
theorem ioL_cons_int (n : Nat) (tl : Term) (h : n < 256) :
    ioL (.cons (.integer n) tl) = (ioL tl).map (UInt8.ofNat n :: ·) := by
  simp only [ioL, iodataBytes]
  have h1 : (0 : Int) ≤ n ∧ (n : Int) ≤ 255 := by omega
  simp only [h1, and_self, ↓reduceIte]
  cases iodataBytes tl <;> simp [ByteArray.data_append]
theorem ioL_cons (h tl : Term) (hh : ∀ n, h ≠ .integer n) :
    ioL (.cons h tl) = (do let a ← ioL h; let b ← ioL tl; pure (a ++ b)) := by
  have e : iodataBytes (.cons h tl) = (do let a ← iodataBytes h; let b ← iodataBytes tl; pure (a ++ b)) := by
    cases h <;> first | exact absurd rfl (hh _) | rfl
  simp only [ioL, e]
  cases iodataBytes h <;> cases iodataBytes tl <;> simp [ByteArray.data_append]

theorem ioL_list (ys : List Term) (bs : List (List UInt8)) (hl : ys.length = bs.length)
    (h : ∀ p ∈ ys.zip bs, ioL p.1 = some p.2 ∧ ∀ n, p.1 ≠ .integer n) :
    ioL (Term.list ys) = some bs.flatten := by
  induction ys generalizing bs with
  | nil => cases bs <;> simp_all
  | cons y ys ih =>
    cases bs with
    | nil => simp at hl
    | cons b bs =>
      have hy := h (y, b) (by simp)
      rw [Term.list_cons, ioL_cons _ _ hy.2, hy.1,
        ih bs (by simpa using hl) (fun p hp => h p (by simp [hp]))]
      simp

def IoOk (io : Term) (bs : List UInt8) : Prop := ioL io = some bs ∧ ∃ h tl, io = .cons h tl

def Out (k : Nat) (t : Term) : Prop :=
  ∃ io bs, Elixir.Hermetic.Canonical.«iodata/1» (D k) t = .ok io ∧ IoOk io bs ∧ Enc t bs

theorem tagged_ok (tag : Nat) (ht : tag < 256) (b : ByteArray) (v : Valid b 0) (h : b.size < 2 ^ 32) :
    ∃ io, Elixir.Hermetic.Canonical.«tagged/2» (.integer tag) (.bitstring b 0 v) = .ok io ∧
      IoOk io (UInt8.ofNat tag :: be b.size 32 ++ b.data.toList) := by
  refine ⟨Term.list [.integer tag, .bitstring ⟨(be b.size 32).toArray⟩ 0 (valid_aligned _), .bitstring b 0 v], ?_, ?_⟩
  · simp only [Elixir.Hermetic.Canonical.«tagged/2», Erlang.erlang.«byte_size/1», bind, Except.bind]
    rw [size_ok _ h]
    rfl
  · refine ⟨?_, _, _, rfl⟩
    show ioL (.cons (.integer tag) (.cons (.bitstring _ 0 _) (.cons (.bitstring b 0 v) .nil))) = _
    rw [ioL_cons_int _ _ ht, ioL_cons _ _ (by simp), ioL_cons _ _ (by simp)]
    simp


theorem out_atom (k : Nat) (s : String) (h : s.toUTF8.size < 2 ^ 32) : Out k (.atom s) := by
  obtain ⟨io, e, ok⟩ := tagged_ok 97 (by omega) s.toUTF8 (valid_aligned _) h
  refine ⟨io, _, ?_, ok, Enc.atom s h⟩
  simpa [Elixir.Hermetic.Canonical.«iodata/1», Erlang.erlang.«atom_to_binary/1»,
    Erlang.erlang.«atom_to_binary/2»] using e

theorem out_integer (k : Nat) (i : Int) (h : (signedRadix 10 i).length < 2 ^ 32) : Out k (.integer i) := by
  have hs : (⟨(signedRadix 10 i).toArray⟩ : ByteArray).size = (signedRadix 10 i).length := by
    simp [ByteArray.size]
  obtain ⟨io, e, ok⟩ := tagged_ok 105 (by omega) ⟨(signedRadix 10 i).toArray⟩ (valid_aligned _) (by rw [hs]; exact h)
  rw [hs] at ok
  refine ⟨io, _, ?_, ?_, Enc.integer i h⟩
  · simpa [Elixir.Hermetic.Canonical.«iodata/1», Erlang.erlang.«integer_to_binary/1»] using e
  · simpa using ok

theorem float_seg (f : Term.FiniteFloat) :
    floatSegment (.float f) 64 false = .ok (.bitstring ⟨(be (floatCode f) 64).toArray⟩ 0 (valid_aligned _)) := by
  simp only [floatSegment]
  simp [integerSegment, ofBits, be, floatCode]

theorem out_float (k : Nat) (f : Term.FiniteFloat) : Out k (.float f) := by
  refine ⟨Term.list [.integer 102, .bitstring ⟨(be (floatCode f) 64).toArray⟩ 0 (valid_aligned _)], _, ?_, ⟨?_, _, _, rfl⟩,
    Enc.float f⟩
  · simp [Elixir.Hermetic.Canonical.«iodata/1», float_seg]
  · show ioL (.cons (.integer ((102 : Nat) : Int)) (.cons (.bitstring _ 0 _) .nil)) = _
    rw [ioL_cons_int _ _ (by omega), ioL_cons _ _ (by simp)]
    simp

theorem out_binary (k : Nat) (b : ByteArray) (v : Valid b 0) (h : b.size < 2 ^ 32) : Out k (.bitstring b 0 v) := by
  obtain ⟨io, e, ok⟩ := tagged_ok 98 (by omega) b v h
  refine ⟨io, _, ?_, ok, Enc.binary b v h⟩
  simpa [Elixir.Hermetic.Canonical.«iodata/1»] using e


theorem lists_map (k : Nat) (f : Term) (hf : Erlang.erlang.«is_function/2» f (.integer 1) = .ok (.atom "true"))
    (Q : Term → Term → Prop) : ∀ (L : List Term), (∀ x ∈ L, ∃ y, Dispatcher.pure (D k) f #[x] = .ok y ∧ Q x y) →
    ∃ ys, Elixir.Enum.«-map/2-lists^map/1-/2» (D k) (Term.list L) f = .ok (Term.list ys) ∧
      ys.length = L.length ∧ ∀ p ∈ L.zip ys, Q p.1 p.2
  | [], _ => ⟨[], by simp [Elixir.Enum.«-map/2-lists^map/1-/2», hf], rfl, by simp⟩
  | x :: xs, h => by
    obtain ⟨y, hy, qy⟩ := h x (by simp)
    obtain ⟨ys, e, hl, hq⟩ := lists_map k f hf Q xs (fun z hz => h z (by simp [hz]))
    refine ⟨y :: ys, ?_, by simp [hl], ?_⟩
    · rw [Term.list_cons, Elixir.Enum.«-map/2-lists^map/1-/2»]
      simp [hy, e]
    · intro p hp
      simp only [List.zip_cons_cons, List.mem_cons] at hp
      rcases hp with rfl | hp
      · exact qy
      · exact hq p hp

theorem enum_map_list (k : Nat) (f : Term) (hf : Erlang.erlang.«is_function/2» f (.integer 1) = .ok (.atom "true"))
    (Q : Term → Term → Prop) (L : List Term) (h : ∀ x ∈ L, ∃ y, Dispatcher.pure (D k) f #[x] = .ok y ∧ Q x y) :
    ∃ ys, Elixir.Enum.«map/2» (D k) (Term.list L) f = .ok (Term.list ys) ∧
      ys.length = L.length ∧ ∀ p ∈ L.zip ys, Q p.1 p.2 := by
  obtain ⟨ys, e, hl, hq⟩ := lists_map k f hf Q L h
  refine ⟨ys, ?_, hl, hq⟩
  have il : Erlang.erlang.«is_list/1» (Term.list L) = .ok (.atom "true") := by cases L <;> rfl
  simp only [Elixir.Enum.«map/2», il, Lynx.Except.guard_eq]
  simpa using e

def EncOut (x y : Term) : Prop := ∃ bs, IoOk y bs ∧ Enc x bs

theorem collect : ∀ (L ys : List Term), ys.length = L.length → (∀ p ∈ L.zip ys, EncOut p.1 p.2) →
    ∃ cs : List (List UInt8), L.length = cs.length ∧ ioL (Term.list ys) = some cs.flatten ∧
      ∀ p ∈ L.zip cs, Enc p.1 p.2
  | [], [], _, _ => ⟨[], rfl, rfl, by simp⟩
  | [], _ :: _, hl, _ => by simp at hl
  | _ :: _, [], hl, _ => by simp at hl
  | x :: xs, y :: ys, hl, h => by
    obtain ⟨bs, ⟨hb, h1, t1, rfl⟩, hx⟩ := h (x, y) (by simp)
    obtain ⟨cs, hl', hio, hq⟩ := collect xs ys (by simpa using hl) (fun p hp => h p (by simp [hp]))
    refine ⟨bs :: cs, by simp [hl'], ?_, ?_⟩
    · rw [Term.list_cons, ioL_cons _ _ (by simp), hb, hio]
      simp
    · intro p hp
      simp only [List.zip_cons_cons, List.mem_cons] at hp
      rcases hp with rfl | hp
      · exact hx
      · exact hq p hp

theorem iodata_fun (k : Nat) (x : Term) :
    Dispatcher.pure (D (k + 1)) (.function false "Elixir.Hermetic.Canonical" "iodata" 1 #[]) #[x] =
      Elixir.Hermetic.Canonical.«iodata/1» (D k) x :=
  Erlang.program.«Elixir.Hermetic.Canonical:iodata/1».pure k x

theorem out_list (k : Nat) (L : List Term) (hl : L.length < 2 ^ 32) (h : ∀ x ∈ L, Out k x) :
    Out (k + 1) (Term.list L) := by
  obtain ⟨ys, e, yl, hq⟩ := enum_map_list (k + 1) (.function false "Elixir.Hermetic.Canonical" "iodata" 1 #[])
    rfl EncOut L (fun x hx => by
      obtain ⟨io, bs, e, ok, enc⟩ := h x hx
      exact ⟨io, by rw [iodata_fun, e], bs, ok, enc⟩)
  obtain ⟨cs, cl, hio, hc⟩ := collect L ys yl hq
  refine ⟨.cons (.integer 108) (.cons (.bitstring ⟨(be L.length 32).toArray⟩ 0 (valid_aligned _)) (Term.list ys)),
    _, ?_, ⟨?_, _, _, rfl⟩, Enc.list L cs hl cl hc⟩
  · have il : Erlang.erlang.«is_list/1» (Term.list L) = .ok (.atom "true") := by cases L <;> rfl
    have sz := size_ok L.length hl
    cases L with
    | nil =>
      simp [Elixir.Hermetic.Canonical.«iodata/1», Erlang.erlang.«length/1», e]
      simp at sz
      simp [sz]
    | cons x xs =>
      have ln := Erlang.erlang.«length/1_list» (x :: xs)
      simp [Elixir.Hermetic.Canonical.«iodata/1», ln, e]
      simp at sz
      simp [sz]
  · show ioL (.cons (.integer ((108 : Nat) : Int)) _) = _
    rw [ioL_cons_int _ _ (by omega), ioL_cons _ _ (by simp), hio]
    simp

theorem out_tuple (k : Nat) (xs : Array Term) (hl : xs.size < 2 ^ 32) (h : ∀ x ∈ xs.toList, Out k x) :
    Out (k + 1) (.tuple xs) := by
  obtain ⟨ys, e, yl, hq⟩ := enum_map_list (k + 1) (.function false "Elixir.Hermetic.Canonical" "iodata" 1 #[])
    rfl EncOut xs.toList (fun x hx => by
      obtain ⟨io, bs, e, ok, enc⟩ := h x hx
      exact ⟨io, by rw [iodata_fun, e], bs, ok, enc⟩)
  obtain ⟨cs, cl, hio, hc⟩ := collect xs.toList ys yl hq
  refine ⟨.cons (.integer 116) (.cons (.bitstring ⟨(be xs.size 32).toArray⟩ 0 (valid_aligned _)) (Term.list ys)),
    _, ?_, ⟨?_, _, _, rfl⟩, Enc.tuple xs cs hl cl hc⟩
  · have sz := size_ok xs.size hl
    simp [Elixir.Hermetic.Canonical.«iodata/1», Erlang.erlang.«tuple_size/1», Erlang.erlang.«tuple_to_list/1», sz, e]
  · show ioL (.cons (.integer ((116 : Nat) : Int)) _) = _
    rw [ioL_cons_int _ _ (by omega), ioL_cons _ _ (by simp), hio]
    simp

def NoStruct (es : List (Term × Term)) : Prop :=
  ∀ s, Term.mapLookup es (.atom "__struct__") = some s → ∀ a, s ≠ .atom a

theorem keys_head (key : Term) (rest : List Term) (es : List (Term × Term)) :
    Lynx.Term.getMapKeys (key :: rest) (.map es) = [] ∨
      ∃ v tl, Lynx.Term.mapLookup es key = some v ∧ Lynx.Term.getMapKeys (key :: rest) (.map es) = v :: tl := by
  simp only [Lynx.Term.getMapKeys, List.mapM_cons, Lynx.Term.mapLookup]
  cases (es.find? fun entry => Term.equalExact (Term.fuel key entry.1) key entry.1) <;> simp
  generalize (List.mapM (m := Option) _ rest) = m
  cases m <;> simp

theorem enum_map_map (k : Nat) (f : Term) (es : List (Term × Term)) (ns : NoStruct es) :
    Elixir.Enum.«map/2» (D k) (.map es) f = (do
      let r ← Erlang.maps.«fold/3» (D k) (.function false "Elixir.Enum" "-map/2-anonymous-3-" 3
        #[.function false "Elixir.Enum" "-map/2-fun-0-" 2 #[f]]) .nil (.map es)
      Erlang.lists.«reverse/1» r) := by
  have r1 : ∀ a b c, Lynx.Term.getMapKeys [.atom "__struct__", .atom "first", .atom "last", .atom "step"] (.map es) ≠
      [.atom "Elixir.Range", a, b, c] := by
    intro a b c h
    rcases keys_head (.atom "__struct__") [.atom "first", .atom "last", .atom "step"] es with h' | ⟨v, tl, hv, h'⟩
    · rw [h'] at h; cases h
    · rw [h'] at h
      simp only [List.cons.injEq] at h
      exact ns v hv _ h.1
  simp only [Elixir.Enum.«map/2»]
  simp [Erlang.erlang.«is_list/1»]
  split
  · rename_i v h
    rcases keys_head (.atom "__struct__") [] es with h' | ⟨v', tl, hv, h'⟩
    · rw [h'] at h; cases h
    · rw [h'] at h
      simp at h
      obtain ⟨rfl, rfl⟩ := h
      have := ns v' hv
      cases v' <;> simp_all [Erlang.erlang.«is_atom/1»]
  · rfl

theorem fold_list (k : Nat) (fn : Term) (G : Term × Term → Term) :
    ∀ (E : List (Term × Term)) (A : List Term),
    (∀ p ∈ E, ∀ acc, Dispatcher.pure (D k) fn #[p.1, p.2, acc] = .ok (.cons (G p) acc)) →
    E.foldlM (fun acc entry => (Dispatch.dispatch (D k) fn #[entry.1, entry.2, acc] : Except Exception Term))
      (Term.list A) = .ok (Term.list ((E.map G).reverse ++ A))
  | [], A, _ => by simp
  | p :: E, A, h => by
    simp only [List.foldlM_cons]
    have : (Dispatch.dispatch (D k) fn #[p.1, p.2, Term.list A] : Except Exception Term) = .ok (.cons (G p) (Term.list A)) :=
      h p (by simp) _
    rw [this]
    have := fold_list k fn G E (G p :: A) (fun q hq => h q (by simp [hq]))
    simpa using this

theorem map_step (k : Nat) (kk vv acc : Term) :
    Dispatcher.pure (D (k + 3)) (.function false "Elixir.Enum" "-map/2-anonymous-3-" 3
        #[.function false "Elixir.Enum" "-map/2-fun-0-" 2
          #[.function false "Elixir.Hermetic.Canonical" "-iodata/1-fun-0-" 1 #[]]]) #[kk, vv, acc] =
      (do let a ← Elixir.Hermetic.Canonical.«encode/1» (D k) kk
          let b ← Elixir.Hermetic.Canonical.«iodata/1» (D k) vv
          pure (.cons (.tuple #[a, b]) acc)) := by
  rw [Erlang.program.«Elixir.Enum:-map/2-anonymous-3-/3».pure]
  simp only [Elixir.Enum.«-map/2-anonymous-3-/4»]
  rw [Erlang.program.«Elixir.Enum:-map/2-fun-0-/2».pure]
  simp only [Elixir.Enum.«-map/2-fun-0-/3»]
  rw [Erlang.program.«Elixir.Hermetic.Canonical:-iodata/1-fun-0-/1».pure]
  simp only [Elixir.Hermetic.Canonical.«-iodata/1-fun-0-/1»]
  cases Elixir.Hermetic.Canonical.«encode/1» (D k) kk <;> cases Elixir.Hermetic.Canonical.«iodata/1» (D k) vv <;> rfl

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

theorem lt_true (a b : Int) (h : Erlang.erlang.«</2» (.integer a) (.integer b) = .ok (.atom "true")) : a < b := by
  simp [Erlang.erlang.«</2»] at h
  exact Int.compare_eq_lt.mp h

theorem enc_list_req (room : Term) : ∀ (t : Term) (n : Int), 0 ≤ n →
    «encodable_list?/3» t (.integer n) room = .ok (.atom "true") →
    ∃ L, t = Term.list L ∧ n + L.length < 2 ^ 32 ∧ ∀ x ∈ L, «encodable?/2» x room = .ok (.atom "true")
  | .nil, n, _, h => by
    simp only [«encodable_list?/3»] at h
    have := lt_true _ _ h
    exact ⟨[], rfl, by simp; omega, by simp⟩
  | .cons x xs, n, hn, h => by
    simp only [«encodable_list?/3»] at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    simp [Erlang.erlang.«+/2»] at h2
    obtain ⟨L, rfl, hl, hL⟩ := enc_list_req room xs (n + 1) (by omega) h2
    refine ⟨x :: L, rfl, by simp; omega, ?_⟩
    intro y hy
    rcases List.mem_cons.mp hy with rfl | hy
    · exact h1
    · exact hL y hy
  | .integer _, _, _, h | .float _, _, _, h | .atom _, _, _, h | .reference _, _, _, h
  | .function _ _ _ _ _, _, _, h | .pid _, _, _, h | .tuple _, _, _, h | .map _, _, _, h
  | .bitstring _ _ _, _, _, h => by simp [«encodable_list?/3»] at h

theorem enc_pairs_req (room : Term) : ∀ (E : List (Term × Term)) (n : Int), 0 ≤ n →
    «encodable_pairs?/3» (Term.list (E.map fun e => .tuple #[e.1, e.2])) (.integer n) room = .ok (.atom "true") →
    n + E.length < 2 ^ 32 ∧ ∀ p ∈ E, «encodable?/2» p.1 room = .ok (.atom "true") ∧
      «encodable?/2» p.2 room = .ok (.atom "true")
  | [], n, _, h => by
    simp only [List.map_nil, Term.list_nil, «encodable_pairs?/3»] at h
    have := lt_true _ _ h
    exact ⟨by simp; omega, by simp⟩
  | p :: E, n, hn, h => by
    simp only [List.map_cons, Term.list_cons, «encodable_pairs?/3»] at h
    obtain ⟨h1, h2⟩ := andAlso_true h
    obtain ⟨hk, hv⟩ := andAlso_true h1
    simp [Erlang.erlang.«+/2»] at h2
    obtain ⟨hl, hE⟩ := enc_pairs_req room E (n + 1) (by omega) h2
    refine ⟨by simp; omega, ?_⟩
    intro q hq
    rcases List.mem_cons.mp hq with rfl | hq
    · exact ⟨hk, hv⟩
    · exact hE q hq

theorem canon_list : ∀ (L : List Term), Term.Canonical (Term.list L) → ∀ x ∈ L, Term.Canonical x
  | [], _, x, h => by simp at h
  | y :: ys, c, x, h => by
    cases c with
    | cons _ _ cy cys =>
      rcases List.mem_cons.mp h with rfl | h
      · exact cy
      · exact canon_list ys cys x h

theorem keylt_irrefl (p : Term × Term) : ¬ KeyLt p p := by
  unfold KeyLt; rw [Term.compareExact_self]; simp

theorem pairwise_either {R : α → α → Prop} : ∀ {l : List α}, l.Pairwise R → ∀ {a b}, a ∈ l → b ∈ l → a ≠ b →
    R a b ∨ R b a
  | [], _, _, _, ha, _, _ => by simp at ha
  | x :: xs, h, a, b, ha, hb, hne => by
    rw [List.pairwise_cons] at h
    rcases List.mem_cons.mp ha with rfl | ha' <;> rcases List.mem_cons.mp hb with rfl | hb'
    · exact absurd rfl hne
    · exact Or.inl (h.1 b hb')
    · exact Or.inr (h.1 a ha')
    · exact pairwise_either h.2 ha' hb' hne

theorem find_sorted : ∀ (es : List (Term × Term)), es.Pairwise KeyLt → ∀ p ∈ es,
    es.find? (fun e => Term.equalExact (Term.fuel p.1 e.1) p.1 e.1) = some p
  | [], _, p, h => by simp at h
  | q :: es, hs, p, hp => by
    rw [List.pairwise_cons] at hs
    rcases List.mem_cons.mp hp with rfl | hp
    · simp [Term.equalExact_eq_decide, Term.compareExact_self]
    · have lt := hs.1 p hp
      unfold KeyLt at lt
      have gt := Term.compareExact_gt_of_lt lt
      have := find_sorted es hs.2 p hp
      simp only [Term.equalExact_eq_decide] at this
      simp [List.find?_cons, Term.equalExact_eq_decide, gt, this]

theorem mapEntries_perm (es : List (Term × Term)) (hs : es.Pairwise KeyLt) :
    (Term.mapEntries es).Perm es := by
  have nd1 : (Term.mapEntries es).Nodup := by
    rw [List.nodup_iff_pairwise_ne]
    refine (Term.mapEntries_distinct es).imp ?_
    intro a b h e
    subst e
    exact h (Term.compareExact_self _)
  have nd2 : es.Nodup := by
    rw [List.nodup_iff_pairwise_ne]
    refine hs.imp ?_
    intro a b h e
    subst e
    exact keylt_irrefl _ h
  rw [List.perm_ext_iff_of_nodup nd1 nd2]
  intro p
  constructor
  · exact Term.mem_of_mem_mapEntries
  · intro hp
    have look : Term.mapLookup (Term.mapEntries es) p.1 = some p.2 := by
      rw [Term.mapLookup_mapEntries]
      simp only [Term.mapLookup]
      rw [find_sorted es hs p hp]
      rfl
    simp only [Term.mapLookup, Option.map_eq_some_iff] at look
    obtain ⟨q, hq, -⟩ := look
    have qm := List.mem_of_find?_eq_some hq
    have qe := List.find?_some hq
    have qes := Term.mem_of_mem_mapEntries qm
    by_cases e : q = p
    · rw [← e]; exact qm
    · exfalso
      simp only [Term.equalExact_eq_decide, decide_eq_true_eq] at qe
      rcases pairwise_either hs qes hp e with h | h
      · unfold KeyLt at h
        have := Term.compareExact_gt_of_lt h
        rw [this] at qe; cases qe
      · unfold KeyLt at h
        rw [h] at qe; cases qe

theorem loop_id (r : Term → Term → Bool) : ∀ (l acc : List Term),
    (∀ a ∈ l, ∀ b ∈ acc, r a b = false) → l.Pairwise (fun a b => r b a = false) →
    List.eraseDupsBy.loop r l acc = acc.reverse ++ l
  | [], acc, _, _ => by simp [List.eraseDupsBy.loop]
  | a :: l, acc, h1, h2 => by
    rw [List.pairwise_cons] at h2
    have hany : acc.any (r a) = false := by
      simp only [List.any_eq_false]
      intro b hb; simp [h1 a (by simp) b hb]
    simp only [List.eraseDupsBy.loop, hany]
    rw [loop_id r l (a :: acc) ?_ h2.2]
    · simp
    · intro x hx b hb
      rcases List.mem_cons.mp hb with rfl | hb
      · exact h2.1 x hx
      · exact h1 x (by simp [hx]) b hb

theorem map_size_eq (es : List (Term × Term)) (hs : es.Pairwise KeyLt) :
    Erlang.erlang.«map_size/1» (.map es) = .ok (.integer es.length) := by
  simp only [Erlang.erlang.«map_size/1», List.eraseDupsBy]
  rw [loop_id _ _ [] (by simp)]
  · simp
  · rw [List.pairwise_map]
    refine hs.imp ?_
    intro a b h
    unfold KeyLt at h
    simp [Term.equalExact_eq_decide, Term.compareExact_gt_of_lt h]

theorem perm_map_inv {α β : Type} (f : α → β) {S T : List β} (h : S.Perm T) :
    ∀ E : List α, T = E.map f → ∃ P : List α, P.Perm E ∧ S = P.map f := by
  induction h with
  | nil => intro E hE; cases E <;> simp_all
  | cons x _ ih =>
    intro E hE
    cases E with
    | nil => simp at hE
    | cons e E =>
      simp only [List.map_cons, List.cons.injEq] at hE
      obtain ⟨P, hp, rfl⟩ := ih E hE.2
      exact ⟨e :: P, hp.cons e, by simp [hE.1]⟩
  | swap x y l =>
    intro E hE
    match E, hE with
    | e1 :: e2 :: E', hE =>
      simp only [List.map_cons, List.cons.injEq] at hE
      obtain ⟨rfl, rfl, rfl⟩ := hE
      exact ⟨e2 :: e1 :: E', List.Perm.swap _ _ _, rfl⟩
  | trans _ _ ih1 ih2 =>
    intro E hE
    obtain ⟨P2, hp2, rfl⟩ := ih2 E hE
    obtain ⟨P1, hp1, rfl⟩ := ih1 P2 rfl
    exact ⟨P1, hp1.trans hp2, rfl⟩

theorem zip_eq_map {h : Term → Term} : ∀ (L ys : List Term), ys.length = L.length →
    (∀ p ∈ L.zip ys, p.2 = h p.1) → ys = L.map h
  | [], [], _, _ => rfl
  | [], _ :: _, hl, _ => by simp at hl
  | _ :: _, [], hl, _ => by simp at hl
  | x :: xs, y :: ys, hl, hz => by
    have e1 : y = h x := hz (x, y) (by simp)
    rw [e1, zip_eq_map xs ys (by simpa using hl) (fun p hp => hz p (by simp [hp]))]
    rfl

theorem mem_zip_map {α β : Type} (g : α → β) : ∀ (P : List α) (q : α × β), q ∈ P.zip (P.map g) → q.1 ∈ P ∧ q.2 = g q.1
  | [], q, h => by simp at h
  | p :: P, q, h => by
    simp only [List.map_cons, List.zip_cons_cons, List.mem_cons] at h
    rcases h with rfl | h
    · simp
    · have := mem_zip_map g P q h
      exact ⟨List.mem_cons_of_mem _ this.1, this.2⟩

theorem lists_reverse (L : List Term) : Erlang.lists.«reverse/1» (Term.list L) = .ok (Term.list L.reverse) := by
  match L with
  | [] => rfl
  | [a] => rfl
  | [a, b] => rfl
  | a :: b :: c :: rest =>
    simp only [Term.list, Erlang.lists.«reverse/1»]
    have := Erlang.lists.«reverse/2_lists» (c :: rest) [b, a]
    simp only [Term.list] at this
    rw [this]
    simp [Term.list]

def encOf (k : Nat) (t : Term) : Term := match Elixir.Hermetic.Canonical.«encode/1» (D k) t with
  | .ok a => a
  | .error _ => .nil
def ioOf (k : Nat) (t : Term) : Term := match Elixir.Hermetic.Canonical.«iodata/1» (D k) t with
  | .ok a => a
  | .error _ => .nil
def bytesOf (k : Nat) (t : Term) : List UInt8 := match Elixir.Hermetic.Canonical.«iodata/1» (D k) t with
  | .ok io => (ioL io).getD []
  | .error _ => []

theorem iolist_ok (io : Term) (bs : List UInt8) (h : ioL io = some bs) :
    Erlang.erlang.«iolist_to_binary/1» io = .ok (.bitstring ⟨bs.toArray⟩ 0 (valid_aligned _)) := by
  simp only [ioL, Option.map_eq_some_iff] at h
  obtain ⟨B, hB, rfl⟩ := h
  have : B = ⟨B.data.toList.toArray⟩ := by simp
  simp only [Erlang.erlang.«iolist_to_binary/1», hB]

theorem out_facts (k : Nat) (x : Term) (h : Out k x) :
    Elixir.Hermetic.Canonical.«iodata/1» (D k) x = .ok (ioOf k x) ∧ IoOk (ioOf k x) (bytesOf k x) ∧
      Enc x (bytesOf k x) ∧
      Elixir.Hermetic.Canonical.«encode/1» (D k) x = .ok (.bitstring ⟨(bytesOf k x).toArray⟩ 0 (valid_aligned _)) ∧
      encOf k x = .bitstring ⟨(bytesOf k x).toArray⟩ 0 (valid_aligned _) := by
  obtain ⟨io, bs, e, ok, enc⟩ := h
  have hi : ioOf k x = io := by simp [ioOf, e]
  have hb : bytesOf k x = bs := by simp [bytesOf, e, ok.1]
  have he : Elixir.Hermetic.Canonical.«encode/1» (D k) x = .ok (.bitstring ⟨bs.toArray⟩ 0 (valid_aligned _)) := by
    simp only [Elixir.Hermetic.Canonical.«encode/1», e, bind, Except.bind]
    exact iolist_ok io bs ok.1
  rw [hi, hb]
  refine ⟨e, ok, enc, he, ?_⟩
  simp [encOf, he]

theorem ioL_list_map {α : Type} (F : α → Term) (B : α → List UInt8) : ∀ (P : List α),
    (∀ p ∈ P, ioL (F p) = some (B p) ∧ ∀ n, F p ≠ .integer n) →
    ioL (Term.list (P.map F)) = some (P.map B).flatten
  | [], _ => rfl
  | p :: P, h => by
    have hp := h p (by simp)
    rw [List.map_cons, Term.list_cons, ioL_cons _ _ hp.2, hp.1, ioL_list_map F B P (fun q hq => h q (by simp [hq]))]
    simp

theorem out_map (k : Nat) (es : List (Term × Term)) (hs : es.Pairwise KeyLt) (ns : NoStruct es)
    (hl : es.length < 2 ^ 32) (h : ∀ p ∈ es, Out k p.1 ∧ Out k p.2) : Out (k + 3) (.map es) := by
  have hE := mapEntries_perm es hs
  let G : Term × Term → Term := fun p => .tuple #[encOf k p.1, ioOf k p.2]
  have hfold : Erlang.maps.«fold/3» (m := Except Exception) (D (k + 3)) (.function false "Elixir.Enum" "-map/2-anonymous-3-" 3
        #[.function false "Elixir.Enum" "-map/2-fun-0-" 2
          #[.function false "Elixir.Hermetic.Canonical" "-iodata/1-fun-0-" 1 #[]]]) .nil (.map es) =
      .ok (Term.list ((Term.mapEntries es).map G).reverse) := by
    have := fold_list (k + 3) _ G (Term.mapEntries es) [] (fun p hp acc => by
      have hp' := hE.mem_iff.mp hp
      obtain ⟨_, _, _, ek, _⟩ := out_facts k p.1 (h p hp').1
      obtain ⟨ev, _⟩ := out_facts k p.2 (h p hp').2
      rw [map_step, ek, ev]
      simp [G, encOf, ek])
    simpa [Erlang.maps.«fold/3»] using this
  have hmap := enum_map_map (k + 3) (.function false "Elixir.Hermetic.Canonical" "-iodata/1-fun-0-" 1 #[]) es ns
  rw [hfold] at hmap
  simp only [bind, Except.bind, lists_reverse, List.reverse_reverse] at hmap
  obtain ⟨P, hP, hS⟩ := perm_map_inv G (Term.sort_perm ((Term.mapEntries es).map G)) _ rfl
  have hsort : Elixir.Enum.«sort/1» (D (k + 3)) (Term.list ((Term.mapEntries es).map G)) =
      .ok (Term.list (P.map G)) := by
    have il : Erlang.erlang.«is_list/1» (Term.list ((Term.mapEntries es).map G)) = .ok (.atom "true") := by
      cases (Term.mapEntries es).map G <;> rfl
    simp only [Elixir.Enum.«sort/1», il, Lynx.Except.guard_eq]
    simp [Erlang.lists.«sort/1», Term.properList?_list, hS]
  let H : Term → Term := fun t => match t with
    | .tuple ⟨[a, b]⟩ => Term.list [a, b]
    | _ => .nil
  obtain ⟨ys, hys, yl, yq⟩ := enum_map_list (k + 3)
    (.function false "Elixir.Hermetic.Canonical" "-iodata/1-fun-1-" 1 #[]) rfl (fun x y => y = H x)
    (P.map G) (fun x hx => by
      obtain ⟨p, hp, rfl⟩ := List.mem_map.mp hx
      refine ⟨H (G p), ?_, rfl⟩
      rw [Erlang.program.«Elixir.Hermetic.Canonical:-iodata/1-fun-1-/1».pure]
      rfl)
  have hys' := zip_eq_map (h := H) _ ys yl yq
  rw [List.map_map] at hys'
  subst hys'
  have sz := size_ok es.length hl
  refine ⟨.cons (.integer 109) (.cons (.bitstring ⟨(be es.length 32).toArray⟩ 0 (valid_aligned _))
    (Term.list (P.map (H ∘ G)))), _, ?_, ⟨?_, _, _, rfl⟩, Enc.map es P (P.map fun p => (bytesOf k p.1, bytesOf k p.2))
      hl (hP.trans hE) hs (by simp) ?_ ?_⟩
  · simp [Elixir.Hermetic.Canonical.«iodata/1»]
    have ms := map_size_eq es hs
    cases hlk : Term.mapLookup es (.atom "__struct__") with
    | none =>
      simp [Erlang.erlang.«is_map_key/2», hlk, hmap, hsort, ms, sz, hys]
    | some sv =>
      have nsv := ns sv hlk
      cases sv <;> simp_all [Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2», Erlang.erlang.«is_atom/1»,
        Erlang.erlang.«not/1»]
  · show ioL (.cons (.integer ((109 : Nat) : Int)) _) = _
    rw [ioL_cons_int _ _ (by omega), ioL_cons _ _ (by simp),
      ioL_list_map (H ∘ G) (fun p => bytesOf k p.1 ++ bytesOf k p.2) P ?_]
    · simp [List.map_map]
      rfl
    · intro p hp
      have hp' := hE.mem_iff.mp (hP.mem_iff.mp hp)
      obtain ⟨_, _, _, _, ek⟩ := out_facts k p.1 (h p hp').1
      obtain ⟨_, ⟨hv, a, b, hab⟩, _⟩ := out_facts k p.2 (h p hp').2
      refine ⟨?_, by simp [G, H]⟩
      show ioL (Term.list [encOf k p.1, ioOf k p.2]) = _
      rw [ek]
      show ioL (.cons (.bitstring _ 0 _) (.cons (ioOf k p.2) .nil)) = _
      rw [ioL_cons _ _ (by simp), ioL_cons _ _ (by rw [hab]; simp), hv]
      simp
  · intro q hq
    obtain ⟨hq1, hq2⟩ := mem_zip_map _ P q hq
    rw [hq2]
    have hp' := hE.mem_iff.mp (hP.mem_iff.mp hq1)
    exact (out_facts k _ (h _ hp').1).2.2.1
  · intro q hq
    obtain ⟨hq1, hq2⟩ := mem_zip_map _ P q hq
    rw [hq2]
    have hp' := hE.mem_iff.mp (hP.mem_iff.mp hq1)
    exact (out_facts k _ (h _ hp').2).2.2.1

theorem list_inj : ∀ (L L' : List Term), Term.list L = Term.list L' → L = L'
  | [], [], _ => rfl
  | [], _ :: _, h => by simp at h
  | _ :: _, [], h => by simp at h
  | x :: xs, y :: ys, h => by
    simp only [Term.list_cons, Term.cons.injEq] at h
    rw [h.1, list_inj xs ys h.2]

theorem out_all : ∀ n (t room : Term), Term.nesting t < n → Term.Canonical t →
    «encodable?/2» t room = .ok (.atom "true") → ∀ k, 3 * Term.nesting t < k → Out k t
  | 0, _, _, h, _, _, _, _ => absurd h (by omega)
  | n + 1, t, room, hn, hc, hr, k, hk => by
    have listCase : ∀ (L : List Term) (room' : Term), t = Term.list L →
        «encodable_list?/3» (Term.list L) (.integer 0) room' = .ok (.atom "true") → Out k t := by
      intro L room' hL hreq
      obtain ⟨L', hL', hlen, hreqs⟩ := enc_list_req room' (Term.list L) 0 (by omega) hreq
      have := list_inj _ _ hL'
      subst this
      subst hL
      obtain ⟨k', rfl⟩ : ∃ k', k = k' + 1 := ⟨k - 1, by omega⟩
      apply out_list k' L (by omega)
      intro x hx
      have hxn := nesting_list_lt L x hx
      exact out_all n x room' (by omega) (canon_list L hc x hx) (hreqs x hx) k' (by omega)
    cases t with
    | integer i =>
      rw [«encodable?/2».eq_def] at hr
      simp [Erlang.erlang.«integer_to_binary/1», Erlang.erlang.«byte_size/1»] at hr
      exact out_integer k i (by simp [ByteArray.size] at hr; omega)
    | float f => exact out_float k f
    | atom s =>
      rw [«encodable?/2».eq_def] at hr
      simp [Erlang.erlang.«atom_to_binary/1», Erlang.erlang.«atom_to_binary/2», Erlang.erlang.«byte_size/1»] at hr
      exact out_atom k s (by simp; omega)
    | bitstring b lb v =>
      rcases lb with ⟨_ | m, hm⟩
      · rw [«encodable?/2».eq_def] at hr
        simp [Erlang.erlang.«byte_size/1»] at hr
        exact out_binary k b v (by omega)
      · rw [«encodable?/2».eq_def] at hr
        cases room <;> simp [Erlang.erlang.«is_list/1»] at hr
        done
    | reference _ | pid _ | function _ _ _ _ _ =>
      rw [«encodable?/2».eq_def] at hr
      cases room <;> simp at hr
      done
    | nil =>
      rw [«encodable?/2».eq_def] at hr
      cases room <;> simp at hr
      exact listCase [] _ rfl hr
    | cons x xs =>
      rw [«encodable?/2».eq_def] at hr
      cases room <;> simp at hr
      obtain ⟨L, hL, -, -⟩ := enc_list_req _ (x.cons xs) 0 (by omega) hr
      rw [hL] at hr
      exact listCase L _ hL hr
    | tuple xs =>
      rw [«encodable?/2».eq_def] at hr
      cases room <;> simp [Erlang.erlang.«tuple_to_list/1»] at hr
      rename_i room'
      obtain ⟨L', hL', hlen, hreqs⟩ := enc_list_req room' _ 0 (by omega) hr
      have := list_inj _ _ hL'
      subst this
      obtain ⟨k', rfl⟩ : ∃ k', k = k' + 1 := ⟨k - 1, by omega⟩
      cases hc with
      | tuple _ hcx =>
      apply out_tuple k' xs (by simp at hlen; omega)
      intro x hx
      have hxn := nesting_tuple_lt xs x hx
      exact out_all n x room' (by omega) (hcx x (by simpa using hx)) (hreqs x hx) k' (by omega)
    | map es =>
      rw [«encodable?/2».eq_def] at hr
      cases room <;> simp at hr
      rename_i room'
      have mapCase : NoStruct es → «encodable_pairs?/3» (Term.list ((Term.mapEntries es).map
          fun entry => Term.tuple #[entry.1, entry.2])) (.integer 0) room' = .ok (.atom "true") →
          Out k (.map es) := by
        intro ns hreq
        obtain ⟨hlen, hreqs⟩ := enc_pairs_req room' _ 0 (by omega) hreq
        cases hc with
        | map _ hs hck hcv =>
        have hE := mapEntries_perm es hs
        have n1 : 1 ≤ Term.nesting (.map es) := by simp [Term.nesting]
        obtain ⟨k', rfl⟩ : ∃ k', k = k' + 3 := ⟨k - 3, by omega⟩
        apply out_map k' es hs ns (by rw [← hE.length_eq]; omega)
        intro p hp
        have hp' := hE.mem_iff.mpr hp
        have hpn := nesting_map_lt es p hp
        obtain ⟨r1, r2⟩ := hreqs p hp'
        exact ⟨out_all n p.1 room' (by omega) (hck p.1 p.2 hp) r1 k' (by omega),
          out_all n p.2 room' (by omega) (hcv p.1 p.2 hp) r2 k' (by omega)⟩
      cases hlk : Term.mapLookup es (.atom "__struct__") with
      | none =>
        simp [Erlang.erlang.«is_map_key/2», hlk, Erlang.maps.«to_list/1»] at hr
        exact mapCase (fun s hs => by rw [hlk] at hs; cases hs) hr
      | some sv =>
        cases sv <;> simp [Erlang.erlang.«is_map_key/2», Erlang.erlang.«map_get/2», hlk, Erlang.maps.«to_list/1»,
          Erlang.erlang.«is_atom/1», Erlang.erlang.«not/1»] at hr
        all_goals exact mapCase (fun s hs a => by rw [hlk] at hs; cases hs; intro h; cases h) hr

theorem encode_bin (t room : Term) (hc : Term.Canonical t) (hr : «encodable?/2» t room = .ok (.atom "true"))
    (k : Nat) (hk : 3 * Term.nesting t < k) :
    ∃ bs, Elixir.Hermetic.Canonical.«encode/1» (D k) t = .ok (.bitstring ⟨bs.toArray⟩ 0 (valid_aligned _)) ∧
      Enc t bs := by
  have o := out_all _ t room (Nat.lt_succ_self _) hc hr k hk
  obtain ⟨_, _, e, he, _⟩ := out_facts k t o
  exact ⟨_, he, e⟩

theorem t_encode_total (t room : Term) (hc : Term.Canonical t)
    (requires : «encode_total:requires/2» t room = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «encode_total:ensures/2» Erlang.program.fun_table depth t room = Except.ok Lynx.Term.true := by
  refine ⟨3 * Term.nesting t + 1, fun depth hd => ?_⟩
  obtain ⟨bs, e, -⟩ := encode_bin t room hc requires depth (by omega)
  simp only [Lynx.apply, «encode_total:ensures/2»]
  rw [e]
  rfl

theorem t_encode_injective (a b room : Term) (ca : Term.Canonical a) (cb : Term.Canonical b)
    (requires : «encode_injective:requires/3» a b room = Except.ok Lynx.Term.true) :
    ∃ bound : Nat, ∀ depth : Nat, bound ≤ depth →
      Lynx.apply «encode_injective:ensures/3» Erlang.program.fun_table depth a b room =
        Except.ok Lynx.Term.true := by
  obtain ⟨ra, rb⟩ := andAlso_true requires
  refine ⟨3 * (Term.nesting a + Term.nesting b) + 1, fun depth hd => ?_⟩
  obtain ⟨xa, e1, h1⟩ := encode_bin a room ca ra depth (by omega)
  obtain ⟨xb, e2, h2⟩ := encode_bin b room cb rb depth (by omega)
  simp only [Lynx.apply, «encode_injective:ensures/3»]
  rw [e1, e2]
  by_cases hx : xa = xb
  · subst hx
    obtain ⟨rfl, -⟩ := enc_unique _ a (Nat.lt_succ_self _) xa b xa [] [] h1 h2 rfl
    simp [Erlang.erlang.«/=/2», Erlang.erlang.«=:=/2», Lynx.Except.orElse, Term.equal_eq_decide,
      Term.equalExact_eq_decide, Term.compareExact_self, Term.compare_self]
  · have ne : Term.equal (Term.fuel (.bitstring ⟨xa.toArray⟩ 0 (valid_aligned _)) (.bitstring ⟨xb.toArray⟩ 0 (valid_aligned _)))
        (.bitstring ⟨xa.toArray⟩ 0 (valid_aligned _)) (.bitstring ⟨xb.toArray⟩ 0 (valid_aligned _)) = false := by
      rw [Term.equal_eq_decide]
      simp only [decide_eq_false_iff_not]
      rw [Term.binary_compare_eq]
      intro h
      apply hx
      have := congrArg (fun b : ByteArray => b.data.toList) h
      simpa using this
    simp only [Term.equal_eq_decide, decide_eq_false_iff_not] at ne
    simp [Erlang.erlang.«/=/2», Lynx.Except.orElse, Term.equal_eq_decide, ne]

end Elixir.Hermetic.CanonicalLawsTest
