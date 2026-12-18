/-- The `n`-th triangle number, `0 + 1 + ⋯ + n`. -/
def triangle : Nat → Nat
  | 0 => 0
  | n + 1 => triangle n + (n + 1)

/-- Three facts about triangle numbers, in one proof. -/
theorem triangle_facts (n : Nat) :
    2 * triangle n = n * (n + 1) ∧
    triangle n ≤ n * n ∧
    triangle (n + 1) = triangle n + (n + 1) := by
  have h₁ : ∀ m, 2 * triangle m = m * (m + 1) := by
    intro m
    induction m with
    | zero => rfl
    | succ k ih =>
      calc 2 * triangle (k + 1)
          = 2 * (triangle k + (k + 1)) := rfl
        _ = 2 * triangle k + 2 * (k + 1) := Nat.mul_add 2 _ _
        _ = k * (k + 1) + 2 * (k + 1) := by rw [ih]
        _ = (k + 2) * (k + 1) := (Nat.add_mul k 2 (k + 1)).symm
        _ = (k + 1) * (k + 2) := Nat.mul_comm _ _
  have h₂ : ∀ m, triangle m ≤ m * m := by
    intro m
    induction m with
    | zero => exact Nat.le_refl 0
    | succ k ih =>
      show triangle k + (k + 1) ≤ (k + 1) * (k + 1)
      have hk : (k + 1) * (k + 1) = k * k + 2 * k + 1 := by
        rw [Nat.add_mul, Nat.mul_add, Nat.mul_add]
        omega
      omega
  have h₃ : triangle (n + 1) = triangle n + (n + 1) := rfl
  refine ⟨h₁ n, h₂ n, ?_⟩
  exact h₃

theorem add_swap (a b : Nat) : a + b = b + a := by
  sorry
