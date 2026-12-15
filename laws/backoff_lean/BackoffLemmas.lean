module

public import Lynx
public import Elixir.Hermetic.BackoffLawsTest

/-! Lemmas for the laws in `backoff_laws_test.exs`. -/

@[expose] public section

set_option linter.unusedSimpArgs false

namespace Elixir.Hermetic.BackoffLawsTest
open Lynx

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

theorem t_reset_exact (up_at now heartbeat : Term)
    (requires : «reset_exact:requires/3» up_at now heartbeat = .ok Term.true) :
    «reset_exact:ensures/3» up_at now heartbeat = .ok Term.true := by
  obtain ⟨g, ih⟩ := andAlso_true requires
  obtain ⟨g, inow⟩ := andAlso_true g
  obtain ⟨n, rfl⟩ := int_of _ inow
  obtain ⟨h, rfl⟩ := int_of _ ih
  by_cases hn : up_at = .atom "nil"
  · subst hn
    simp [«reset_exact:ensures/3», Elixir.Hermetic.Backoff.«reset?/3», «reset_ok?/4», Term.true, Term.false]
  · have iu : Erlang.erlang.«is_integer/1» up_at = .ok (.atom "true") := by
      cases up_at <;> simp_all [Except.orElse, Erlang.erlang.«=:=/2», Erlang.erlang.«is_integer/1», Term.true,
        Term.false]
    obtain ⟨u, rfl⟩ := int_of _ iu
    by_cases c : h ≤ n - u <;>
      simp [«reset_exact:ensures/3», Elixir.Hermetic.Backoff.«reset?/3», «reset_ok?/4», c, Term.true, Term.false]

theorem band_one (m : Nat) :
    Erlang.erlang.«band/2» (.integer (m : Int)) (.integer 1) = .ok (.integer ((m % 2 : Nat) : Int)) := by
  rw [← Nat.and_one_is_mod]; rfl

theorem bsr_one (m : Nat) :
    Erlang.erlang.«bsr/2» (.integer (m : Int)) (.integer 1) = .ok (.integer ((m / 2 : Nat) : Int)) := by
  show Except.ok (Term.integer ((m : Int) >>> 1)) = _
  rw [Int.shiftRight_eq_div_pow]
  simp

theorem pow_ok (n : Nat) : ∀ (a b : Int), 0 < a → 0 < b →
    ∃ p, 0 < p ∧ Elixir.Kernel.«integer_pow/3» (.integer b) (.integer a) (.integer n) = .ok (.integer p) := by
  induction n using Nat.strongRecOn with
  | _ n ih =>
    intro a b ha hb
    match n with
    | 0 => exact ⟨1, by omega, by rw [show ((0 : Nat) : Int) = 0 from rfl, Elixir.Kernel.«integer_pow/3»]; rfl⟩
    | 1 => exact ⟨b * a, Int.mul_pos hb ha, by
        rw [show ((1 : Nat) : Int) = 1 from rfl, Elixir.Kernel.«integer_pow/3»]; simp⟩
    | k + 2 =>
      rw [Elixir.Kernel.«integer_pow/3».eq_def]
      split
      · simp_all <;> omega
      · simp_all <;> omega
      · simp only [band_one (k + 2), bsr_one (k + 2)]
        have lt : (k + 2) / 2 < k + 2 := by omega
        have bb := Int.mul_pos hb hb
        have ab := Int.mul_pos ha hb
        rcases Nat.mod_two_eq_zero_or_one (k + 2) with h | h
        · obtain ⟨p, hp, e⟩ := ih _ lt a (b * b) ha bb
          refine ⟨p, hp, ?_⟩
          simp [h, Except.tryWith]
          simpa using e
        · obtain ⟨p, hp, e⟩ := ih _ lt (a * b) (b * b) ab bb
          refine ⟨p, hp, ?_⟩
          simp [h, Except.tryWith]
          simpa using e

theorem rand_of (r : Term) (h : (Except.ok (Term.isMember r [.integer 0, .integer 1]) : Except Exception Term) = .ok (.atom "true")) :
    r = .integer 0 ∨ r = .integer 1 := by
  simp only [Term.isMember, Term.equalExact_eq_decide, Except.ok.injEq] at h
  by_cases h0 : r = .integer 0
  · exact .inl h0
  · by_cases h1 : r = .integer 1
    · exact .inr h1
    · simp [h0, h1] at h

theorem t_wait_integer (attempt min max rand : Term)
    (requires : «wait_integer:requires/4» attempt min max rand = .ok Term.true) :
    «wait_integer:ensures/4» attempt min max rand = .ok Term.true := by
  obtain ⟨g, hr⟩ := andAlso_true requires
  obtain ⟨g, hmax⟩ := andAlso_true g
  obtain ⟨g, imax⟩ := andAlso_true g
  obtain ⟨g, hmin⟩ := andAlso_true g
  obtain ⟨g, imin⟩ := andAlso_true g
  obtain ⟨iat, hat⟩ := andAlso_true g
  obtain ⟨n, rfl⟩ := int_of _ iat
  obtain ⟨lo, rfl⟩ := int_of _ imin
  obtain ⟨hi, rfl⟩ := int_of _ imax
  simp [Term.true, Term.false] at hat hmin hmax
  -- the exponent, min(attempt, 20), is a natural number k
  obtain ⟨k, hk⟩ : ∃ k : Nat, min n 20 = (k : Int) := ⟨(min n 20).toNat, by omega⟩
  have k0 : ¬ ((k : Int) < 0) := by omega
  have k1 : 0 ≤ (k : Int) := by omega
  obtain ⟨p, hp, ep⟩ := pow_ok k 1 2 (by omega) (by omega)
  have lp : lo ≤ lo * p := by
    have := Int.mul_nonneg (show 0 ≤ lo by omega) (show 0 ≤ p - 1 by omega)
    rw [Int.mul_sub] at this
    omega
  rcases rand_of rand hr with rfl | rfl
  all_goals
    by_cases c : hi ≤ lo * p <;>
      simp [«wait_integer:ensures/4», Elixir.Hermetic.Backoff.«wait/4», Elixir.Integer.«pow/2»,
        Elixir.Kernel.«**/2», «wait_ok?/3», Term.true, Term.false, hat, hmin, hmax, hk, k0, k1, ep, c,
          Erlang.erlang.«trunc/1», Erlang.erlang.«is_integer/1»]
  all_goals omega

/-! ### Float `rand` -/

theorem ge_zero (f : Term.FiniteFloat) (h : Erlang.erlang.«>=/2» (.float f) (.integer 0) = .ok (.atom "true")) :
    0 ≤ f.toRat := by
  simp [Erlang.erlang.«>=/2», Term.compare_step, Term.Compare.compareStep, Term.Compare.ratCompare,
    compareOfLessAndEq, Term.true, Term.false] at h
  exact Rat.not_lt.mp h.1

theorem le_one (f : Term.FiniteFloat) (h : Erlang.erlang.«=</2» (.float f) (.integer 1) = .ok (.atom "true")) :
    f.toRat ≤ 1 := by
  simp [Erlang.erlang.«=</2», Term.compare_step, Term.Compare.compareStep, Term.Compare.ratCompare,
    compareOfLessAndEq, Term.true, Term.false] at h
  by_cases h1 : f.toRat < 1
  · exact Rat.le_of_lt h1
  · by_cases h2 : f.toRat = 1
    · rw [h2]; exact Rat.le_refl
    · simp [h1, h2] at h

theorem nearest_nonneg {x : Rat} {v : Term.FiniteFloat} (n : Term.FiniteFloat.Nearest x v) (hx : 0 ≤ x) :
    0 ≤ v.toRat := by
  have := (n ⟨false, 0, 0⟩).1
  rw [Term.FiniteFloat.toRat_zero] at this
  refine Classical.byContradiction fun h => ?_
  have hv : 0 < -v.toRat := by grind
  have h1 := Rat.mul_pos hv hv
  have h2 := Rat.mul_nonneg (Rat.le_of_lt hv) hx
  grind

theorem mag_nonneg (v : Term.FiniteFloat) : 0 ≤ v.magnitude := by
  unfold Term.FiniteFloat.magnitude
  split
  · split
    · exact Rat.le_refl
    · exact Rat.mul_nonneg Rat.natCast_nonneg (Rat.le_of_lt (Rat.zpow_pos (by decide)))
  · exact Rat.mul_nonneg Rat.natCast_nonneg (Rat.le_of_lt (Rat.zpow_pos (by decide)))

/-- A float from 0 to 1 has magnitude at most 1, and one whose value is `d ≥ 0` at most `d`. -/
theorem mag_le (v : Term.FiniteFloat) (k : Rat) (h0 : 0 ≤ v.toRat) (h1 : v.toRat ≤ k) : v.magnitude ≤ k := by
  have m := mag_nonneg v
  unfold Term.FiniteFloat.toRat at h0 h1
  cases hn : v.negative <;> simp [hn] at h0 h1 <;> grind

theorem tdiv_nonneg (q : Rat) (h0 : 0 ≤ q) : 0 ≤ q.num.tdiv q.den := by
  rw [Int.tdiv_eq_ediv_of_nonneg (Rat.num_nonneg.mpr h0)]
  exact Int.ediv_nonneg (Rat.num_nonneg.mpr h0) (Int.natCast_nonneg _)

/-- `rand * d` for a float `0 ≤ rand ≤ 1` and an integer `d ≥ 0`: a float
`≥ 0`, or badarith when `d` or the product is no float. -/
theorem mul_float_any (f : Term.FiniteFloat) (d : Int) (h0 : 0 ≤ f.toRat) (hd0 : 0 ≤ d) :
    (∃ v : Term.FiniteFloat, Erlang.erlang.«*/2» (.float f) (.integer d) = .ok (.float v) ∧ 0 ≤ v.toRat) ∨
      Erlang.erlang.«*/2» (.float f) (.integer d) = .error (.error (.atom "badarith")) := by
  cases hc : Term.FiniteFloat.ofInt d with
  | none => exact .inr (by simp [Erlang.erlang.«*/2», hc, bind, Option.bind])
  | some c =>
    cases hv : f.mul c with
    | none => exact .inr (by simp [Erlang.erlang.«*/2», hc, hv, bind, Option.bind])
    | some v =>
      left
      refine ⟨v, by simp [Erlang.erlang.«*/2», hc, hv, bind, Option.bind], ?_⟩
      obtain ⟨-, -, neg⟩ := Term.FiniteFloat.ofInt_bounds hc
      have c0 : 0 ≤ c.toRat := by
        unfold Term.FiniteFloat.toRat
        have : ¬ d < 0 := by omega
        simp [neg, this, mag_nonneg]
      exact nearest_nonneg (Term.FiniteFloat.mul_nearest hv) (Rat.mul_nonneg h0 c0)

set_option exponentiation.threshold 1024 in
theorem mul_float (f : Term.FiniteFloat) (d : Int) (h0 : 0 ≤ f.toRat) (h1 : f.toRat ≤ 1) (hd0 : 0 ≤ d)
    (hd : d ≤ 2 ^ 1023) :
    ∃ v : Term.FiniteFloat, Erlang.erlang.«*/2» (.float f) (.integer d) = .ok (.float v) ∧ 0 ≤ v.toRat := by
  rcases mul_float_any f d h0 hd0 with h | h
  · exact h
  · exfalso
    have dr0 : (0 : Rat) ≤ (d : Rat) := Rat.intCast_le_intCast.mpr hd0
    have dr : (d : Rat) ≤ 2 ^ 1023 := by
      have := Rat.intCast_le_intCast.mpr hd
      rwa [Rat.intCast_pow, Rat.intCast_ofNat] at this
    have na : ((d.natAbs : Nat) : Rat) = (d : Rat) := by
      rw [← Rat.intCast_natCast, Int.natAbs_of_nonneg hd0]
    obtain ⟨c, hc⟩ := Option.isSome_iff_exists.mp
      (Term.FiniteFloat.ofInt_isSome d (by rw [na]; grind))
    obtain ⟨-, b2, -⟩ := Term.FiniteFloat.ofInt_bounds hc
    rw [na] at b2
    have mf := mag_le f 1 h0 h1
    have small : f.magnitude * c.magnitude < 2 ^ 1024 - 2 ^ 970 := by
      have := Rat.mul_nonneg (show 0 ≤ 1 - f.magnitude by grind) (mag_nonneg c)
      grind
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp (Term.FiniteFloat.mul_isSome_of_lt f c small)
    simp [Erlang.erlang.«*/2», hc, hv, bind, Option.bind] at h

theorem t_wait_float (attempt min max rand : Term)
    (requires : «wait_float:requires/4» attempt min max rand = .ok Term.true) :
    «wait_float:ensures/4» attempt min max rand = .ok Term.true := by
  obtain ⟨g, r1⟩ := andAlso_true requires
  obtain ⟨g, r0⟩ := andAlso_true g
  obtain ⟨g, rf⟩ := andAlso_true g
  obtain ⟨g, hbig⟩ := andAlso_true g
  obtain ⟨g, hmax⟩ := andAlso_true g
  obtain ⟨g, imax⟩ := andAlso_true g
  obtain ⟨g, hmin⟩ := andAlso_true g
  obtain ⟨g, imin⟩ := andAlso_true g
  obtain ⟨iat, hat⟩ := andAlso_true g
  obtain ⟨n, rfl⟩ := int_of _ iat
  obtain ⟨lo, rfl⟩ := int_of _ imin
  obtain ⟨hi, rfl⟩ := int_of _ imax
  obtain ⟨f, rfl⟩ : ∃ f, rand = .float f := by
    cases rand <;> simp_all [Erlang.erlang.«is_float/1», Term.true, Term.false]
  have f0 := ge_zero f r0
  have f1 := le_one f r1
  simp [Term.true, Term.false] at hat hmin hmax
  obtain ⟨k, hk⟩ : ∃ k : Nat, min n 20 = (k : Int) := ⟨(min n 20).toNat, by omega⟩
  have k0 : ¬ ((k : Int) < 0) := by omega
  have k1 : 0 ≤ (k : Int) := by omega
  obtain ⟨p, hp, ep⟩ := pow_ok k 1 2 (by omega) (by omega)
  have lp : lo ≤ lo * p := by
    have := Int.mul_nonneg (show 0 ≤ lo by omega) (show 0 ≤ p - 1 by omega)
    rw [Int.mul_sub] at this
    omega
  simp [Term.true, Term.false] at hbig
  obtain ⟨v, ev, v0⟩ := mul_float f (min hi (lo * p) - lo) f0 f1 (by omega) (by omega)
  have t0 := tdiv_nonneg v.toRat v0
  simp [«wait_float:ensures/4», Elixir.Hermetic.Backoff.«wait/4», Elixir.Integer.«pow/2»,
    Elixir.Kernel.«**/2», «wait_ok?/3», Term.true, Term.false, hat, hmin, hmax, hk, k0, k1, ep, r0, r1,
    Erlang.erlang.«is_number/1», ev, Erlang.erlang.«trunc/1», Erlang.erlang.«is_integer/1»]
  omega

theorem t_wait_float_any (attempt min max rand : Term)
    (requires : «wait_float_any:requires/4» attempt min max rand = .ok Term.true) :
    «wait_float_any:ensures/4» attempt min max rand = .ok Term.true := by
  obtain ⟨g, r1⟩ := andAlso_true requires
  obtain ⟨g, r0⟩ := andAlso_true g
  obtain ⟨g, rf⟩ := andAlso_true g
  obtain ⟨g, hmax⟩ := andAlso_true g
  obtain ⟨g, imax⟩ := andAlso_true g
  obtain ⟨g, hmin⟩ := andAlso_true g
  obtain ⟨g, imin⟩ := andAlso_true g
  obtain ⟨iat, hat⟩ := andAlso_true g
  obtain ⟨n, rfl⟩ := int_of _ iat
  obtain ⟨lo, rfl⟩ := int_of _ imin
  obtain ⟨hi, rfl⟩ := int_of _ imax
  obtain ⟨f, rfl⟩ : ∃ f, rand = .float f := by
    cases rand <;> simp_all [Erlang.erlang.«is_float/1», Term.true, Term.false]
  have f0 := ge_zero f r0
  have f1 := le_one f r1
  simp [Term.true, Term.false] at hat hmin hmax
  obtain ⟨k, hk⟩ : ∃ k : Nat, min n 20 = (k : Int) := ⟨(min n 20).toNat, by omega⟩
  have k0 : ¬ ((k : Int) < 0) := by omega
  have k1 : 0 ≤ (k : Int) := by omega
  obtain ⟨p, hp, ep⟩ := pow_ok k 1 2 (by omega) (by omega)
  have lp : lo ≤ lo * p := by
    have := Int.mul_nonneg (show 0 ≤ lo by omega) (show 0 ≤ p - 1 by omega)
    rw [Int.mul_sub] at this
    omega
  rcases mul_float_any f (min hi (lo * p) - lo) f0 (by omega) with ⟨v, ev, v0⟩ | ev
  · have t0 := tdiv_nonneg v.toRat v0
    have hA : lo ≤ lo + min (min hi (lo * p) - lo) (v.toRat.num.tdiv v.toRat.den) := by omega
    have hB : lo + min (min hi (lo * p) - lo) (v.toRat.num.tdiv v.toRat.den) ≤ hi := by omega
    simp [hA, hB, «wait_float_any:ensures/4», «wait_safe?/4», Elixir.Hermetic.Backoff.«wait/4», Elixir.Integer.«pow/2»,
      Elixir.Kernel.«**/2», «wait_ok?/3», Term.true, Term.false, hat, hmin, hmax, hk, k0, k1, ep, r0, r1,
      Erlang.erlang.«is_number/1», ev, Erlang.erlang.«trunc/1», Erlang.erlang.«is_integer/1», Except.tryWith]
  · simp [«wait_float_any:ensures/4», «wait_safe?/4», Elixir.Hermetic.Backoff.«wait/4», Elixir.Integer.«pow/2»,
      Elixir.Kernel.«**/2», Term.true, Term.false, hat, hmin, hmax, hk, k0, k1, ep, r0, r1,
      Erlang.erlang.«is_number/1», ev, Except.tryWith, Lynx.Exception.classTerm, Lynx.Exception.reason]

end Elixir.Hermetic.BackoffLawsTest
