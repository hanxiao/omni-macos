/-
The two-pointer plan of the tail reclaim (Sources/OmniKit/VectorStore.swift:
`relocateTailSliceLocked`, cut by `finishTailReclaimLocked`; invariant 8 of the store inventory).

INVARIANT. When the plan has no move left, every hole is at or above `keep = n - holes.count`,
so `flat16.truncate(toElements: keep * dim)` cuts off holes and nothing else. A live position at
or above `keep` would be a vector cut out of the file.

Proved here, for every n and every strictly ascending hole list (no bound on either):
  `holes_at_or_above_keep`  after all the plan's moves every hole is at or above n - holes.count;
  `moves_valid`             each move takes a position that is not a hole, below n, into a hole
                            below it.
Nothing is refuted. NOT PROVED: that the number of holes is unchanged by the moves (each takes one
hole away and makes one; `moves_valid` gives the two facts it rests on, the count itself is not
formalised), and nothing about the bytes, the SQL or the row tables a move rewrites.

HOW THE MODEL MAPS TO THE SWIFT.
- `plan.holes` is `vecHoles.sorted()`: a strictly ascending list `H`. `plan.next` is the part of
  the list still to come (`rest`).
- `b` IS `plan.top + 1`, so the model stays in the naturals (`top` starts at n - 1, which is -1
  for an empty file). `top > dst` reads `dst + 1 < b`.
- `vecHoles.contains(top)` reads the LIVE hole set in the Swift and the set at plan time here.
  They agree where the loop asks: every position a move has filled is below the current `dst`,
  every position a move has emptied is above the current `top`. This is argued, not proved.
- SLICES ARE NOT MODELLED. `maxMoves` only cuts the same sequence of pairs into transactions: the
  plan keeps `next` and `top` between them, and a call returns 0 exactly when `plan` here is
  empty. Any other write drops the plan, and the next call starts this model again from the hole
  set of that moment.
-/
namespace Omni.TailPlan

/-! ### Counting the holes at or above a position -/

def above (b : Nat) : List Nat → Nat
  | [] => 0
  | h :: hs => (if b ≤ h then 1 else 0) + above b hs

theorem above_append (b : Nat) (l1 l2 : List Nat) : above b (l1 ++ l2) = above b l1 + above b l2 := by
  induction l1 with
  | nil => simp [above]
  | cons h t ih =>
    simp only [List.cons_append, above, ih]
    omega

theorem above_le_length (b : Nat) (l : List Nat) : above b l ≤ l.length := by
  induction l with
  | nil => simp [above]
  | cons h t ih =>
    simp only [above, List.length_cons]
    split <;> omega

theorem above_eq_zero {b : Nat} {l : List Nat} (h : ∀ x ∈ l, x < b) : above b l = 0 := by
  induction l with
  | nil => rfl
  | cons y t ih =>
    have hy := h y (by simp)
    have ht := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
    simp only [above, ht]
    split <;> omega

theorem above_mono (b : Nat) (l : List Nat) : above (b + 1) l ≤ above b l := by
  induction l with
  | nil => simp [above]
  | cons h t ih =>
    simp only [above]
    split <;> split <;> omega

/-- A hole at `x` is counted from `x` and not from `x + 1`. -/
theorem above_mem {x : Nat} {l : List Nat} (hx : x ∈ l) : above (x + 1) l + 1 ≤ above x l := by
  induction l with
  | nil => cases hx
  | cons h t ih =>
    simp only [above]
    rcases List.mem_cons.mp hx with e | hm
    · have := above_mono x t
      subst e
      split <;> split <;> omega
    · have := ih hm
      split <;> split <;> omega

theorem above_bound {H lo hi : List Nat} {b : Nat} (hH : H = lo ++ hi) (hlo : ∀ x ∈ lo, x < b) :
    above b H ≤ hi.length := by
  rw [hH, above_append, above_eq_zero hlo]
  have := above_le_length b hi
  omega

/-! ### The plan -/

/-- `while plan.top > dst, vecHoles.contains(Int32(plan.top)) { plan.top -= 1 }`, on `b = top + 1`. -/
def skip (H : List Nat) (dst : Nat) : Nat → Nat
  | 0 => 0
  | b + 1 => if dst < b ∧ b ∈ H then skip H dst b else b + 1

/-- The loop of `relocateTailSliceLocked` over the holes still to come, as (src, dst) pairs:
```
let dst = Int(plan.holes[plan.next])
while plan.top > dst, vecHoles.contains(Int32(plan.top)) { plan.top -= 1 }
guard plan.top > dst else { break }
pairs.append((Int32(plan.top), Int32(dst)))
plan.next += 1; plan.top -= 1
``` -/
def plan (H : List Nat) : List Nat → Nat → List (Nat × Nat)
  | [], _ => []
  | dst :: rest, b =>
    if dst + 1 < skip H dst b then (skip H dst b - 1, dst) :: plan H rest (skip H dst b - 1) else []

/-- The hole set after the moves: `vecHoles.remove(pr.dst); vecHoles.insert(pr.src)` for each. -/
def finalHoles (H : List Nat) (pairs : List (Nat × Nat)) : List Nat :=
  H.filter (fun h => !(pairs.map Prod.snd).contains h) ++ pairs.map Prod.fst

theorem skip_succ_pos {H : List Nat} {dst b : Nat} (hc : dst < b ∧ b ∈ H) :
    skip H dst (b + 1) = skip H dst b := by
  show (if dst < b ∧ b ∈ H then skip H dst b else b + 1) = skip H dst b
  split
  · rfl
  · rename_i h; exact absurd hc h

theorem skip_succ_neg {H : List Nat} {dst b : Nat} (hc : ¬ (dst < b ∧ b ∈ H)) :
    skip H dst (b + 1) = b + 1 := by
  show (if dst < b ∧ b ∈ H then skip H dst b else b + 1) = b + 1
  split
  · rename_i h; exact absurd h hc
  · rfl

theorem skip_le (H : List Nat) (dst b : Nat) : skip H dst b ≤ b := by
  induction b with
  | zero => exact Nat.le_refl 0
  | succ b ih =>
    by_cases hc : dst < b ∧ b ∈ H
    · rw [skip_succ_pos hc]; omega
    · rw [skip_succ_neg hc]; omega

/-- The inner loop leaves `top` alone or stops above `dst`. -/
theorem skip_eq_or_gt (H : List Nat) (dst b : Nat) : skip H dst b = b ∨ dst < skip H dst b := by
  induction b with
  | zero => exact Or.inl rfl
  | succ b ih =>
    by_cases hc : dst < b ∧ b ∈ H
    · rw [skip_succ_pos hc]
      rcases ih with e | g
      · rw [e]; exact Or.inr hc.1
      · exact Or.inr g
    · rw [skip_succ_neg hc]; exact Or.inl rfl

/-- Where the inner loop stops above `dst`, `top` is not a hole. -/
theorem skip_not_hole (H : List Nat) (dst b : Nat) (h : dst + 1 < skip H dst b) : skip H dst b - 1 ∉ H := by
  induction b with
  | zero => exact absurd h (by show ¬ dst + 1 < 0; omega)
  | succ b ih =>
    by_cases hc : dst < b ∧ b ∈ H
    · rw [skip_succ_pos hc] at h ⊢
      exact ih h
    · rw [skip_succ_neg hc] at h ⊢
      intro hm
      exact hc ⟨by omega, by simpa using hm⟩

/-- The count the proof carries, through the inner loop: every position `top` steps over is a hole. -/
theorem skip_count (H : List Nat) (dst n c : Nat) : ∀ b, b ≤ n → n - b ≤ c + above b H →
    n - skip H dst b ≤ c + above (skip H dst b) H := by
  intro b
  induction b with
  | zero => intro _ h; exact h
  | succ b ih =>
    intro hb h
    by_cases hc : dst < b ∧ b ∈ H
    · rw [skip_succ_pos hc]
      have := above_mem hc.2
      exact ih (by omega) (by omega)
    · rw [skip_succ_neg hc]; exact h

theorem plan_cons_go {H rest : List Nat} {dst b : Nat} (h : dst + 1 < skip H dst b) :
    plan H (dst :: rest) b = (skip H dst b - 1, dst) :: plan H rest (skip H dst b - 1) := by
  show (if dst + 1 < skip H dst b then (skip H dst b - 1, dst) :: plan H rest (skip H dst b - 1) else [])
    = (skip H dst b - 1, dst) :: plan H rest (skip H dst b - 1)
  split
  · rfl
  · rename_i hn; exact absurd h hn

theorem plan_cons_stop {H rest : List Nat} {dst b : Nat} (h : ¬ dst + 1 < skip H dst b) :
    plan H (dst :: rest) b = [] := by
  show (if dst + 1 < skip H dst b then (skip H dst b - 1, dst) :: plan H rest (skip H dst b - 1) else [])
    = []
  split
  · rename_i hp; exact absurd hp h
  · rfl

/-- The loop's invariant. `used` are the holes already filled, `rest` those to come, `b = top + 1`.
Carried: every filled hole is below `b`, and the positions from `b` up number at most the moves
made plus the holes at or above `b`. -/
theorem plan_spec (H : List Nat) (n : Nat) (hs : H.Pairwise (· < ·)) :
    ∀ (rest used : List Nat) (b : Nat), H = used ++ rest → (∀ x ∈ used, x < b) → b ≤ n →
      n - b ≤ used.length + above b H →
      (∀ p ∈ plan H rest b, n - H.length ≤ p.1 ∧ p.1 ∉ H ∧ p.2 ∈ rest ∧ p.2 < p.1 ∧ p.1 < n) ∧
      (∀ h ∈ rest, h ∉ (plan H rest b).map Prod.snd → n - H.length ≤ h) := by
  intro rest
  induction rest with
  | nil =>
    intro used b _ _ _ _
    exact ⟨fun p hp => by simp [plan] at hp, fun h hh => by cases hh⟩
  | cons dst rest ih =>
    intro used b hH hu hb hc
    have hs' : (used ++ dst :: rest).Pairwise (· < ·) := hH ▸ hs
    have hsplit := List.pairwise_append.mp hs'
    have hlt_used : ∀ x ∈ used, x < dst := fun x hx => hsplit.2.2 x hx dst (by simp)
    have hrest : ∀ y ∈ rest, dst < y := (List.pairwise_cons.mp hsplit.2.1).1
    have hlen : H.length = used.length + (rest.length + 1) := by rw [hH]; simp
    have hb' := skip_le H dst b
    have hc' := skip_count H dst n used.length b hb hc
    have hu' : ∀ x ∈ used, x < skip H dst b := by
      intro x hx
      rcases skip_eq_or_gt H dst b with e | g
      · rw [e]; exact hu x hx
      · exact Nat.lt_trans (hlt_used x hx) g
    have hH2 : H = (used ++ [dst]) ++ rest := by rw [hH]; simp
    by_cases hgo : dst + 1 < skip H dst b
    · rw [plan_cons_go hgo]
      have hu2 : ∀ x ∈ used ++ [dst], x < skip H dst b := by
        intro x hx
        rcases List.mem_append.mp hx with hx | hx
        · exact hu' x hx
        · have e : x = dst := by simpa using hx
          rw [e]; omega
      have hB := above_bound hH2 hu2
      have hu3 : ∀ x ∈ used ++ [dst], x < skip H dst b - 1 := by
        intro x hx
        rcases List.mem_append.mp hx with hx | hx
        · have := hlt_used x hx; omega
        · have e : x = dst := by simpa using hx
          rw [e]; omega
      have hm := above_mono (skip H dst b - 1) H
      have e1 : skip H dst b - 1 + 1 = skip H dst b := by omega
      rw [e1] at hm
      have hc3 : n - (skip H dst b - 1) ≤ (used ++ [dst]).length + above (skip H dst b - 1) H := by
        simp only [List.length_append, List.length_cons, List.length_nil]
        omega
      obtain ⟨i1, i2⟩ := ih (used ++ [dst]) (skip H dst b - 1) hH2 hu3 (by omega) hc3
      refine ⟨fun p hp => ?_, fun h hh hn => ?_⟩
      · rcases List.mem_cons.mp hp with e | hp
        · rw [e]
          refine ⟨?_, skip_not_hole H dst b hgo, by simp, ?_, ?_⟩
          · show n - H.length ≤ skip H dst b - 1
            omega
          · show dst < skip H dst b - 1
            omega
          · show skip H dst b - 1 < n
            omega
        · obtain ⟨a1, a2, a3, a4, a5⟩ := i1 p hp
          exact ⟨a1, a2, List.mem_cons_of_mem _ a3, a4, a5⟩
      · rcases List.mem_cons.mp hh with e | hh
        · exact absurd (by rw [e]; simp) hn
        · exact i2 h hh (fun hm' => hn (by
            simp only [List.map_cons, List.mem_cons]
            exact Or.inr hm'))
    · rw [plan_cons_stop hgo]
      refine ⟨fun p hp => (by cases hp), fun h hh _ => ?_⟩
      have hd : n - H.length ≤ dst := by
        by_cases hle : skip H dst b ≤ dst
        · have hB := above_bound hH hu'
          simp only [List.length_cons] at hB
          omega
        · have hu2 : ∀ x ∈ used ++ [dst], x < skip H dst b := by
            intro x hx
            rcases List.mem_append.mp hx with hx | hx
            · exact hu' x hx
            · have e : x = dst := by simpa using hx
              rw [e]; omega
          have hB := above_bound hH2 hu2
          omega
      rcases List.mem_cons.mp hh with e | hh
      · rw [e]; exact hd
      · have := hrest h hh
        omega

/-- AFTER THE PLAN IS EXHAUSTED EVERY HOLE IS AT OR ABOVE `keep = n - holes.count`. -/
theorem holes_at_or_above_keep (H : List Nat) (n : Nat) (hs : H.Pairwise (· < ·)) :
    ∀ h ∈ finalHoles H (plan H H n), n - H.length ≤ h := by
  obtain ⟨h1, h2⟩ := plan_spec H n hs H [] n (by simp) (by simp) (Nat.le_refl n) (by simp)
  intro h hh
  rcases List.mem_append.mp hh with hh | hh
  · obtain ⟨hm, hn⟩ := List.mem_filter.mp hh
    exact h2 h hm (by simpa using hn)
  · obtain ⟨p, hp, e⟩ := List.mem_map.mp hh
    rw [← e]
    exact (h1 p hp).1

/-- Each move takes a position that is not a hole, below n, into a hole below it. -/
theorem moves_valid (H : List Nat) (n : Nat) (hs : H.Pairwise (· < ·)) :
    ∀ p ∈ plan H H n, p.1 ∉ H ∧ p.2 ∈ H ∧ p.2 < p.1 ∧ p.1 < n := by
  obtain ⟨h1, _⟩ := plan_spec H n hs H [] n (by simp) (by simp) (Nat.le_refl n) (by simp)
  intro p hp
  obtain ⟨_, a2, a3, a4, a5⟩ := h1 p hp
  exact ⟨a2, a3, a4, a5⟩

/-- One run on concrete values: six positions, holes at 1, 3 and 5. One move, 4 into 1; the holes
are then 3, 5 and 4, and keep is 3. -/
theorem example_six :
    plan [1, 3, 5] [1, 3, 5] 6 = [(4, 1)] ∧ finalHoles [1, 3, 5] (plan [1, 3, 5] [1, 3, 5] 6) = [3, 5, 4] := by
  decide

end Omni.TailPlan
