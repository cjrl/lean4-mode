/-- The sum of the first `n` odd numbers. -/
def oddSum : Nat → Nat
  | 0 => 0
  | n + 1 => oddSum n + (2 * n + 1)

/-- Adding up the odd numbers gives the squares. -/
theorem oddSum_eq (n : Nat) : oddSum n = n * n := by
  induction n with
  | zero => rfl
  | succ k ih =>
    rw [oddSum, ih, Nat.add_mul, Nat.mul_add]
    omega

theorem swap (p q : Prop) (hp : p) (hq : q) : q ∧ p := by
  constructor
  · exact hq
  · exact hp

theorem lt_le (a b c : Nat)
    (h₁ : a < b) (h₂ : b ≤ c) : a < c := by
  calc a < b := h₁
    _ ≤ c := h₂
