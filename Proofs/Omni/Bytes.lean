/-
Paths as bytes, in the order SQLite's BINARY collation and `memcmp` give them, and the fact the
store's folder queries rest on: '0' is the byte after '/', so the paths under a folder `p` are
exactly the range `[p ++ "/", p ++ "0")` (StoreSchema.dirIDsUnderFolder, fileIDsUnderFolder).
-/
namespace Omni

abbrev Path := List Nat

/-- '/' -/
def slash : Nat := 47
/-- '0', the byte after '/' -/
def zero : Nat := 48

/-- `a < b` as `memcmp` orders two byte strings: the first byte that differs decides, and a
string sorts before every longer string that starts with it. -/
def blt : Path → Path → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => a < b || (a == b && blt as bs)

theorem blt_irrefl (a : Path) : blt a a = false := by
  induction a with
  | nil => rfl
  | cons x xs ih => simp [blt, ih]

theorem blt_trans {a b c : Path} (h₁ : blt a b = true) (h₂ : blt b c = true) : blt a c = true := by
  induction a generalizing b c with
  | nil => cases b <;> cases c <;> simp_all [blt]
  | cons x xs ih =>
    cases b with
    | nil => simp [blt] at h₁
    | cons y ys =>
      cases c with
      | nil => simp [blt] at h₂
      | cons z zs =>
        simp only [blt, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at *
        rcases h₁ with h₁ | ⟨rfl, h₁⟩ <;> rcases h₂ with h₂ | ⟨rfl, h₂⟩
        · left; omega
        · left; exact h₁
        · left; exact h₂
        · right; exact ⟨rfl, ih h₁ h₂⟩

theorem blt_trichotomy (a b : Path) : a = b ∨ blt a b = true ∨ blt b a = true := by
  induction a generalizing b with
  | nil => cases b <;> simp [blt]
  | cons x xs ih =>
    cases b with
    | nil => simp [blt]
    | cons y ys =>
      simp only [blt, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq, List.cons.injEq]
      rcases Nat.lt_trichotomy x y with h | h | h
      · right; left; left; exact h
      · subst h
        rcases ih ys with h | h | h
        · left; exact ⟨rfl, h⟩
        · right; left; right; exact ⟨rfl, h⟩
        · right; right; right; exact ⟨rfl, h⟩
      · right; right; left; exact h

theorem blt_asymm {a b : Path} (h : blt a b = true) : blt b a = false := by
  cases hba : blt b a with
  | false => rfl
  | true => have := blt_trans h hba; simp [blt_irrefl] at this

/-- `a ≤ b` -/
def ble (a b : Path) : Bool := !blt b a

theorem ble_of_blt {a b : Path} (h : blt a b = true) : ble a b = true := by
  simp [ble, blt_asymm h]

theorem ble_refl (a : Path) : ble a a = true := by simp [ble, blt_irrefl]

theorem blt_of_ble_of_blt {a b c : Path} (h₁ : ble a b = true) (h₂ : blt b c = true) : blt a c = true := by
  rcases blt_trichotomy a b with h | h | h
  · subst h; exact h₂
  · exact blt_trans h h₂
  · simp [ble, h] at h₁

theorem blt_of_blt_of_ble {a b c : Path} (h₁ : blt a b = true) (h₂ : ble b c = true) : blt a c = true := by
  rcases blt_trichotomy b c with h | h | h
  · subst h; exact h₁
  · exact blt_trans h₁ h
  · simp [ble, h] at h₂

theorem ble_trans {a b c : Path} (h₁ : ble a b = true) (h₂ : ble b c = true) : ble a c = true := by
  rcases blt_trichotomy a b with h | h | h
  · subst h; exact h₂
  · exact ble_of_blt (blt_of_blt_of_ble h h₂)
  · simp [ble, h] at h₁

/-- A string sorts before each longer string that starts with it. -/
theorem blt_append (p : Path) {s : Path} (h : s ≠ []) : blt p (p ++ s) = true := by
  induction p with
  | nil => cases s <;> simp_all [blt]
  | cons x xs ih => simp [blt, ih]

/-- Comparing after a common prefix compares the rests. -/
theorem blt_append_left (p a b : Path) : blt (p ++ a) (p ++ b) = blt a b := by
  induction p with
  | nil => rfl
  | cons x xs ih => simp [blt, ih]

/-- Everything that starts with `p ++ [a]` sorts before `p ++ [a + 1]`. -/
theorem blt_succ_of_prefix {p s : Path} {a : Nat} (h : (p ++ [a]) <+: s) : blt s (p ++ [a + 1]) = true := by
  obtain ⟨t, rfl⟩ := h
  rw [List.append_assoc, blt_append_left]
  simp [blt]

/-- ... and not before `p ++ [a]`. -/
theorem ble_of_prefix {p s : Path} (h : p <+: s) : ble p s = true := by
  obtain ⟨t, rfl⟩ := h
  cases t with
  | nil => simp [ble_refl]
  | cons y ys => exact ble_of_blt (blt_append p (by simp))

/-- THE BYTE AFTER: the strings in `[p ++ [a], p ++ [a + 1])` are exactly those that start with
`p ++ [a]`. With `a` = '/', the range the store deletes, counts and scopes a folder by is the
folder's subtree and nothing else. -/
theorem range_iff_prefix (p s : Path) (a : Nat) :
    (ble (p ++ [a]) s = true ∧ blt s (p ++ [a + 1]) = true) ↔ (p ++ [a]) <+: s := by
  constructor
  · intro ⟨hlo, hhi⟩
    induction p generalizing s with
    | nil =>
      cases s with
      | nil => simp [ble, blt] at hlo
      | cons y ys =>
        simp only [List.nil_append, ble, blt, Bool.not_eq_true', Bool.or_eq_false_iff, Bool.and_eq_false_iff,
          decide_eq_false_iff_not, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hlo hhi
        have hy : y = a := by
          rcases hhi with h | ⟨h, h'⟩
          · omega
          · cases ys <;> simp [blt] at h'
        subst hy
        exact ⟨ys, rfl⟩
    | cons x xs ih =>
      cases s with
      | nil => simp [ble, blt] at hlo
      | cons y ys =>
        simp only [List.cons_append, ble, blt, Bool.not_eq_true', Bool.or_eq_false_iff, Bool.and_eq_false_iff,
          decide_eq_false_iff_not, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hlo hhi
        have hxy : y = x := by
          rcases hhi with h | ⟨h, _⟩
          · omega
          · exact h
        subst hxy
        have hlo' : ble (xs ++ [a]) ys = true := by
          rcases hlo with ⟨_, h | h⟩
          · simp at h
          · simp [ble, h]
        have hhi' : blt ys (xs ++ [a + 1]) = true := by
          rcases hhi with h | ⟨_, h⟩
          · omega
          · exact h
        obtain ⟨t, ht⟩ := ih ys hlo' hhi'
        exact ⟨t, by simp [← ht]⟩
  · intro h
    exact ⟨ble_of_prefix h, blt_succ_of_prefix h⟩

/-- The folder range of `StoreSchema.dirIDsUnderFolder`, as SQLite evaluates it. -/
theorem folder_range (p s : Path) :
    (ble (p ++ [slash]) s = true ∧ blt s (p ++ [zero]) = true) ↔ (p ++ [slash]) <+: s :=
  range_iff_prefix p s slash

end Omni
