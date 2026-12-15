/-
The pages a PDF hit can be on (Sources/OmniKit/PDFPagePick.swift, PDFPagePick.page, lines 21-31).

INVARIANT. The span `max(1, min(lo, here)) ... min(pageCount, max(hi, here))` is a valid closed
range of pages of the file that holds `here`, the hit's own page; when it is longer than
`maxPages` the trimmed span is `maxPages` pages of it that still hold `here`. Swift traps on
`a ... b` with `b < a`, and `doc.page(at: n - 1)` wants `1 <= n <= pageCount`.

Refuted for the code before 2026-12-14:
  `stale_locators_trap`  locators "Page 48", "Page 50" (the hit), "Page 52" and a file that has
                         10 pages now: the bounds are 48 and 10, and `48 ... 10` traps. `page`
                         does not check that the file on disk still has the hit's page.
  `stale_needs_here`     the trap needs `here > pageCount`: with `here <= pageCount` no stored
                         `lo` or `hi` can cause it (this is `span_valid`).
Proved for the fix, which the Swift has (`guard here <= doc.pageCount`, with `here >= 1` from `pageNumber`):
  `span_valid`   1 <= lower <= here <= upper <= pageCount, for any `lo` and `hi`;
  `trim_ok`      when the span is longer than `maxPages >= 1`, the window `from ..< from + maxPages`
                 lies inside the span and holds `here`;
  `span_ok`      the span the function goes on with, trimmed or not: inside the file, inside the
                 first span, holds `here`, and of exactly `maxPages` pages when it was trimmed.

How the model maps to the Swift. Page numbers and `maxPages` are Int, as in the Swift (`here -
maxPages / 2` can be negative). `lo` and `hi` are whatever the stored locators give, or the
defaults 1 and `pageCount`: the theorems hold for every value of them. `/` on Int rounds as
Swift's does when `maxPages >= 0`. A span is its first and last page; `Array(from ..< from +
maxPages)` is the pages from `from` to `from + maxPages - 1`, `maxPages` of them by construction.
`maxPages` is a parameter (default 24): the theorems need `maxPages >= 1`; with 0 the trimmed
span is empty and the function answers nil, and a negative one traps on `from ..< from +
maxPages`. Not modelled: reading the pages, the embedding and the choice among them.
-/
namespace Omni.PagePick

/-- `Swift.max(1, Swift.min(lo, here))` -/
def lower (lo here : Int) : Int := max 1 (min lo here)

/-- `Swift.min(doc.pageCount, Swift.max(hi, here))` -/
def upper (hi here pageCount : Int) : Int := min pageCount (max hi here)

/-- `Swift.max(span[0], Swift.min(here - maxPages / 2, span[span.count - 1] - maxPages + 1))` for
a span from `a` to `b`. -/
def trimFrom (a b here maxPages : Int) : Int := max a (min (here - maxPages / 2) (b - maxPages + 1))

/-- The span `page` goes on with, as its first and last page: trimmed when `span.count >
maxPages`. -/
def span (lo hi here pageCount maxPages : Int) : Int × Int :=
  if maxPages < upper hi here pageCount - lower lo here + 1 then
    (trimFrom (lower lo here) (upper hi here pageCount) here maxPages,
      trimFrom (lower lo here) (upper hi here pageCount) here maxPages + maxPages - 1)
  else (lower lo here, upper hi here pageCount)

/-! ### The code before the fix, refuted -/

/-- Chunk 3 at "Page 48", the hit at "Page 50", chunk 5 at "Page 52", and 10 pages in the file
now: the range is `48 ... 10`. -/
theorem stale_locators_trap :
    lower 48 50 = 48 ∧ upper 52 50 10 = 10 ∧ ¬ lower 48 50 ≤ upper 52 50 10 := by
  decide

/-- The trap is `here` past the file's last page, and nothing else: if the range is not valid
then `here < 1` or `here > pageCount`. -/
theorem stale_needs_here {lo hi here pageCount : Int} (h : ¬ lower lo here ≤ upper hi here pageCount) :
    here < 1 ∨ pageCount < here := by
  unfold lower upper at h
  omega

/-! ### With `guard here <= doc.pageCount` -/

/-- The span is a valid range of pages of the file and holds `here`, whatever the stored
locators say. -/
theorem span_valid {lo hi here pageCount : Int} (h1 : 1 ≤ here) (h2 : here ≤ pageCount) :
    1 ≤ lower lo here ∧ lower lo here ≤ here ∧ here ≤ upper hi here pageCount
      ∧ upper hi here pageCount ≤ pageCount := by
  unfold lower upper
  omega

/-- The trim: for a span from `a` to `b` that holds `here` and is longer than `maxPages`, the
window of `maxPages` pages from `trimFrom` lies inside the span and holds `here`. -/
theorem trim_ok {a b here maxPages : Int} (ha : a ≤ here) (hb : here ≤ b) (hm : 1 ≤ maxPages)
    (hlong : maxPages < b - a + 1) :
    a ≤ trimFrom a b here maxPages ∧ trimFrom a b here maxPages + maxPages - 1 ≤ b
      ∧ trimFrom a b here maxPages ≤ here ∧ here < trimFrom a b here maxPages + maxPages := by
  unfold trimFrom
  omega

/-- The span the function goes on with: pages of the file, inside the first span, holding
`here`, at most `maxPages` of them, and exactly `maxPages` when the first span was longer. -/
theorem span_ok {lo hi here pageCount maxPages : Int} (h1 : 1 ≤ here) (h2 : here ≤ pageCount)
    (hm : 1 ≤ maxPages) :
    1 ≤ (span lo hi here pageCount maxPages).1
      ∧ lower lo here ≤ (span lo hi here pageCount maxPages).1
      ∧ (span lo hi here pageCount maxPages).1 ≤ here
      ∧ here ≤ (span lo hi here pageCount maxPages).2
      ∧ (span lo hi here pageCount maxPages).2 ≤ upper hi here pageCount
      ∧ (span lo hi here pageCount maxPages).2 ≤ pageCount
      ∧ (span lo hi here pageCount maxPages).2 - (span lo hi here pageCount maxPages).1 + 1 ≤ maxPages
      ∧ (maxPages < upper hi here pageCount - lower lo here + 1 →
          (span lo hi here pageCount maxPages).2 - (span lo hi here pageCount maxPages).1 + 1 = maxPages) := by
  obtain ⟨v1, v2, v3, v4⟩ := @span_valid lo hi here pageCount h1 h2
  unfold span
  by_cases hlong : maxPages < upper hi here pageCount - lower lo here + 1
  · rw [ite_eq_left hlong]
    obtain ⟨t1, t2, t3, t4⟩ := trim_ok v2 v3 hm hlong
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega
  · rw [ite_eq_right hlong]
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega

end Omni.PagePick
