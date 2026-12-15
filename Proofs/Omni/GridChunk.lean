/-
The grid cut of a text into chunks (Sources/OmniKit/Indexer.swift, Indexer.chunk, the loop at
lines 5631-5639 with `step` at 5616; reached with OMNI_CDC=0 and for every older index's keys).

INVARIANT. The pieces cover the text, piece k is Characters `[k * step, min(k * step + limit,
total))` with `step = max(1, limit - chunkOverlap)`, the last piece ends at the end, and the
loop ends.

Proved, for `0 <= chunkOverlap` and `limit >= 1` (then `1 <= step <= limit`):
  `pieces_cover`  every Character of the text is in a piece;
  `pieces_last`   a non-empty text has a last piece and it ends at the end of the text;
  `pieces_shape`  every piece starts at a multiple of `step` and is `limit` long or runs to
                  the end;
Proved for every overlap:
  `grid_fuel`     the loop ends: `total - startOff` rounds are enough, more change nothing.
Refuted for a negative overlap (`chunkOverlap` is a public var with no guard, line 942):
  `negative_overlap_loses`  limit 200, overlap -100, 500 Characters: `step` is 300, the pieces
                            are 0..<200 and 300..<500, and Characters 200..<300 are in neither.

How the model maps to the Swift. The text is its length in Characters, `total`. A String.Index
is its Character offset; `text.index(i, offsetBy: d, limitedBy: text.endIndex) ?? text.endIndex`
is `min(i + d, total)`. The loop carries both `startIdx` (clamped) and `startOff` (not clamped),
as the Swift does. A piece is the pair of its bounds. `limit` is Nat and `chunkOverlap` Int.
Each loop takes a count of rounds first. Not modelled: the locator, and `OpaqueText.filter`,
which afterwards leaves out pieces that are machine payload (coverage here is before it). The
branch for `totalCount <= limit` and the content-defined cut are other code.
-/
namespace Omni.GridChunk

/-- A piece: Characters `lo ..< hi` of the text. -/
abbrev Piece := Nat × Nat

/-- `max(1, limit - chunkOverlap)` -/
def step (limit : Nat) (overlap : Int) : Nat := (max 1 ((limit : Int) - overlap)).toNat

/-- The `while startOff < totalCount` loop: `idx` is `startIdx` as an offset, `off` is
`startOff`. At most `f` rounds. -/
def grid (limit stp total : Nat) : Nat → Nat → Nat → List Piece
  | 0, _, _ => []
  | f + 1, idx, off =>
    if off < total then
      (idx, min (idx + limit) total) ::
        (if min (idx + limit) total = total then []
         else grid limit stp total f (min (idx + stp) total) (off + stp))
    else []

/-- The pieces of a text of `total` Characters. -/
def pieces (limit : Nat) (overlap : Int) (total : Nat) : List Piece :=
  grid limit (step limit overlap) total total 0 0

theorem step_pos (limit : Nat) (overlap : Int) : 1 ≤ step limit overlap := by
  unfold step; omega

/-- With an overlap of 0 or more the step is at most a piece. -/
theorem step_le {limit : Nat} {overlap : Int} (hl : 1 ≤ limit) (ho : 0 ≤ overlap) :
    step limit overlap ≤ limit := by
  unfold step; omega

theorem grid_done (limit stp total f idx off : Nat) (h : ¬ off < total) :
    grid limit stp total f idx off = [] := by
  cases f with
  | zero => rfl
  | succ f => rw [grid, ite_eq_right h]

theorem grid_step (limit stp total f idx off : Nat) (h : off < total) :
    grid limit stp total (f + 1) idx off = (idx, min (idx + limit) total) ::
      (if min (idx + limit) total = total then []
       else grid limit stp total f (min (idx + stp) total) (off + stp)) := by
  rw [grid, ite_eq_left h]

private theorem getLast?_cons_of_some {α : Type} (a : α) {l : List α} {t : α} (h : l.getLast? = some t) :
    (a :: l).getLast? = some t := by
  cases l with
  | nil => simp at h
  | cons b l => simpa using h

/-- With `1 <= stp <= limit`, from an offset inside the text: everything from there on is
covered, the last piece ends at the end, and each piece starts a whole number of steps on and
is `limit` long or runs to the end. -/
theorem grid_spec (limit stp total : Nat) (h1 : 1 ≤ stp) (h2 : stp ≤ limit) :
    ∀ (f off : Nat), total - off ≤ f → off < total →
      (∀ i, off ≤ i → i < total → ∃ t ∈ grid limit stp total f off off, t.1 ≤ i ∧ i < t.2)
        ∧ (∃ t, (grid limit stp total f off off).getLast? = some t ∧ t.2 = total)
        ∧ (∀ t ∈ grid limit stp total f off off,
            t.2 = min (t.1 + limit) total ∧ ∃ j, t.1 = off + j * stp) := by
  intro f
  induction f with
  | zero => intro off hf hlt; omega
  | succ f ih =>
    intro off hf hlt
    rw [grid_step _ _ _ _ _ _ hlt]
    by_cases hend : min (off + limit) total = total
    · rw [ite_eq_left hend]
      refine ⟨fun i hi1 hi2 => ⟨_, List.mem_singleton.mpr rfl, hi1, ?_⟩, ⟨_, rfl, hend⟩, ?_⟩
      · show i < min (off + limit) total
        omega
      · intro t ht
        rw [List.mem_singleton.mp ht]
        exact ⟨rfl, 0, by show off = off + 0 * stp; omega⟩
    · rw [ite_eq_right hend]
      have e : min (off + stp) total = off + stp := by omega
      rw [e]
      obtain ⟨c1, c2, c3⟩ := ih (off + stp) (by omega) (by omega)
      refine ⟨?_, ?_, ?_⟩
      · intro i hi1 hi2
        by_cases hi : i < off + limit
        · refine ⟨_, List.mem_cons.mpr (Or.inl rfl), hi1, ?_⟩
          show i < min (off + limit) total
          omega
        · obtain ⟨t, ht, h⟩ := c1 i (by omega) hi2
          exact ⟨t, List.mem_cons.mpr (Or.inr ht), h⟩
      · obtain ⟨t, ht, h⟩ := c2
        exact ⟨t, getLast?_cons_of_some _ ht, h⟩
      · intro t ht
        rcases List.mem_cons.mp ht with e' | ht
        · rw [e']
          exact ⟨rfl, 0, by show off = off + 0 * stp; omega⟩
        · obtain ⟨g1, j, g2⟩ := c3 t ht
          exact ⟨g1, j + 1, by rw [Nat.add_mul, Nat.one_mul]; omega⟩

/-- THE LOOP ENDS, whatever the overlap: `total - startOff` rounds are enough, with more the
result is the same. -/
theorem grid_fuel (limit stp total : Nat) (h1 : 1 ≤ stp) :
    ∀ (f g idx off : Nat), total - off ≤ f → total - off ≤ g →
      grid limit stp total f idx off = grid limit stp total g idx off := by
  intro f
  induction f with
  | zero =>
    intro g idx off hf _
    have h : ¬ off < total := by omega
    rw [grid_done _ _ _ _ _ _ h, grid_done _ _ _ _ _ _ h]
  | succ f ih =>
    intro g idx off hf hg
    by_cases hlt : off < total
    · cases g with
      | zero => omega
      | succ g =>
        rw [grid_step _ _ _ _ _ _ hlt, grid_step _ _ _ _ _ _ hlt,
          ih g (min (idx + stp) total) (off + stp) (by omega) (by omega)]
    · rw [grid_done _ _ _ _ _ _ hlt, grid_done _ _ _ _ _ _ hlt]

/-! ### With an overlap of 0 or more -/

/-- COVER. Every Character is in a piece. -/
theorem pieces_cover {limit : Nat} {overlap : Int} (total : Nat) (hl : 1 ≤ limit) (ho : 0 ≤ overlap)
    (i : Nat) (hi : i < total) : ∃ t ∈ pieces limit overlap total, t.1 ≤ i ∧ i < t.2 :=
  (grid_spec limit _ total (step_pos limit overlap) (step_le hl ho) total 0 (by omega) (by omega)).1
    i (Nat.zero_le _) hi

/-- THE LAST PIECE ENDS AT THE END. -/
theorem pieces_last {limit : Nat} {overlap : Int} (total : Nat) (hl : 1 ≤ limit) (ho : 0 ≤ overlap)
    (ht : 0 < total) : ∃ t, (pieces limit overlap total).getLast? = some t ∧ t.2 = total :=
  (grid_spec limit _ total (step_pos limit overlap) (step_le hl ho) total 0 (by omega) (by omega)).2.1

/-- THE GRID. Every piece starts at a multiple of `step` and is `limit` long or runs to the end;
so consecutive pieces share `limit - step` Characters. -/
theorem pieces_shape {limit : Nat} {overlap : Int} (total : Nat) (hl : 1 ≤ limit) (ho : 0 ≤ overlap)
    (ht : 0 < total) : ∀ t ∈ pieces limit overlap total,
      t.2 = min (t.1 + limit) total ∧ ∃ j, t.1 = j * step limit overlap := by
  intro t hm
  obtain ⟨g1, j, g2⟩ := (grid_spec limit _ total (step_pos limit overlap) (step_le hl ho) total 0
    (by omega) (by omega)).2.2 t hm
  exact ⟨g1, j, by omega⟩

/-! ### A negative overlap, refuted -/

/-- Limit 200, overlap -100, 500 Characters: the step is 300, past the end of a piece, and
Characters 200..<300 are in no piece. -/
theorem negative_overlap_loses :
    step 200 (-100) = 300 ∧ pieces 200 (-100) 500 = [(0, 200), (300, 500)] := by
  decide

end Omni.GridChunk
