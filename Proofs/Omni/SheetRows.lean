/-
A sheet cut by rows (Sources/OmniKit/Indexer.swift, Indexer.documentPieces, the row loop and
`flush` at lines 5517-5537).

INVARIANT. For a page with rows, the ranges `flush` emits and the long rows cut alone partition
the row indices `0 ..< page.rows.count`, in order: every row is in exactly one of them. A row in
none would never be found. A piece of whole rows is at most `head.count + limit` Characters as
the loop counts them.

Proved:
  `pieces_partition`  the pieces are back to back from row 0 to the last row, none empty
                      (`Tiles`); `Tiles.cover` reads that as every row index held by a piece;
  `pieces_sizes`      every flushed piece has a counted size of at most `head + limit`. This
                      rests on the fact the code never states: whenever `start == i` the running
                      `size` is `head.count` (a `flush` that emits nothing does not reset it).
Nothing is refuted here.

How the model maps to the Swift. A row is the number `n` the loop computes for it: 0 for a row
whose `.row` is the header's, else `line(row).count + 1`. `head` is `head.count`. The state is
`i`, `start`, `size` as in the Swift. `flush(end)` is `flush`: it emits a piece and resets
`start` and `size` only when `end > start`. A piece is `rows lo hi size` for a flushed range
`page.rows[lo ..< hi]` with the `size` counted when it was flushed, or `long i` for row `i`
handed to `chunk` alone. Not modelled: the texts themselves (that the counted size is the piece's
length needs every row numbered like the header to be at the front of its range, where
`drop(while:)` removes it), the header cut at `limit / 2` and, since 2026-12-14, the pieces of a header
longer than that, which go out once before this loop starts and change nothing in it, the locators (`rows.first!` is safe:
a flushed range is not empty), and how `chunk` cuts a long row.
-/
namespace Omni.SheetRows

inductive Piece where
  /-- `page.rows[lo ..< hi]` flushed as one piece, `size` Characters by the loop's count. -/
  | rows (lo hi size : Nat)
  /-- Row `i`, longer than a piece, cut alone. -/
  | long (i : Nat)
  deriving DecidableEq, Repr

/-- `flush(e)`: the piece emitted, then `start` and `size` after it. -/
def flush (head e start size : Nat) : List Piece × Nat × Nat :=
  if start < e then ([Piece.rows start e size], e, head) else ([], start, size)

/-- `for (i, row) in page.rows.enumerated() { ... }; flush(page.rows.count)` over the rows still
ahead, with the loop's `i`, `start`, `size`. -/
def loop (limit head : Nat) : List Nat → Nat → Nat → Nat → List Piece
  | [], i, start, size => (flush head i start size).1
  | n :: rest, i, start, size =>
    if limit < n then
      (flush head i start size).1 ++
        Piece.long i :: loop limit head rest (i + 1) (i + 1) (flush head i start size).2.2
    else if limit < size + n then
      (flush head i start size).1 ++
        loop limit head rest (i + 1) (flush head i start size).2.1 ((flush head i start size).2.2 + n)
    else loop limit head rest (i + 1) start (size + n)

/-- The pieces of a page: `start = 0, size = head.count`. -/
def pieces (limit head : Nat) (rows : List Nat) : List Piece := loop limit head rows 0 0 head

/-- The pieces are back to back from row `a` to row `b`, and no flushed range is empty. -/
inductive Tiles : Nat → List Piece → Nat → Prop where
  | nil (a : Nat) : Tiles a [] a
  | rows {a hi b size : Nat} {rest : List Piece} :
      a < hi → Tiles hi rest b → Tiles a (Piece.rows a hi size :: rest) b
  | long {a b : Nat} {rest : List Piece} : Tiles (a + 1) rest b → Tiles a (Piece.long a :: rest) b

/-- Row `j` is in the piece. -/
def holds : Piece → Nat → Prop
  | Piece.rows lo hi _, j => lo ≤ j ∧ j < hi
  | Piece.long i, j => j = i

theorem Tiles.le {a b : Nat} {l : List Piece} (h : Tiles a l b) : a ≤ b := by
  induction h with
  | nil a => exact Nat.le_refl _
  | rows h1 _ ih => omega
  | long _ ih => omega

/-- Back to back from `a` to `b` means every row index in between is held by a piece. (And by
one only: the pieces follow one another without overlap, which is what `Tiles` says.) -/
theorem Tiles.cover {a b : Nat} {l : List Piece} (h : Tiles a l b) :
    ∀ j, a ≤ j → j < b → ∃ p ∈ l, holds p j := by
  induction h with
  | nil a => intro j h1 h2; omega
  | @rows a hi b size rest h1 _ ih =>
    intro j hj1 hj2
    by_cases hj : j < hi
    · exact ⟨_, List.mem_cons.mpr (Or.inl rfl), And.intro hj1 hj⟩
    · obtain ⟨p, hp, hh⟩ := ih j (by omega) hj2
      exact ⟨p, List.mem_cons.mpr (Or.inr hp), hh⟩
  | @long a b rest _ ih =>
    intro j hj1 hj2
    by_cases hj : j = a
    · exact ⟨_, List.mem_cons.mpr (Or.inl rfl), hj⟩
    · obtain ⟨p, hp, hh⟩ := ih j (by omega) hj2
      exact ⟨p, List.mem_cons.mpr (Or.inr hp), hh⟩

/-! ### `flush` -/

theorem flush_pos {head i start size : Nat} (hs : start < i) :
    flush head i start size = ([Piece.rows start i size], i, head) := by
  unfold flush; exact ite_eq_left hs

theorem flush_neg {head i start size : Nat} (hs : ¬ start < i) :
    flush head i start size = ([], start, size) := by
  unfold flush; exact ite_eq_right hs

/-- What `flush(i)` emits closes the gap from `start` to `i`. -/
theorem flush_tiles (head i start size : Nat) (h : start ≤ i) {rest : List Piece} {b : Nat}
    (hr : Tiles i rest b) : Tiles start ((flush head i start size).1 ++ rest) b := by
  by_cases hs : start < i
  · rw [flush_pos hs]; exact Tiles.rows hs hr
  · have e : start = i := by omega
    rw [flush_neg hs, e]; exact hr

/-- After `flush(i)`, `start` is `i`. -/
theorem flush_start (head i start size : Nat) (h : start ≤ i) : (flush head i start size).2.1 = i := by
  by_cases hs : start < i
  · rw [flush_pos hs]
  · rw [flush_neg hs]; show start = i; omega

/-- After `flush(i)`, `size` is `head.count`: it was reset, or nothing was pending and it already
was. -/
theorem flush_size (head i start size : Nat) (h : start ≤ i) (hz : start = i → size = head) :
    (flush head i start size).2.2 = head := by
  by_cases hs : start < i
  · rw [flush_pos hs]
  · rw [flush_neg hs]; exact hz (by omega)

theorem flush_mem {head i start size : Nat} {p : Piece} (h : p ∈ (flush head i start size).1) :
    p = Piece.rows start i size := by
  by_cases hs : start < i
  · rw [flush_pos hs] at h; exact List.mem_singleton.mp h
  · rw [flush_neg hs] at h; simp at h

/-! ### The loop -/

/-- From any `start <= i`, the pieces run back to back from `start` to the last row. -/
theorem loop_tiles (limit head : Nat) : ∀ (rows : List Nat) (i start size : Nat), start ≤ i →
    Tiles start (loop limit head rows i start size) (i + rows.length) := by
  intro rows
  induction rows with
  | nil =>
    intro i start size h
    rw [loop]
    have := flush_tiles head i start size h (Tiles.nil i)
    simpa using this
  | cons n rest ih =>
    intro i start size h
    have e : i + (n :: rest).length = i + 1 + rest.length := by
      simp only [List.length_cons]; omega
    rw [loop, e]
    by_cases h1 : limit < n
    · rw [ite_eq_left h1]
      exact flush_tiles head i start size h (Tiles.long (ih (i + 1) (i + 1) _ (Nat.le_refl _)))
    · rw [ite_eq_right h1]
      by_cases h2 : limit < size + n
      · rw [ite_eq_left h2, flush_start head i start size h]
        exact flush_tiles head i start size h (ih (i + 1) i _ (by omega))
      · rw [ite_eq_right h2]
        exact ih (i + 1) start _ (by omega)

/-- With `size <= head + limit`, and `size == head` whenever nothing is pending, every flushed
piece is counted at `head + limit` or less. -/
theorem loop_sizes (limit head : Nat) : ∀ (rows : List Nat) (i start size : Nat), start ≤ i →
    size ≤ head + limit → (start = i → size = head) →
    ∀ lo hi s, Piece.rows lo hi s ∈ loop limit head rows i start size → s ≤ head + limit := by
  intro rows
  induction rows with
  | nil =>
    intro i start size h hb hz lo hi s hm
    rw [loop] at hm
    have := flush_mem hm
    cases this
    exact hb
  | cons n rest ih =>
    intro i start size h hb hz lo hi s hm
    rw [loop] at hm
    by_cases h1 : limit < n
    · rw [ite_eq_left h1, flush_size head i start size h hz] at hm
      rcases List.mem_append.mp hm with hm | hm
      · have := flush_mem hm
        cases this
        exact hb
      · rcases List.mem_cons.mp hm with hm | hm
        · cases hm
        · exact ih (i + 1) (i + 1) head (Nat.le_refl _) (by omega) (fun _ => rfl) lo hi s hm
    · rw [ite_eq_right h1] at hm
      by_cases h2 : limit < size + n
      · rw [ite_eq_left h2, flush_start head i start size h, flush_size head i start size h hz] at hm
        rcases List.mem_append.mp hm with hm | hm
        · have := flush_mem hm
          cases this
          exact hb
        · exact ih (i + 1) i (head + n) (by omega) (by omega) (fun e => by omega) lo hi s hm
      · rw [ite_eq_right h2] at hm
        exact ih (i + 1) start (size + n) (by omega) (by omega) (fun e => by omega) lo hi s hm

/-! ### A page -/

/-- EVERY ROW IN ONE PIECE, IN ORDER. The flushed ranges and the long rows run back to back from
row 0 to the last row. -/
theorem pieces_partition (limit head : Nat) (rows : List Nat) :
    Tiles 0 (pieces limit head rows) rows.length := by
  have := loop_tiles limit head rows 0 0 head (Nat.le_refl _)
  rw [Nat.zero_add] at this
  exact this

/-- Every row index is held by a piece. -/
theorem pieces_cover (limit head : Nat) (rows : List Nat) (j : Nat) (hj : j < rows.length) :
    ∃ p ∈ pieces limit head rows, holds p j :=
  (pieces_partition limit head rows).cover j (Nat.zero_le _) hj

/-- A flushed piece is counted at `head + limit` or less. -/
theorem pieces_sizes (limit head : Nat) (rows : List Nat) :
    ∀ lo hi s, Piece.rows lo hi s ∈ pieces limit head rows → s ≤ head + limit :=
  loop_sizes limit head rows 0 0 head (Nat.le_refl _) (by omega) (fun _ => rfl)

/-- A page by hand: limit 10, a head of 3, rows of 0 (the header), 4, 4, 20 (longer than a
piece) and 4. Rows 0-1, row 2, the long row 3 alone, row 4. -/
theorem example_page :
    pieces 10 3 [0, 4, 4, 20, 4]
      = [Piece.rows 0 2 7, Piece.rows 2 3 7, Piece.long 3, Piece.rows 4 5 7] := by
  decide

end Omni.SheetRows
