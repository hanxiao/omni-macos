/-
The sidebar's History folders (App/AppModel.swift `historyDays` 3516-3536 and `historyItems(in:)`
3543-3545; App/Sidebar.swift `rows` 568-579; line numbers when written).

INVARIANT. The ranges of `historyDays` partition `0 ..< searchHistory.count`, less the runs that
hold only bookmarks; the sidebar shows one row per folder and one per unbookmarked item of an open
folder; no two rows share an id.

Proved here:
  `runs_partition`        every index below the count is in exactly one of the loop's ranges, and
                          no index at or past the count is in any (`runs_nothing_past`). This is
                          structural: it holds for any order of the list, sorted or not.
  `days_cover_unmarked`   every unbookmarked item is in exactly one range of `historyDays`.
  `dropped_run_is_bookmarks`  a range the loop leaves out holds bookmarks only.
  `runs_ordered`, `days_ordered`  each folder's `start` is strictly before the previous folder's,
                          and its range lies after the previous range. So the folder keys are
                          pairwise distinct (`day_keys_distinct`).
  `sorted_run_within_start`  on a list sorted newest first, every item of a range is at or after
                          the range's `start` and no newer than its first item.
  `mem_rows_item`, `rows_nodup`  an item's row is shown exactly when its folder is open and it is
                          not bookmarked, and the sidebar's rows never repeat.
Nothing is refuted, but one thing differs from the inventory, which expected distinct keys to need
the sorted order: they do not. The bisection ends at the count or on an item older than `start`
whatever the order (`bisect_older`), and the next folder's start is at or before that item. What
the sorted order buys is `sorted_run_within_start`; without it an item can sit in another day's
folder (`unsorted_misfiles`), with every key still distinct.

HOW THE MODEL MAPS TO THE SWIFT. `H` is the list as the loop reads it: the count, `lastUsed` and
`bookmarked` by index, and the calendar as two functions. `bisect` is the inner `while`, `runs` the
outer one before its `if ... contains(where: { !$0.bookmarked })`, `historyDays` adds that test.

ABSTRACTIONS.
  - Dates are numbers. `start t` is `cal.startOfDay(for:)` or the month's start, and the only
    property used is `start t <= t`. `month t` is `used < cutoff`.
  - A folder's key is modelled as its `start`: `SidebarFolds.key` formats the start of a day as
    "yyyy-MM-dd" and the start of a month as "yyyy-MM", so two different starts give two keys.
  - A row's id is the row itself: "day:" + key for a folder, the item's id for a search. That item
    ids are distinct and never start with "day:" is assumed, and `Row.id` is the string's
    `hashValue` in the Swift, where two strings can collide; neither is modelled.
  - Both loops run on a fuel bound instead of `while`; `runs_partition` shows the outer bound is
    enough, `bisect_older` the inner.
  - The cache (`daysCache`) is not modelled.
-/
namespace Omni.HistoryDays

structure H where
  /-- `searchHistory.count` -/
  n : Nat
  /-- `items[i].lastUsed` -/
  used : Nat → Nat
  /-- `items[i].bookmarked` -/
  marked : Nat → Bool
  /-- `month ? monthStart(used) : cal.startOfDay(for: used)` -/
  start : Nat → Nat
  /-- `used < cutoff` -/
  month : Nat → Bool

/-- `var lo = i + 1, hi = items.count; while lo < hi { let m = (lo + hi) / 2;
if items[m].lastUsed >= start { lo = m + 1 } else { hi = m } }`, giving `lo`. -/
def bisect (h : H) (s : Nat) : Nat → Nat → Nat → Nat
  | 0, lo, _ => lo
  | f + 1, lo, hi =>
    if lo < hi then
      if s ≤ h.used ((lo + hi) / 2) then bisect h s f ((lo + hi) / 2 + 1) hi
      else bisect h s f lo ((lo + hi) / 2)
    else lo

structure Run where
  start : Nat
  lo : Nat
  hi : Nat
  month : Bool
  deriving DecidableEq, Repr

/-- The outer loop from `i`, every range it finds: `(start, i ..< lo, month)` and on from `lo`. -/
def runs (h : H) : Nat → Nat → List Run
  | 0, _ => []
  | f + 1, i =>
    if i < h.n then
      ⟨h.start (h.used i), i, bisect h (h.start (h.used i)) h.n (i + 1) h.n, h.month (h.used i)⟩
        :: runs h f (bisect h (h.start (h.used i)) h.n (i + 1) h.n)
    else []

/-- The indices `a ..< a + len`. -/
def span : Nat → Nat → List Nat
  | _, 0 => []
  | a, len + 1 => a :: span (a + 1) len

/-- `items[i ..< lo].contains(where: { !$0.bookmarked })` -/
def hasUnmarked (h : H) (a b : Nat) : Bool := (span a (b - a)).any fun j => !h.marked j

/-- `historyDays`. -/
def historyDays (h : H) : List Run := (runs h h.n 0).filter fun r => hasUnmarked h r.lo r.hi

/-- Index `j` is in the range of `r`. -/
def holds (j : Nat) (r : Run) : Bool := decide (r.lo ≤ j) && decide (j < r.hi)

/-! ### The bisection -/

theorem bisect_bounds (h : H) (s : Nat) :
    ∀ f lo hi, lo ≤ hi → lo ≤ bisect h s f lo hi ∧ bisect h s f lo hi ≤ hi := by
  intro f
  induction f with
  | zero => intro lo hi hle; exact ⟨Nat.le_refl _, hle⟩
  | succ f ih =>
    intro lo hi hle
    simp only [bisect]
    split
    · split
      · have := ih ((lo + hi) / 2 + 1) hi (by omega); omega
      · have := ih lo ((lo + hi) / 2) (by omega); omega
    · exact ⟨Nat.le_refl _, hle⟩

/-- Whatever the order of the list: the bisection ends at the count, or on an item older than
`start`. -/
theorem bisect_older (h : H) (s : Nat) :
    ∀ f lo hi, lo ≤ hi → hi - lo ≤ f → (hi = h.n ∨ h.used hi < s) →
      (bisect h s f lo hi = h.n ∨ h.used (bisect h s f lo hi) < s) := by
  intro f
  induction f with
  | zero =>
    intro lo hi hle hf hhi
    have : lo = hi := by omega
    subst this
    simpa [bisect] using hhi
  | succ f ih =>
    intro lo hi hle hf hhi
    simp only [bisect]
    split
    · split
      · exact ih _ _ (by omega) (by omega) hhi
      · exact ih _ _ (by omega) (by omega) (Or.inr (by omega))
    · have : lo = hi := by omega
      subst this
      exact hhi

/-- On a list sorted newest first: everything the bisection steps over is at or after `start`. -/
theorem bisect_newer (h : H) (s a : Nat) (hs : ∀ i j, i ≤ j → j < h.n → h.used j ≤ h.used i) :
    ∀ f lo hi, lo ≤ hi → hi ≤ h.n → (∀ j, a ≤ j → j < lo → s ≤ h.used j) →
      ∀ j, a ≤ j → j < bisect h s f lo hi → s ≤ h.used j := by
  intro f
  induction f with
  | zero => intro lo hi _ _ hinv j ha hj; exact hinv j ha (by simpa [bisect] using hj)
  | succ f ih =>
    intro lo hi hle hn hinv j ha hj
    simp only [bisect] at hj
    split at hj
    · split at hj
      · rename_i hlt hge
        refine ih _ _ (by omega) hn ?_ j ha hj
        intro j' _ hj'
        have := hs j' ((lo + hi) / 2) (by omega) (by omega)
        omega
      · exact ih _ _ (by omega) (by omega) hinv j ha hj
    · exact hinv j ha hj

/-! ### The ranges tile `0 ..< count` -/

/-- The ranges are consecutive and non-empty, from `a` to `b`. -/
def Tiles : List Run → Nat → Nat → Prop
  | [], a, b => a = b
  | r :: rest, a, b => r.lo = a ∧ a < r.hi ∧ r.hi ≤ b ∧ Tiles rest r.hi b

theorem runs_tile (h : H) : ∀ f i, i ≤ h.n → h.n - i ≤ f → Tiles (runs h f i) i h.n := by
  intro f
  induction f with
  | zero => intro i hi hf; simp only [runs, Tiles]; omega
  | succ f ih =>
    intro i hi hf
    simp only [runs]
    split
    · have hb := bisect_bounds h (h.start (h.used i)) h.n (i + 1) h.n (by omega)
      exact ⟨rfl, by dsimp only; omega, hb.2, ih _ hb.2 (by omega)⟩
    · simp only [Tiles]; omega

theorem tiles_before : ∀ (rs : List Run) (a b j : Nat), Tiles rs a b → j < a → rs.countP (holds j) = 0
  | [], _, _, _, _, _ => rfl
  | r :: rest, a, b, j, ht, hj => by
    simp only [Tiles] at ht
    obtain ⟨h1, h2, h3, h4⟩ := ht
    have ih := tiles_before rest r.hi b j h4 (by omega)
    have hr : holds j r = false := by
      simp only [holds, Bool.and_eq_false_iff, decide_eq_false_iff_not]; omega
    simp [hr, ih]

theorem tiles_after : ∀ (rs : List Run) (a b j : Nat), Tiles rs a b → b ≤ j → rs.countP (holds j) = 0
  | [], _, _, _, _, _ => rfl
  | r :: rest, a, b, j, ht, hj => by
    simp only [Tiles] at ht
    obtain ⟨h1, h2, h3, h4⟩ := ht
    have ih := tiles_after rest r.hi b j h4 hj
    have hr : holds j r = false := by
      simp only [holds, Bool.and_eq_false_iff, decide_eq_false_iff_not]; omega
    simp [hr, ih]

theorem tiles_once : ∀ (rs : List Run) (a b j : Nat), Tiles rs a b → a ≤ j → j < b → rs.countP (holds j) = 1
  | [], a, b, j, ht, h1, h2 => by simp only [Tiles] at ht; omega
  | r :: rest, a, b, j, ht, hj1, hj2 => by
    simp only [Tiles] at ht
    obtain ⟨h1, h2, h3, h4⟩ := ht
    by_cases hin : j < r.hi
    · have hr : holds j r = true := by
        simp only [holds, Bool.and_eq_true, decide_eq_true_eq]; omega
      simp [hr, tiles_before rest r.hi b j h4 hin]
    · have hr : holds j r = false := by
        simp only [holds, Bool.and_eq_false_iff, decide_eq_false_iff_not]; omega
      simp [hr, tiles_once rest r.hi b j h4 (by omega) hj2]

/-- PARTITION. Every index below the count is in exactly one range, for any order of the list. -/
theorem runs_partition (h : H) (j : Nat) (hj : j < h.n) : (runs h h.n 0).countP (holds j) = 1 :=
  tiles_once _ 0 h.n j (runs_tile h h.n 0 (Nat.zero_le _) (by omega)) (Nat.zero_le _) hj

theorem runs_nothing_past (h : H) (j : Nat) (hj : h.n ≤ j) : (runs h h.n 0).countP (holds j) = 0 :=
  tiles_after _ 0 h.n j (runs_tile h h.n 0 (Nat.zero_le _) (by omega)) hj

/-! ### Less the runs of bookmarks only -/

theorem mem_span : ∀ (len a j : Nat), j ∈ span a len ↔ a ≤ j ∧ j < a + len
  | 0, a, j => by simp only [span, List.not_mem_nil, false_iff]; omega
  | len + 1, a, j => by
    simp only [span, List.mem_cons, mem_span len (a + 1) j]; omega

theorem hasUnmarked_iff (h : H) (a b : Nat) :
    hasUnmarked h a b = true ↔ ∃ j, a ≤ j ∧ j < b ∧ h.marked j = false := by
  simp only [hasUnmarked, List.any_eq_true, mem_span, Bool.not_eq_true']
  constructor
  · rintro ⟨j, ⟨h1, h2⟩, h3⟩; exact ⟨j, h1, by omega, h3⟩
  · rintro ⟨j, h1, h2, h3⟩; exact ⟨j, ⟨h1, by omega⟩, h3⟩

theorem countP_filter_of_imp {α : Type} (p q : α → Bool) (l : List α)
    (hpq : ∀ x ∈ l, p x = true → q x = true) : (l.filter q).countP p = l.countP p := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
    have ih := ih (fun y hy => hpq y (List.mem_cons_of_mem _ hy))
    have hx := hpq x (by simp)
    cases hq : q x <;> cases hp : p x <;> simp_all

/-- Every unbookmarked item is in exactly one range of `historyDays`. -/
theorem days_cover_unmarked (h : H) (j : Nat) (hj : j < h.n) (hm : h.marked j = false) :
    (historyDays h).countP (holds j) = 1 := by
  unfold historyDays
  rw [countP_filter_of_imp, runs_partition h j hj]
  intro r _ hr
  simp only [holds, Bool.and_eq_true, decide_eq_true_eq] at hr
  exact (hasUnmarked_iff h r.lo r.hi).mpr ⟨j, hr.1, hr.2, hm⟩

/-- A range that `historyDays` leaves out holds bookmarks only. -/
theorem dropped_run_is_bookmarks (h : H) (r : Run) (_hr : r ∈ runs h h.n 0) (hd : r ∉ historyDays h)
    (j : Nat) (h1 : r.lo ≤ j) (h2 : j < r.hi) : h.marked j = true := by
  cases hm : h.marked j
  · exact absurd (List.mem_filter.mpr ⟨_hr, (hasUnmarked_iff h r.lo r.hi).mpr ⟨j, h1, h2, hm⟩⟩) hd
  · rfl

/-! ### The folders' starts go strictly back, so their keys differ -/

/-- `r'` comes after `r`: an earlier start, and a range past `r`'s. -/
def Ordered (r r' : Run) : Prop := r'.start < r.start ∧ r.hi ≤ r'.lo

theorem runs_after (h : H) (hstart : ∀ t, h.start t ≤ t) :
    ∀ f i B, (i = h.n ∨ h.used i < B) → ∀ r ∈ runs h f i, r.start < B ∧ i ≤ r.lo := by
  intro f
  induction f with
  | zero => intro i B _ r hr; simp [runs] at hr
  | succ f ih =>
    intro i B hB r hr
    simp only [runs] at hr
    split at hr
    · rename_i hi
      have hlt : h.used i < B := by omega
      have hs := hstart (h.used i)
      have hb := bisect_bounds h (h.start (h.used i)) h.n (i + 1) h.n (by omega)
      have ho := bisect_older h (h.start (h.used i)) h.n (i + 1) h.n (by omega) (by omega) (Or.inl rfl)
      rcases List.mem_cons.mp hr with rfl | hr
      · exact ⟨by dsimp only; omega, Nat.le_refl _⟩
      · have := ih _ B (by omega) r hr
        omega
    · simp at hr

theorem runs_pairwise (h : H) (hstart : ∀ t, h.start t ≤ t) : ∀ f i, (runs h f i).Pairwise Ordered := by
  intro f
  induction f with
  | zero => intro i; simp [runs]
  | succ f ih =>
    intro i
    simp only [runs]
    split
    · rename_i hi
      have ho := bisect_older h (h.start (h.used i)) h.n (i + 1) h.n (by omega) (by omega) (Or.inl rfl)
      refine List.pairwise_cons.mpr ⟨?_, ih _⟩
      intro r' hr'
      exact runs_after h hstart f _ _ ho r' hr'
    · exact List.Pairwise.nil

/-- Each range after another has an earlier start and lies past it, for any order of the list. -/
theorem runs_ordered (h : H) (hstart : ∀ t, h.start t ≤ t) : (runs h h.n 0).Pairwise Ordered :=
  runs_pairwise h hstart h.n 0

theorem days_ordered (h : H) (hstart : ∀ t, h.start t ≤ t) : (historyDays h).Pairwise Ordered :=
  List.Pairwise.filter _ (runs_ordered h hstart)

/-- DISTINCT KEYS. No two folders of `historyDays` have the same start, sorted input or not. -/
theorem day_keys_distinct (h : H) (hstart : ∀ t, h.start t ≤ t) :
    (historyDays h).Pairwise (fun r r' => r.start ≠ r'.start) :=
  (days_ordered h hstart).imp (fun hab => by unfold Ordered at hab; omega)

/-- What the sorted order adds: every item of a range is at or after the range's start, and no
newer than the range's first item. -/
theorem sorted_run_within_start (h : H) (hstart : ∀ t, h.start t ≤ t)
    (hs : ∀ i j, i ≤ j → j < h.n → h.used j ≤ h.used i) :
    ∀ f i, ∀ r ∈ runs h f i, ∀ j, r.lo ≤ j → j < r.hi →
      r.start ≤ h.used j ∧ h.used j ≤ h.used r.lo ∧ r.start = h.start (h.used r.lo) := by
  intro f
  induction f with
  | zero => intro i r hr; simp [runs] at hr
  | succ f ih =>
    intro i r hr j h1 h2
    simp only [runs] at hr
    split at hr
    · rename_i hi
      rcases List.mem_cons.mp hr with rfl | hr
      · dsimp only at h1 h2 ⊢
        have hb := bisect_bounds h (h.start (h.used i)) h.n (i + 1) h.n (by omega)
        refine ⟨?_, hs i j h1 (by omega), rfl⟩
        by_cases hji : j = i
        · subst hji; exact hstart _
        · exact bisect_newer h (h.start (h.used i)) (i + 1) hs h.n (i + 1) h.n (by omega) (Nat.le_refl _)
            (fun j' ha hl => by omega) j (by omega) h2
      · exact ih _ r hr j h1 h2
    · simp at hr

/-- An unsorted list: times 30, 50, 10, 35 with days ten long. The item of time 50 lands in the
folder that starts at 30 and the item of time 35 in the folder that starts at 10; the two keys
still differ and the ranges still tile. -/
theorem unsorted_misfiles :
    historyDays ⟨4, fun i => [30, 50, 10, 35].getD i 0, fun _ => false, fun t => t / 10 * 10, fun _ => false⟩
      = [⟨30, 0, 2, false⟩, ⟨10, 2, 4, false⟩] := by
  decide

/-! ### The sidebar's rows -/

inductive Row where
  /-- A folder: id "day:" + key. -/
  | day (start : Nat) (month : Bool)
  /-- A search, by its place in the list: id `item.id`. -/
  | item (index : Nat)
  deriving DecidableEq, Repr

/-- `historyItems(in:)`: the unbookmarked items of a range. -/
def itemsIn (h : H) (r : Run) : List Nat := (span r.lo (r.hi - r.lo)).filter fun j => !h.marked j

/-- `rows(_:today:)`: per folder its row, then its items when the folder is open. -/
def rows (h : H) (isOpen : Run → Bool) (days : List Run) : List Row :=
  days.flatMap fun d => Row.day d.start d.month :: (if isOpen d = true then (itemsIn h d).map Row.item else [])

theorem mem_itemsIn (h : H) (r : Run) (j : Nat) :
    j ∈ itemsIn h r ↔ r.lo ≤ j ∧ j < r.hi ∧ h.marked j = false := by
  simp only [itemsIn, List.mem_filter, mem_span, Bool.not_eq_true']
  constructor
  · rintro ⟨⟨h1, h2⟩, h3⟩; exact ⟨h1, by omega, h3⟩
  · rintro ⟨h1, h2, h3⟩; exact ⟨⟨h1, by omega⟩, h3⟩

/-- An item has a row exactly when a folder holding it is open and it is not bookmarked. -/
theorem mem_rows_item (h : H) (isOpen : Run → Bool) (days : List Run) (j : Nat) :
    Row.item j ∈ rows h isOpen days ↔
      ∃ d ∈ days, isOpen d = true ∧ d.lo ≤ j ∧ j < d.hi ∧ h.marked j = false := by
  simp only [rows, List.mem_flatMap, List.mem_cons, reduceCtorEq, false_or]
  constructor
  · rintro ⟨d, hd, hmem⟩
    split at hmem
    · rename_i ho
      obtain ⟨j', hj', hEq⟩ := List.mem_map.mp hmem
      cases hEq
      exact ⟨d, hd, ho, (mem_itemsIn h d j).mp hj'⟩
    · simp at hmem
  · rintro ⟨d, hd, ho, hj⟩
    refine ⟨d, hd, ?_⟩
    simp only [ho, ↓reduceIte]
    exact List.mem_map.mpr ⟨j, (mem_itemsIn h d j).mpr hj, rfl⟩

theorem span_lt : ∀ (len a : Nat), (span a len).Pairwise (· < ·)
  | 0, _ => List.Pairwise.nil
  | len + 1, a => by
    simp only [span]
    refine List.pairwise_cons.mpr ⟨?_, span_lt len (a + 1)⟩
    intro j hj
    have := (mem_span len (a + 1) j).mp hj
    omega

/-- NO ROW TWICE. For folders in the loop's order, the sidebar's rows are pairwise different. -/
theorem rows_nodup (h : H) (isOpen : Run → Bool) :
    ∀ days : List Run, days.Pairwise Ordered → (rows h isOpen days).Pairwise (· ≠ ·)
  | [], _ => by simp [rows]
  | d :: ds, hp => by
    obtain ⟨hd, hds⟩ := List.pairwise_cons.mp hp
    have ih := rows_nodup h isOpen ds hds
    have hrows : rows h isOpen (d :: ds)
        = (Row.day d.start d.month :: (if isOpen d = true then (itemsIn h d).map Row.item else []))
          ++ rows h isOpen ds := by
      simp [rows, List.flatMap_cons]
    rw [hrows]
    refine List.pairwise_append.mpr ⟨?_, ih, ?_⟩
    · refine List.pairwise_cons.mpr ⟨?_, ?_⟩
      · intro y hy
        split at hy
        · obtain ⟨j, _, rfl⟩ := List.mem_map.mp hy
          simp
        · simp at hy
      · split
        · rw [List.pairwise_map]
          refine List.Pairwise.imp ?_ (List.Pairwise.filter _ (span_lt _ _))
          intro a b hab hEq
          cases hEq
          omega
        · exact List.Pairwise.nil
    · intro x hx y hy
      simp only [rows, List.mem_flatMap] at hy
      obtain ⟨d', hd', hy⟩ := hy
      have hord := hd d' hd'
      unfold Ordered at hord
      rcases List.mem_cons.mp hx with rfl | hx
      · rcases List.mem_cons.mp hy with rfl | hy
        · intro hEq; injection hEq with h1 _; omega
        · split at hy
          · obtain ⟨j, _, rfl⟩ := List.mem_map.mp hy; simp
          · simp at hy
      · split at hx
        · obtain ⟨j, hj, rfl⟩ := List.mem_map.mp hx
          have hj := (mem_itemsIn h d j).mp hj
          rcases List.mem_cons.mp hy with rfl | hy
          · simp
          · split at hy
            · obtain ⟨j', hj', rfl⟩ := List.mem_map.mp hy
              have hj' := (mem_itemsIn h d' j').mp hj'
              intro hEq; injection hEq with h1; omega
            · simp at hy
        · simp at hx

/-- The rows the sidebar shows for `historyDays` never repeat. -/
theorem sidebar_rows_nodup (h : H) (hstart : ∀ t, h.start t ≤ t) (isOpen : Run → Bool) :
    (rows h isOpen (historyDays h)).Pairwise (· ≠ ·) :=
  rows_nodup h isOpen _ (days_ordered h hstart)

end Omni.HistoryDays
