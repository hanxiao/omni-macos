/-
Packing several units into one answer under a cap (Sources/OmniKit/Passages.swift,
TextSlice.read: the page loop of a PDF at lines 699-705, the row loop of a sheet at 738-744, the
page loop of a deck or workbook at 751-757, the line loop of a text file at 778-784).

INVARIANT. One call returns at least one whole unit; a call that returns several never returns
more than `cap` characters ("Slices of several units never exceed `cap`", line 690); the units
returned are the next ones in order, so a reader following `next` gets every unit once.

Proved, for the loops as they are now (`counted = true`: the separator is part of the admission
test, `text.count + s.count + k > cap`):
  `read_takes_one`        a call on a non-empty list takes at least one unit, and no more than
                          there are;
  `read_several_le_cap`   a call that takes two or more units returns at most `cap` characters;
  `read_text`             the text is the first units taken, in order, with their separators:
                          nothing skipped, nothing reordered;
  `calls_partition`       following `next`, the calls' counts are each at least one and add up to
                          the number of units: every unit is read once.
Refuted, for the page loops before the fix (`counted = false`: `text.count + s.count > cap`):
  `old_exceeds_cap`       cap 10, two pages of 5 characters: both are taken and the text is
                          5 + 2 + 5 = 12 characters. The loop as it is now takes one.

How the model maps to the Swift. A unit (a page, a row, a line) is its length in Characters; the
text is its length. `k` is the separator's length (2 for pages, "\n\n"; 1 for rows and lines).
`pre` is what the text holds before the first unit and its separator: 0 for pages and lines; for
rows the sheet's name, the header when it is shown, and the first row's line break. `read`
returns (text.count, units taken); `last` in the Swift is `first + taken - 1`, and `next` is the
unit after `last`. Not modelled: `capped(text, unitCap)`, which cuts a single over-long unit;
`largeTextLines` (files over 2 MB), which counts bytes against the cap; how rows are found by
`firstIndex { $0.row >= from }`, which needs `sheet.rows` in ascending order.
-/
namespace Omni.PagePack

/-- The rounds after the first unit. `len` is `text.count` on entry, the list is the units still
ahead. Result: the final `text.count` and how many more units were taken. A round is
`if text.count + s.count + k > cap { break }; text += sep + s; last = p; if text.count >= cap
{ break }`; the closing test of one round is the opening test of the next here. -/
def more (counted : Bool) (k cap : Nat) : Nat → List Nat → Nat × Nat
  | len, [] => (len, 0)
  | len, s :: rest =>
    if cap ≤ len then (len, 0)
    else if cap < len + s + (if counted then k else 0) then (len, 0)
    else ((more counted k cap (len + k + s) rest).1, (more counted k cap (len + k + s) rest).2 + 1)

/-- One call, from the unit asked for on: the first unit is taken whatever its length, then
`more`. Result: (text.count, units taken). -/
def read (counted : Bool) (k cap pre : Nat) : List Nat → Nat × Nat
  | [] => (pre, 0)
  | s :: rest => ((more counted k cap (pre + s) rest).1, (more counted k cap (pre + s) rest).2 + 1)

/-- The characters a run of units adds, each behind its separator. -/
def added (k : Nat) : List Nat → Nat
  | [] => 0
  | s :: rest => k + s + added k rest

/-- Following `next`: each call starts at the unit after the last one the call before it took.
The counts of units the calls take, at most `f` calls. -/
def calls (counted : Bool) (k cap pre : Nat) : Nat → List Nat → List Nat
  | 0, _ => []
  | _ + 1, [] => []
  | f + 1, s :: rest =>
    (read counted k cap pre (s :: rest)).2 ::
      calls counted k cap pre f ((s :: rest).drop (read counted k cap pre (s :: rest)).2)

/-! ### What one call takes -/

/-- The further units taken are the first ones ahead, and the text grew by exactly them. -/
theorem more_prefix (counted : Bool) (k cap : Nat) : ∀ (rest : List Nat) (len : Nat),
    (more counted k cap len rest).2 ≤ rest.length
      ∧ (more counted k cap len rest).1 = len + added k (rest.take (more counted k cap len rest).2) := by
  intro rest
  induction rest with
  | nil => intro len; exact ⟨Nat.le_refl _, rfl⟩
  | cons s rest ih =>
    intro len
    rw [more]
    by_cases h1 : cap ≤ len
    · rw [ite_eq_left h1]; exact ⟨Nat.zero_le _, rfl⟩
    · rw [ite_eq_right h1]
      by_cases h2 : cap < len + s + (if counted then k else 0)
      · rw [ite_eq_left h2]; exact ⟨Nat.zero_le _, rfl⟩
      · rw [ite_eq_right h2]
        obtain ⟨i1, i2⟩ := ih (len + k + s)
        refine ⟨?_, ?_⟩
        · show (more counted k cap (len + k + s) rest).2 + 1 ≤ rest.length + 1
          omega
        · show (more counted k cap (len + k + s) rest).1
            = len + (k + s + added k (rest.take (more counted k cap (len + k + s) rest).2))
          omega

/-- With the separator counted, a text within the cap stays within it. -/
theorem more_le_cap (k cap : Nat) : ∀ (rest : List Nat) (len : Nat), len ≤ cap →
    (more true k cap len rest).1 ≤ cap := by
  intro rest
  induction rest with
  | nil => intro len h; exact h
  | cons s rest ih =>
    intro len h
    rw [more]
    by_cases h1 : cap ≤ len
    · rw [ite_eq_left h1]; exact h
    · rw [ite_eq_right h1]
      by_cases h2 : cap < len + s + (if true = true then k else 0)
      · rw [ite_eq_left h2]; exact h
      · rw [ite_eq_right h2]
        exact ih (len + k + s) (by simp at h2; omega)

/-- With the separator counted, once a further unit is taken the text is within the cap. -/
theorem more_taken_le_cap (k cap : Nat) (rest : List Nat) (len : Nat)
    (h : 1 ≤ (more true k cap len rest).2) : (more true k cap len rest).1 ≤ cap := by
  cases rest with
  | nil => exact absurd h (Nat.not_succ_le_zero 0)
  | cons s rest =>
    rw [more] at h ⊢
    by_cases h1 : cap ≤ len
    · rw [ite_eq_left h1] at h; exact absurd h (Nat.not_succ_le_zero 0)
    · rw [ite_eq_right h1] at h ⊢
      by_cases h2 : cap < len + s + (if true = true then k else 0)
      · rw [ite_eq_left h2] at h; exact absurd h (Nat.not_succ_le_zero 0)
      · rw [ite_eq_right h2]
        exact more_le_cap k cap rest (len + k + s) (by simp at h2; omega)

/-- AT LEAST ONE. A call on a non-empty list of units takes at least one, and no more than there
are. Either admission test. -/
theorem read_takes_one (counted : Bool) (k cap pre : Nat) (units : List Nat) (h : units ≠ []) :
    1 ≤ (read counted k cap pre units).2 ∧ (read counted k cap pre units).2 ≤ units.length := by
  cases units with
  | nil => exact absurd rfl h
  | cons s rest =>
    have := (more_prefix counted k cap rest (pre + s)).1
    show 1 ≤ (more counted k cap (pre + s) rest).2 + 1
      ∧ (more counted k cap (pre + s) rest).2 + 1 ≤ rest.length + 1
    omega

/-- A PREFIX. The text of a call is `pre`, the first unit, and the next units taken with their
separators, in order. Either admission test. -/
theorem read_text (counted : Bool) (k cap pre s : Nat) (rest : List Nat) :
    (read counted k cap pre (s :: rest)).1
      = pre + s + added k (rest.take ((read counted k cap pre (s :: rest)).2 - 1)) :=
  (more_prefix counted k cap rest (pre + s)).2

/-- UNDER THE CAP. With the separator counted, a call that takes two or more units returns at
most `cap` characters. -/
theorem read_several_le_cap (k cap pre : Nat) (units : List Nat)
    (h : 2 ≤ (read true k cap pre units).2) : (read true k cap pre units).1 ≤ cap := by
  cases units with
  | nil => exact absurd h (Nat.not_succ_le_zero 1)
  | cons s rest =>
    have h' : 1 ≤ (more true k cap (pre + s) rest).2 := by
      have : 2 ≤ (more true k cap (pre + s) rest).2 + 1 := h
      omega
    exact more_taken_le_cap k cap rest (pre + s) h'

/-! ### Following `next` -/

/-- EVERY UNIT ONCE. The calls made by following `next` each take at least one unit and together
take exactly the units there are; as each call takes the first units ahead of it (`read_text`),
they read the units in order, each once. `units.length` calls are enough. Either admission test. -/
theorem calls_partition (counted : Bool) (k cap pre : Nat) : ∀ (f : Nat) (units : List Nat),
    units.length ≤ f →
      (calls counted k cap pre f units).sum = units.length
        ∧ ∀ m ∈ calls counted k cap pre f units, 1 ≤ m := by
  intro f
  induction f with
  | zero =>
    intro units h
    cases units with
    | nil => exact ⟨rfl, fun m hm => by simp [calls] at hm⟩
    | cons s rest => simp at h
  | succ f ih =>
    intro units h
    cases units with
    | nil => exact ⟨rfl, fun m hm => by simp [calls] at hm⟩
    | cons s rest =>
      have hr := read_takes_one counted k cap pre (s :: rest) (by simp)
      have hd : ((s :: rest).drop (read counted k cap pre (s :: rest)).2).length ≤ f := by
        rw [List.length_drop]
        simp only [List.length_cons] at h hr ⊢
        omega
      obtain ⟨i1, i2⟩ := ih _ hd
      rw [calls]
      refine ⟨?_, ?_⟩
      · rw [List.sum_cons, i1, List.length_drop]
        simp only [List.length_cons] at hr ⊢
        omega
      · intro m hm
        rcases List.mem_cons.mp hm with e | hm
        · rw [e]; exact hr.1
        · exact i2 m hm

/-! ### The page loops before the fix, refuted -/

/-- Cap 10 and two pages of 5 characters. The old test, 5 + 5 > 10, lets the second page in and
the text is 5 + 2 + 5 = 12 characters over two pages. Counting the separator, 5 + 5 + 2 > 10
stops at one page. -/
theorem old_exceeds_cap :
    read false 2 10 0 [5, 5] = (12, 2) ∧ read true 2 10 0 [5, 5] = (5, 1) := by
  decide

end Omni.PagePack
