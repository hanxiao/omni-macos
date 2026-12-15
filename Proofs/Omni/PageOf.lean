/-
The page a chunk is on (Sources/OmniKit/Indexer.swift, Indexer.pageOf, lines 2987-2998).

INVARIANT. `starts` holds each page's first Character offset, in page order. For a chunk at
`[from, to)` the result is a valid page index, the page holding most of the chunk, and the
first such page on a tie. "Page N" locators come from it, so a wrong answer opens a hit on the
wrong page.

Proved, for a non-empty, non-decreasing `starts`:
  `pageOf_best`    when `from < to`: the result is an index of `starts`, no page overlaps the
                   chunk more, and every page before it overlaps strictly less. `starts[0] <=
                   from` is not needed: a chunk that begins before the first page is handled too;
  `pageOf_valid`   when `from <= to`: the result is an index of `starts`;
  `pageOf_point`   when `from == to` (an empty chunk): the result is the last page that starts at
                   or before `from`, the page the point is on (page 0 when none does).
Refuted, as the statement was written (for `from <= to`):
  `point_not_first`  starts [0, 10], from = to = 15: every page overlaps by 0 and the result is
                     page 1, not the first of the tie. Harmless: it is the page holding the point.
  `empty_starts`     for an empty `starts` the result is 0, which is no index. Callers guard it.

How the model maps to the Swift. `starts` is a list of Int, `st` reads it (0 out of range, where
Swift traps; the search stays in `0 ..< count` by `bsearch_spec` and the second loop tests
`p < starts.count` first). `from` and `to` are `frm` and `upto`. The binary search and the second
loop each take a count of rounds first: `count - 1` and `count - first`, shown to be enough by
the two specs (`hi - lo` and `count - p` fall every round). The second loop is `scan`, over an
abstract loop test `go` and body value `len`; `pageOf` passes it the Swift's `p < starts.count,
starts[p] < to` and `hi - lo`. The overlap `ov` of a page is `len` or 0 when `len` is negative;
as in the Swift the last page runs to `to`. That `starts` really are the pages' offsets, and that
the callers' `from` is a true Character offset, is outside this file.
-/
namespace Omni.PageOf

/-- `starts[i]` -/
def st (starts : List Int) (i : Nat) : Int := starts.getD i 0

/-- `while lo < hi { let mid = (lo + hi + 1) / 2; if starts[mid] <= from { lo = mid } else
{ hi = mid - 1 } }`, at most `f` rounds; the result is `lo`. -/
def bsearch (s : Nat → Int) (frm : Int) : Nat → Nat → Nat → Nat
  | 0, lo, _ => lo
  | f + 1, lo, hi =>
    if lo < hi then
      if s ((lo + hi + 1) / 2) ≤ frm then bsearch s frm f ((lo + hi + 1) / 2) hi
      else bsearch s frm f lo ((lo + hi + 1) / 2 - 1)
    else lo

/-- `while go(p) { if len(p) > bestLen { best = p; bestLen = len(p) }; p += 1 }; return best`, at
most `f` rounds. -/
def scan (go : Nat → Bool) (len : Nat → Int) : Nat → Nat → Nat → Int → Nat
  | 0, _, best, _ => best
  | f + 1, p, best, bestLen =>
    if go p = true then
      if bestLen < len p then scan go len f (p + 1) p (len p) else scan go len f (p + 1) best bestLen
    else best

/-- `p + 1 < starts.count ? starts[p + 1] : to` -/
def nxt (starts : List Int) (upto : Int) (p : Nat) : Int :=
  if p + 1 < starts.length then st starts (p + 1) else upto

/-- `hi - lo` of the second loop's body: `min(to, next start) - max(from, starts[p])`. -/
def len (starts : List Int) (frm upto : Int) (p : Nat) : Int :=
  min upto (nxt starts upto p) - max frm (st starts p)

/-- The second loop's test: `p < starts.count, starts[p] < to`. -/
def go (starts : List Int) (upto : Int) (p : Nat) : Bool :=
  decide (p < starts.length) && decide (st starts p < upto)

/-- `first`: the last page whose start offset is at or before `from`. -/
def first (starts : List Int) (frm : Int) : Nat :=
  bsearch (st starts) frm (starts.length - 1) 0 (starts.length - 1)

/-- `Indexer.pageOf(starts, from:, to:)` -/
def pageOf (starts : List Int) (frm upto : Int) : Nat :=
  scan (go starts upto) (len starts frm upto) (starts.length - first starts frm)
    (first starts frm) (first starts frm) (-1)

/-- How many Characters of `[from, to)` page `p` holds. -/
def ov (starts : List Int) (frm upto : Int) (p : Nat) : Int := max 0 (len starts frm upto p)

/-- `starts` is non-decreasing. -/
def Mono (starts : List Int) : Prop := ∀ i j, i ≤ j → j < starts.length → st starts i ≤ st starts j

/-! ### The binary search -/

/-- On a non-decreasing `s`, with everything after `hi` already past `frm` and `lo` at or before
it (or 0), the search ends on the last index at or before `frm`, in `hi - lo` rounds. -/
theorem bsearch_spec (s : Nat → Int) (frm : Int) (cnt : Nat)
    (hmono : ∀ i j, i ≤ j → j < cnt → s i ≤ s j) :
    ∀ (f lo hi : Nat), hi - lo ≤ f → lo ≤ hi → hi < cnt →
      (∀ i, hi < i → i < cnt → frm < s i) → (s lo ≤ frm ∨ lo = 0) →
      lo ≤ bsearch s frm f lo hi ∧ bsearch s frm f lo hi ≤ hi
        ∧ (∀ i, bsearch s frm f lo hi < i → i < cnt → frm < s i)
        ∧ (s (bsearch s frm f lo hi) ≤ frm ∨ bsearch s frm f lo hi = 0) := by
  intro f
  induction f with
  | zero =>
    intro lo hi hf hle hc hab hlo
    have e : bsearch s frm 0 lo hi = lo := rfl
    rw [e]
    have hh : hi = lo := by omega
    rw [hh] at hab
    exact ⟨Nat.le_refl _, by omega, hab, hlo⟩
  | succ f ih =>
    intro lo hi hf hle hc hab hlo
    rw [bsearch]
    by_cases hlt : lo < hi
    · rw [ite_eq_left hlt]
      by_cases hm : s ((lo + hi + 1) / 2) ≤ frm
      · rw [ite_eq_left hm]
        obtain ⟨h1, h2, h3, h4⟩ := ih ((lo + hi + 1) / 2) hi (by omega) (by omega) hc hab (Or.inl hm)
        exact ⟨by omega, h2, h3, h4⟩
      · rw [ite_eq_right hm]
        have hab' : ∀ i, (lo + hi + 1) / 2 - 1 < i → i < cnt → frm < s i := by
          intro i hi1 hi2
          have := hmono ((lo + hi + 1) / 2) i (by omega) hi2
          omega
        obtain ⟨h1, h2, h3, h4⟩ := ih lo ((lo + hi + 1) / 2 - 1) (by omega) (by omega) (by omega) hab' hlo
        exact ⟨h1, by omega, h3, h4⟩
    · rw [ite_eq_right hlt]
      have hh : hi = lo := by omega
      rw [hh] at hab
      exact ⟨Nat.le_refl _, by omega, hab, hlo⟩

/-! ### The second loop -/

/-- Leaving the loop at `p`: `best` is the first page of the greatest `len` among those looked at. -/
theorem exit_ok (go : Nat → Bool) (len : Nat → Int) (a p best : Nat) (bestLen : Int)
    (hgo : go p = false) (hp : a ≤ p)
    (hvis : ∀ j, a ≤ j → j < p → go j = true)
    (h1 : ∀ q, a ≤ q → q < p → len q ≤ bestLen)
    (h2 : ∀ q, a ≤ q → q < best → len q < bestLen)
    (h3 : (p = a ∧ best = a ∧ bestLen = -1) ∨ (a ≤ best ∧ best < p ∧ bestLen = len best)) :
    (∀ q, a ≤ q → q < best → len q < len best)
      ∧ (∀ q, a ≤ q → (∀ j, a ≤ j → j ≤ q → go j = true) → len q ≤ len best)
      ∧ a ≤ best ∧ (best = a ∨ go best = true) ∧ (∀ j, a ≤ j → j < best → go j = true) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro q hq1 hq2
    rcases h3 with ⟨_, hb, _⟩ | ⟨_, _, hb⟩
    · omega
    · have := h2 q hq1 hq2; omega
  · intro q hq1 hq2
    have hqp : q < p := by
      by_cases h : q < p
      · exact h
      · have := hq2 p hp (by omega)
        rw [hgo] at this
        exact absurd this (by decide)
    rcases h3 with ⟨hpa, _, _⟩ | ⟨_, _, hb⟩
    · omega
    · have := h1 q hq1 hqp; omega
  · rcases h3 with ⟨_, hb, _⟩ | ⟨hb, _, _⟩ <;> omega
  · rcases h3 with ⟨_, hb, _⟩ | ⟨hb1, hb2, _⟩
    · exact Or.inl hb
    · exact Or.inr (hvis best hb1 hb2)
  · intro j hj1 hj2
    rcases h3 with ⟨_, hb, _⟩ | ⟨_, hb2, _⟩
    · omega
    · exact hvis j hj1 (by omega)

/-- The loop from page `a`: the result is the first page of the greatest `len` among the pages
looked at (those reached with the test true all the way), and `cnt - p` rounds are enough. -/
theorem scan_spec (go : Nat → Bool) (len : Nat → Int) (a cnt : Nat)
    (hcnt : ∀ q, go q = true → q < cnt) (hA : ∀ q, a ≤ q → go q = true → 0 ≤ len q) :
    ∀ (f p best : Nat) (bestLen : Int), cnt - p ≤ f → a ≤ p →
      (∀ j, a ≤ j → j < p → go j = true) →
      (∀ q, a ≤ q → q < p → len q ≤ bestLen) →
      (∀ q, a ≤ q → q < best → len q < bestLen) →
      ((p = a ∧ best = a ∧ bestLen = -1) ∨ (a ≤ best ∧ best < p ∧ bestLen = len best)) →
      (∀ q, a ≤ q → q < scan go len f p best bestLen → len q < len (scan go len f p best bestLen))
        ∧ (∀ q, a ≤ q → (∀ j, a ≤ j → j ≤ q → go j = true) →
            len q ≤ len (scan go len f p best bestLen))
        ∧ a ≤ scan go len f p best bestLen
        ∧ (scan go len f p best bestLen = a ∨ go (scan go len f p best bestLen) = true)
        ∧ (∀ j, a ≤ j → j < scan go len f p best bestLen → go j = true) := by
  intro f
  induction f with
  | zero =>
    intro p best bestLen hf hp hvis h1 h2 h3
    have hgo : go p = false := by
      cases h : go p with
      | false => rfl
      | true => have := hcnt p h; omega
    have e : scan go len 0 p best bestLen = best := rfl
    rw [e]
    exact exit_ok go len a p best bestLen hgo hp hvis h1 h2 h3
  | succ f ih =>
    intro p best bestLen hf hp hvis h1 h2 h3
    rw [scan]
    by_cases hgo : go p = true
    · rw [ite_eq_left hgo]
      have hpc := hcnt p hgo
      have hvis' : ∀ j, a ≤ j → j < p + 1 → go j = true := by
        intro j hj1 hj2
        by_cases hjp : j = p
        · rw [hjp]; exact hgo
        · exact hvis j hj1 (by omega)
      by_cases hbetter : bestLen < len p
      · rw [ite_eq_left hbetter]
        refine ih (p + 1) p (len p) (by omega) (by omega) hvis' ?_ ?_ (Or.inr ⟨hp, by omega, rfl⟩)
        · intro q hq1 hq2
          by_cases hqp : q = p
          · rw [hqp]; exact Int.le_refl _
          · have := h1 q hq1 (by omega); omega
        · intro q hq1 hq2
          have := h1 q hq1 hq2; omega
      · rw [ite_eq_right hbetter]
        refine ih (p + 1) best bestLen (by omega) (by omega) hvis' ?_ h2 ?_
        · intro q hq1 hq2
          by_cases hqp : q = p
          · rw [hqp]; omega
          · exact h1 q hq1 (by omega)
        · rcases h3 with ⟨hpa, hb, hl⟩ | ⟨hb1, hb2, hb3⟩
          · have := hA p hp hgo
            exfalso; omega
          · exact Or.inr ⟨hb1, by omega, hb3⟩
    · rw [ite_eq_right hgo]
      have hgo' : go p = false := by
        cases h : go p with
        | false => rfl
        | true => exact absurd h hgo
      exact exit_ok go len a p best bestLen hgo' hp hvis h1 h2 h3

/-! ### `pageOf` -/

theorem go_iff {starts : List Int} {upto : Int} {p : Nat} :
    go starts upto p = true ↔ p < starts.length ∧ st starts p < upto := by
  simp [go]

/-- A page looked at is looked at after every page from `first` to it: the starts do not fall. -/
theorem go_down {starts : List Int} {upto : Int} (hmono : Mono starts) {p j : Nat}
    (hp : go starts upto p = true) (hjp : j ≤ p) : go starts upto j = true := by
  obtain ⟨h1, h2⟩ := go_iff.mp hp
  have := hmono j p hjp h1
  exact go_iff.mpr ⟨by omega, by omega⟩

/-- `first` is an index, every later page starts past `from`, and it starts at or before `from`
unless it is page 0. -/
theorem first_spec (starts : List Int) (frm : Int) (hne : starts ≠ []) (hmono : Mono starts) :
    first starts frm < starts.length
      ∧ (∀ i, first starts frm < i → i < starts.length → frm < st starts i)
      ∧ (st starts (first starts frm) ≤ frm ∨ first starts frm = 0) := by
  have hpos : 0 < starts.length := by
    cases starts with
    | nil => exact absurd rfl hne
    | cons x xs => simp
  obtain ⟨_, h2, h3, h4⟩ := bsearch_spec (st starts) frm starts.length hmono (starts.length - 1) 0
    (starts.length - 1) (by omega) (by omega) (by omega) (fun i h1 h2 => by omega) (Or.inr rfl)
  have h2' : first starts frm ≤ starts.length - 1 := h2
  exact ⟨by omega, h3, h4⟩

/-- A page the loop looks at has a `len` of 0 or more. -/
theorem len_nonneg (starts : List Int) (frm upto : Int) (hmono : Mono starts) (hle : frm ≤ upto)
    (hfirst : ∀ i, first starts frm < i → i < starts.length → frm < st starts i)
    {p : Nat} (hp : first starts frm ≤ p) (hgo : go starts upto p = true) :
    0 ≤ len starts frm upto p := by
  obtain ⟨hpc, hsp⟩ := go_iff.mp hgo
  unfold len nxt
  by_cases h : p + 1 < starts.length
  · rw [ite_eq_left h]
    have h1 := hmono p (p + 1) (by omega) h
    have h2 := hfirst (p + 1) (by omega) h
    omega
  · rw [ite_eq_right h]; omega

/-- A page at or after one where the loop's test fails holds none of the chunk. -/
theorem len_past (starts : List Int) (frm upto : Int) (hmono : Mono starts) {p j : Nat}
    (hjp : j ≤ p) (hp : p < starts.length) (hj : go starts upto j = false) :
    len starts frm upto p ≤ 0 := by
  have hsj : ¬ (j < starts.length ∧ st starts j < upto) := by
    intro h
    rw [go_iff.mpr h] at hj
    exact absurd hj (by decide)
  have h1 := hmono j p hjp hp
  unfold len nxt
  by_cases h : p + 1 < starts.length
  · rw [ite_eq_left h]; omega
  · rw [ite_eq_right h]; omega

/-- A page before `first` holds none of the chunk. -/
theorem len_before (starts : List Int) (frm upto : Int) (hmono : Mono starts)
    (hfl : first starts frm < starts.length)
    (h0 : st starts (first starts frm) ≤ frm ∨ first starts frm = 0) {p : Nat}
    (hp : p < first starts frm) : len starts frm upto p ≤ 0 := by
  have h1 := hmono (p + 1) (first starts frm) (by omega) hfl
  have hlt : p + 1 < starts.length := by omega
  unfold len nxt
  rw [ite_eq_left hlt]
  omega

/-- When `first` starts at or before `from`, it holds some of a non-empty chunk. -/
theorem len_first_pos (starts : List Int) (frm upto : Int) (hlt : frm < upto)
    (hfirst : ∀ i, first starts frm < i → i < starts.length → frm < st starts i)
    (h0 : st starts (first starts frm) ≤ frm) : 0 < len starts frm upto (first starts frm) := by
  unfold len nxt
  by_cases h : first starts frm + 1 < starts.length
  · rw [ite_eq_left h]
    have := hfirst (first starts frm + 1) (by omega) h
    omega
  · rw [ite_eq_right h]; omega

/-- What the second loop gives `pageOf`, for `from <= to`. -/
theorem pageOf_scan (starts : List Int) (frm upto : Int) (hne : starts ≠ []) (hmono : Mono starts)
    (hle : frm ≤ upto) :
    (∀ q, first starts frm ≤ q → q < pageOf starts frm upto →
        len starts frm upto q < len starts frm upto (pageOf starts frm upto))
      ∧ (∀ q, first starts frm ≤ q → (∀ j, first starts frm ≤ j → j ≤ q → go starts upto j = true) →
          len starts frm upto q ≤ len starts frm upto (pageOf starts frm upto))
      ∧ first starts frm ≤ pageOf starts frm upto
      ∧ (pageOf starts frm upto = first starts frm ∨ go starts upto (pageOf starts frm upto) = true)
      ∧ (∀ j, first starts frm ≤ j → j < pageOf starts frm upto → go starts upto j = true) := by
  obtain ⟨_, hfirst, _⟩ := first_spec starts frm hne hmono
  exact scan_spec (go starts upto) (len starts frm upto) (first starts frm) starts.length
    (fun q hq => (go_iff.mp hq).1)
    (fun q hq hg => len_nonneg starts frm upto hmono hle hfirst hq hg)
    (starts.length - first starts frm) (first starts frm) (first starts frm) (-1)
    (Nat.le_refl _) (Nat.le_refl _) (fun j h1 h2 => by omega) (fun q h1 h2 => by omega)
    (fun q h1 h2 => by omega) (Or.inl ⟨rfl, rfl, rfl⟩)

/-- A VALID INDEX, for `from <= to`. -/
theorem pageOf_valid (starts : List Int) (frm upto : Int) (hne : starts ≠ []) (hmono : Mono starts)
    (hle : frm ≤ upto) : pageOf starts frm upto < starts.length := by
  obtain ⟨hfl, _, _⟩ := first_spec starts frm hne hmono
  obtain ⟨_, _, _, c4, _⟩ := pageOf_scan starts frm upto hne hmono hle
  rcases c4 with h | h
  · rw [h]; exact hfl
  · exact (go_iff.mp h).1

/-- THE PAGE HOLDING MOST OF THE CHUNK, THE FIRST ON A TIE. For a non-empty chunk the result is
an index of `starts`, no page holds more of the chunk, and every earlier page holds strictly
less. -/
theorem pageOf_best (starts : List Int) (frm upto : Int) (hne : starts ≠ []) (hmono : Mono starts)
    (hlt : frm < upto) :
    pageOf starts frm upto < starts.length
      ∧ (∀ p, p < starts.length → ov starts frm upto p ≤ ov starts frm upto (pageOf starts frm upto))
      ∧ (∀ p, p < pageOf starts frm upto →
          ov starts frm upto p < ov starts frm upto (pageOf starts frm upto)) := by
  obtain ⟨hfl, hfirst, h0⟩ := first_spec starts frm hne hmono
  obtain ⟨c1, c2, c3, c4, c5⟩ := pageOf_scan starts frm upto hne hmono (by omega)
  refine ⟨pageOf_valid starts frm upto hne hmono (by omega), ?_, ?_⟩
  · intro p hp
    by_cases hpf : p < first starts frm
    · have := len_before starts frm upto hmono hfl h0 hpf
      unfold ov; omega
    · cases hg : go starts upto p with
      | true =>
        have := c2 p (by omega) (fun j _ hj => go_down hmono hg hj)
        unfold ov; omega
      | false =>
        have := len_past starts frm upto hmono (Nat.le_refl p) hp hg
        unfold ov; omega
  · intro p hp
    by_cases hpf : p < first starts frm
    · have hb := len_before starts frm upto hmono hfl h0 hpf
      have hs : st starts (first starts frm) ≤ frm := by
        rcases h0 with h | h
        · exact h
        · omega
      have hpos := len_first_pos starts frm upto hlt hfirst hs
      have hgf : go starts upto (first starts frm) = true := go_iff.mpr ⟨hfl, by omega⟩
      have hle := c2 (first starts frm) (Nat.le_refl _) (fun j h1 h2 => by
        have : j = first starts frm := by omega
        rw [this]; exact hgf)
      unfold ov; omega
    · have h1 := c1 p (by omega) hp
      have hg := c5 p (by omega) hp
      have h2 := len_nonneg starts frm upto hmono (by omega) hfirst (by omega) hg
      unfold ov; omega

/-- AN EMPTY CHUNK. For `from == to` the result is `first`: the last page starting at or before
the point, or page 0 when none does. -/
theorem pageOf_point (starts : List Int) (frm : Int) (hne : starts ≠ []) (hmono : Mono starts) :
    pageOf starts frm frm = first starts frm := by
  obtain ⟨hfl, hfirst, _⟩ := first_spec starts frm hne hmono
  obtain ⟨_, _, c3, c4, _⟩ := pageOf_scan starts frm frm hne hmono (Int.le_refl _)
  rcases c4 with h | h
  · exact h
  · obtain ⟨g1, g2⟩ := go_iff.mp h
    by_cases hgt : first starts frm < pageOf starts frm frm
    · have := hfirst _ hgt g1
      omega
    · omega

/-! ### The statement as it was written, refuted -/

/-- Pages starting at 0 and 10, an empty chunk at 15: both pages hold 0 of it and the result is
page 1, the page the point is on, not the first page of the tie. -/
theorem point_not_first :
    pageOf [0, 10] 15 15 = 1 ∧ ov [0, 10] 15 15 0 = 0 ∧ ov [0, 10] 15 15 1 = 0 := by
  decide

/-- No pages: the result is 0, which is not an index. -/
theorem empty_starts (frm upto : Int) : pageOf [] frm upto = 0 := rfl

end Omni.PageOf
