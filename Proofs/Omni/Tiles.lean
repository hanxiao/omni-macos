/-
The windows a passage is cut into (Sources/OmniKit/Passages.swift, PassageWindow.tiles and
PassageWindow.snapped, lines 23-45).

INVARIANT. For width > 0 the tiles are in order, each at most `width` long, the last ends at the
end of the part, and every character of the part that is not whitespace lies in some tile. The
passage a hit shows is its best window, so a character in no tile can never be shown.

Refuted for the code before 2026-12-14:
  `current_misses`     width 20, 20 x "a", "b", " ", 18 x "c": the tiles are 0..<20 and 22..<40,
                       and "b" at index 20 is in neither. `snapped` moves the last tile's start
                       forward to just after a space, past where the tile before it ended.
  `current_misses_15`  the smallest width at which that can happen (slack 3).
  `last_not_at_end`    "the last ends at the end" is false as written, before and after the fix:
                       when everything after a full tile is whitespace the loop ends on
                       `pos == n` and no last tile is added. What holds is `tiles_end`.

Proved for the fix, which the Swift has (`fixed = true`: the last tile starts at `min(snapped start, pos)`):
  `tiles_cover`    every index in [start, n) that is not whitespace is in a tile;
Proved for both versions:
  `tiles_bounds`   every tile is inside [start, n) and at most `width` long (width > 0);
  `tiles_ordered`  starts and ends both strictly increase along the list;
  `tiles_end`      there is a last tile, and it ends at n or everything after it is whitespace;
  `loop_fuel`      the loop ends: `n - pos` rounds are enough, more change nothing;
  `tiles_reads`    the result depends only on characters below n: no read past the part.

How the model maps to the Swift. A character is a Bool, true for `Character.isWhitespace`; the
text is a function `Nat -> Bool` (`ws` builds it from a list and answers false out of range, where
Swift would trap; `tiles_reads` is why that never matters). A range `lo ..< hi` is the pair
(lo, hi). `start` and `n` are the part's bounds, given directly. Swift's Int is Nat here: with
0 <= start <= n every quantity the code forms is non-negative (`n - width` is formed only after
`n - start > width`). Each loop takes a count of rounds as its first argument; `skip_spec` and
`loop_fuel` show the counts passed are enough, so the model is the Swift loop and not a cut-off
of it. `windows` then trims each tile by `CharacterSet.whitespacesAndNewlines`, a different
whitespace test from `Character.isWhitespace`: that step is not modelled.
-/
namespace Omni.Tiles

/-- A tile `lo ..< hi`. -/
abbrev Tile := Nat × Nat

/-- `chars[k].isWhitespace` for a text given as a list (true = whitespace). -/
def ws (chars : List Bool) (k : Nat) : Bool := chars.getD k false

/-- `for k in stride(from: e, to: lim, by: -1) where chars[k].isWhitespace { end = k; break }`
with `j = e - lim` values left to try: e, e - 1, ..., lim + 1. -/
def down (c : Nat → Bool) : Nat → Nat → Option Nat
  | 0, _ => none
  | j + 1, e => if c e then some e else down c j (e - 1)

/-- The end of a full tile from `pos`: `pos + width`, or the last whitespace within `slack` before
it. The stride runs from `end` down to `max(pos + 1, end - slack)`, exclusive. -/
def cut (c : Nat → Bool) (width slack pos : Nat) : Nat :=
  (down c (pos + width - max (pos + 1) (pos + width - slack)) (pos + width)).getD (pos + width)

/-- `snapped`'s loop: `for k in k ..< k + j where chars[k - 1].isWhitespace { return k }`. -/
def up (c : Nat → Bool) : Nat → Nat → Option Nat
  | 0, _ => none
  | j + 1, k => if c (k - 1) then some k else up c j (k + 1)

/-- `snapped(chars, lo, top, slack).lowerBound`. (Swift traps on `lo ..< min(top, lo + slack)`
when `top < lo`; `tiles` calls it with `lo = n - width < n = top`.) -/
def snapped (c : Nat → Bool) (lo top slack : Nat) : Nat :=
  if 0 < lo then (up c (min top (lo + slack) - lo) lo).getD lo else lo

/-- `while pos < n, chars[pos].isWhitespace { pos += 1 }`, at most `f` rounds. -/
def skip (c : Nat → Bool) (n : Nat) : Nat → Nat → Nat
  | 0, pos => pos
  | f + 1, pos => if pos < n ∧ c pos = true then skip c n f (pos + 1) else pos

/-- Where the last tile starts. Current code: `snapped(chars, n - width, n, slack).lowerBound`.
The fix: `min` of that and `pos`. -/
def lastStart (fixed : Bool) (c : Nat → Bool) (width slack n pos : Nat) : Nat :=
  if fixed then min (snapped c (n - width) n slack) pos else snapped c (n - width) n slack

/-- The `while pos < n` loop of `tiles`, at most `f` rounds. -/
def loop (fixed : Bool) (c : Nat → Bool) (width slack n : Nat) : Nat → Nat → List Tile
  | 0, _ => []
  | f + 1, pos =>
    if pos < n then
      if n - pos ≤ width then [(lastStart fixed c width slack n pos, n)]
      else (pos, cut c width slack pos) ::
        loop fixed c width slack n f (skip c n (n - cut c width slack pos) (cut c width slack pos))
    else []

/-- `PassageWindow.tiles(chars, width:, in: start ..< n)`. -/
def tiles (fixed : Bool) (c : Nat → Bool) (width start n : Nat) : List Tile :=
  if 0 < width ∧ width < n - start then loop fixed c width (max 1 (width / 5)) n (n - start) start
  else [(start, n)]

/-! ### The pieces -/

theorem down_spec {c : Nat → Bool} : ∀ {j e k : Nat}, down c j e = some k → e < k + j ∧ k ≤ e ∧ c k = true := by
  intro j
  induction j with
  | zero => intro e k h; simp [down] at h
  | succ j ih =>
    intro e k h
    rw [down] at h
    by_cases hc : c e = true
    · rw [ite_eq_left hc] at h
      cases h
      exact ⟨by omega, Nat.le_refl _, hc⟩
    · rw [ite_eq_right hc] at h
      obtain ⟨h1, h2, h3⟩ := ih h
      exact ⟨by omega, by omega, h3⟩

/-- A full tile is not empty and at most `width` long. -/
theorem cut_bounds (c : Nat → Bool) {width : Nat} (slack pos : Nat) (hw : 0 < width) :
    pos < cut c width slack pos ∧ cut c width slack pos ≤ pos + width := by
  unfold cut
  cases h : down c (pos + width - max (pos + 1) (pos + width - slack)) (pos + width) with
  | none => simp only [Option.getD_none]; omega
  | some k =>
    obtain ⟨h1, h2, _⟩ := down_spec h
    simp only [Option.getD_some]
    omega

theorem up_spec {c : Nat → Bool} : ∀ {j k m : Nat}, up c j k = some m → k ≤ m ∧ m < k + j := by
  intro j
  induction j with
  | zero => intro k m h; simp [up] at h
  | succ j ih =>
    intro k m h
    rw [up] at h
    by_cases hc : c (k - 1) = true
    · rw [ite_eq_left hc] at h
      cases h
      omega
    · rw [ite_eq_right hc] at h
      have := ih h
      omega

theorem snapped_bounds (c : Nat → Bool) (lo top slack : Nat) :
    lo ≤ snapped c lo top slack ∧ (lo < top → snapped c lo top slack < top) := by
  unfold snapped
  by_cases hlo : 0 < lo
  · rw [ite_eq_left hlo]
    cases h : up c (min top (lo + slack) - lo) lo with
    | none => simp only [Option.getD_none]; omega
    | some m =>
      have := up_spec h
      simp only [Option.getD_some]
      omega
  · rw [ite_eq_right hlo]; omega

/-- The whitespace skip moves forward over whitespace only, stays inside the part, and with
`n - pos` rounds it stops where the Swift loop stops: at the end or on a character that is not
whitespace. -/
theorem skip_spec (c : Nat → Bool) (n : Nat) : ∀ (f pos : Nat),
    pos ≤ skip c n f pos ∧ (pos ≤ n → skip c n f pos ≤ n)
      ∧ (∀ i, pos ≤ i → i < skip c n f pos → c i = true)
      ∧ (n - pos ≤ f → n ≤ skip c n f pos ∨ c (skip c n f pos) = false) := by
  intro f
  induction f with
  | zero =>
    intro pos
    have e : skip c n 0 pos = pos := rfl
    rw [e]
    exact ⟨Nat.le_refl _, fun h => h, fun i h1 h2 => by omega, fun h => Or.inl (by omega)⟩
  | succ f ih =>
    intro pos
    by_cases h : pos < n ∧ c pos = true
    · have e : skip c n (f + 1) pos = skip c n f (pos + 1) := by rw [skip]; exact ite_eq_left h
      rw [e]
      obtain ⟨h1, h2, h3, h4⟩ := ih (pos + 1)
      refine ⟨by omega, fun _ => h2 (by omega), fun i hi1 hi2 => ?_, fun hf => h4 (by omega)⟩
      by_cases hip : i = pos
      · rw [hip]; exact h.2
      · exact h3 i (by omega) hi2
    · have e : skip c n (f + 1) pos = pos := by rw [skip]; exact ite_eq_right h
      rw [e]
      refine ⟨Nat.le_refl _, fun h => h, fun i h1 h2 => by omega, fun _ => ?_⟩
      by_cases hp : pos < n
      · right
        cases hc : c pos with
        | false => rfl
        | true => exact absurd ⟨hp, hc⟩ h
      · left; omega

theorem lastStart_bounds (fixed : Bool) (c : Nat → Bool) {width n pos : Nat} (slack : Nat)
    (hw : 0 < width) (hpos : pos < n) (hlast : n - pos ≤ width) :
    n - width ≤ lastStart fixed c width slack n pos ∧ lastStart fixed c width slack n pos < n := by
  have hs := snapped_bounds c (n - width) n slack
  cases fixed
  · have e : lastStart false c width slack n pos = snapped c (n - width) n slack := rfl
    rw [e]; omega
  · have e : lastStart true c width slack n pos = min (snapped c (n - width) n slack) pos := rfl
    rw [e]; omega

/-- The fix: the last tile starts no later than where the tile before it stopped. -/
theorem lastStart_fixed_le (c : Nat → Bool) (width slack n pos : Nat) :
    lastStart true c width slack n pos ≤ pos := by
  have e : lastStart true c width slack n pos = min (snapped c (n - width) n slack) pos := rfl
  rw [e]; exact Nat.min_le_right _ _

theorem loop_done (fixed : Bool) (c : Nat → Bool) (width slack n f pos : Nat) (h : ¬ pos < n) :
    loop fixed c width slack n f pos = [] := by
  cases f with
  | zero => rfl
  | succ f => rw [loop, ite_eq_right h]

theorem loop_last (fixed : Bool) (c : Nat → Bool) (width slack n f pos : Nat) (hpos : pos < n)
    (hlast : n - pos ≤ width) :
    loop fixed c width slack n (f + 1) pos = [(lastStart fixed c width slack n pos, n)] := by
  rw [loop, ite_eq_left hpos, ite_eq_left hlast]

theorem loop_step (fixed : Bool) (c : Nat → Bool) (width slack n f pos : Nat) (hpos : pos < n)
    (hfull : ¬ n - pos ≤ width) :
    loop fixed c width slack n (f + 1) pos = (pos, cut c width slack pos) ::
      loop fixed c width slack n f (skip c n (n - cut c width slack pos) (cut c width slack pos)) := by
  rw [loop, ite_eq_left hpos, ite_eq_right hfull]

/-! ### The loop -/

/-- Every tile the loop makes from `pos` is not empty, at most `width` long, ends past `pos` and
inside the part, and starts no earlier than `pos` or `n - width`. Both versions. -/
theorem loop_bounds (fixed : Bool) (c : Nat → Bool) {width : Nat} (slack n : Nat) (hw : 0 < width) :
    ∀ (f pos : Nat), ∀ t ∈ loop fixed c width slack n f pos,
      min pos (n - width) ≤ t.1 ∧ t.1 < t.2 ∧ pos < t.2 ∧ t.2 ≤ n ∧ t.2 - t.1 ≤ width := by
  intro f
  induction f with
  | zero => intro pos t ht; simp [loop] at ht
  | succ f ih =>
    intro pos t ht
    by_cases hpos : pos < n
    · by_cases hlast : n - pos ≤ width
      · rw [loop_last _ _ _ _ _ _ _ hpos hlast] at ht
        have e := List.mem_singleton.mp ht
        have hl := lastStart_bounds fixed c slack hw hpos hlast
        rw [e]
        refine ⟨?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega
      · rw [loop_step _ _ _ _ _ _ _ hpos hlast] at ht
        have hc := cut_bounds c slack pos hw
        rcases List.mem_cons.mp ht with e | ht
        · rw [e]
          refine ⟨?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega
        · have hk := (skip_spec c n (n - cut c width slack pos) (cut c width slack pos)).1
          have hb := ih _ t ht
          refine ⟨?_, ?_, ?_, ?_, ?_⟩ <;> omega
    · rw [loop_done _ _ _ _ _ _ _ hpos] at ht
      simp at ht

/-- COVERAGE, for the fix. Every index from `pos` on that is not whitespace is in a tile. -/
theorem loop_cover (c : Nat → Bool) {width : Nat} (slack n : Nat) (hw : 0 < width) :
    ∀ (f pos : Nat), n - pos ≤ f → ∀ i, pos ≤ i → i < n → c i = false →
      ∃ t ∈ loop true c width slack n f pos, t.1 ≤ i ∧ i < t.2 := by
  intro f
  induction f with
  | zero => intro pos hf i h1 h2 _; omega
  | succ f ih =>
    intro pos hf i h1 h2 hi
    have hpos : pos < n := by omega
    by_cases hlast : n - pos ≤ width
    · rw [loop_last _ _ _ _ _ _ _ hpos hlast]
      exact ⟨_, List.mem_singleton.mpr rfl, Nat.le_trans (lastStart_fixed_le c width slack n pos) h1, h2⟩
    · rw [loop_step _ _ _ _ _ _ _ hpos hlast]
      have hc := cut_bounds c slack pos hw
      by_cases hie : i < cut c width slack pos
      · exact ⟨_, List.mem_cons.mpr (Or.inl rfl), h1, hie⟩
      · obtain ⟨hk1, _, hk3, _⟩ := skip_spec c n (n - cut c width slack pos) (cut c width slack pos)
        by_cases hir : i < skip c n (n - cut c width slack pos) (cut c width slack pos)
        · have := hk3 i (by omega) hir
          rw [hi] at this
          exact absurd this (by decide)
        · obtain ⟨t, ht, h⟩ := ih (skip c n (n - cut c width slack pos) (cut c width slack pos))
            (by omega) i (by omega) h2 hi
          exact ⟨t, List.mem_cons.mpr (Or.inr ht), h⟩

/-- ORDER. Starts and ends both strictly increase. (The last tile may overlap the one before it:
it is a full `width` back from the end. The others are back to back.) -/
theorem loop_ordered (fixed : Bool) (c : Nat → Bool) {width : Nat} (slack n : Nat) (hw : 0 < width) :
    ∀ (f pos : Nat), (loop fixed c width slack n f pos).Pairwise (fun a b => a.1 < b.1 ∧ a.2 < b.2) := by
  intro f
  induction f with
  | zero => intro pos; exact List.Pairwise.nil
  | succ f ih =>
    intro pos
    by_cases hpos : pos < n
    · by_cases hlast : n - pos ≤ width
      · rw [loop_last _ _ _ _ _ _ _ hpos hlast]
        exact List.pairwise_cons.mpr ⟨fun _ h => by simp at h, List.Pairwise.nil⟩
      · rw [loop_step _ _ _ _ _ _ _ hpos hlast]
        refine List.pairwise_cons.mpr ⟨?_, ih _⟩
        intro t ht
        have hb := loop_bounds fixed c slack n hw f _ t ht
        have hc := cut_bounds c slack pos hw
        have hk := (skip_spec c n (n - cut c width slack pos) (cut c width slack pos)).1
        refine ⟨?_, ?_⟩ <;> (try dsimp only) <;> omega
    · rw [loop_done _ _ _ _ _ _ _ hpos]; exact List.Pairwise.nil

private theorem getLast?_cons_of_some {α : Type} (a : α) {l : List α} {t : α} (h : l.getLast? = some t) :
    (a :: l).getLast? = some t := by
  cases l with
  | nil => simp at h
  | cons b l => simpa using h

/-- THE END. From a `pos` inside the part the loop makes a last tile, and it ends at `n` or
everything after it is whitespace. Both versions. -/
theorem loop_end (fixed : Bool) (c : Nat → Bool) {width : Nat} (slack n : Nat) (hw : 0 < width) :
    ∀ (f pos : Nat), n - pos ≤ f → pos < n →
      ∃ t, (loop fixed c width slack n f pos).getLast? = some t
        ∧ (t.2 = n ∨ ∀ i, t.2 ≤ i → i < n → c i = true) := by
  intro f
  induction f with
  | zero => intro pos hf hpos; omega
  | succ f ih =>
    intro pos hf hpos
    by_cases hlast : n - pos ≤ width
    · rw [loop_last _ _ _ _ _ _ _ hpos hlast]
      exact ⟨_, rfl, Or.inl rfl⟩
    · rw [loop_step _ _ _ _ _ _ _ hpos hlast]
      have hc := cut_bounds c slack pos hw
      obtain ⟨hk1, _, hk3, _⟩ := skip_spec c n (n - cut c width slack pos) (cut c width slack pos)
      by_cases hr : skip c n (n - cut c width slack pos) (cut c width slack pos) < n
      · obtain ⟨t, ht, h⟩ := ih (skip c n (n - cut c width slack pos) (cut c width slack pos))
          (by omega) hr
        exact ⟨t, getLast?_cons_of_some _ ht, h⟩
      · rw [loop_done _ _ _ _ _ _ _ hr]
        exact ⟨_, rfl, Or.inr (fun i h1 h2 => hk3 i h1 (by omega))⟩

/-- THE LOOP ENDS. `n - pos` rounds are enough: with more the result is the same. -/
theorem loop_fuel (fixed : Bool) (c : Nat → Bool) {width : Nat} (slack n : Nat) (hw : 0 < width) :
    ∀ (f g pos : Nat), n - pos ≤ f → n - pos ≤ g →
      loop fixed c width slack n f pos = loop fixed c width slack n g pos := by
  intro f
  induction f with
  | zero =>
    intro g pos hf _
    have h : ¬ pos < n := by omega
    rw [loop_done _ _ _ _ _ _ _ h, loop_done _ _ _ _ _ _ _ h]
  | succ f ih =>
    intro g pos hf hg
    by_cases hpos : pos < n
    · cases g with
      | zero => omega
      | succ g =>
        by_cases hlast : n - pos ≤ width
        · rw [loop_last _ _ _ _ _ _ _ hpos hlast, loop_last _ _ _ _ _ _ _ hpos hlast]
        · have hc := cut_bounds c slack pos hw
          have hk := (skip_spec c n (n - cut c width slack pos) (cut c width slack pos)).1
          rw [loop_step _ _ _ _ _ _ _ hpos hlast, loop_step _ _ _ _ _ _ _ hpos hlast,
            ih g (skip c n (n - cut c width slack pos) (cut c width slack pos)) (by omega) (by omega)]
    · rw [loop_done _ _ _ _ _ _ _ hpos, loop_done _ _ _ _ _ _ _ hpos]

/-! ### `tiles` -/

/-- COVERAGE, for the fix: every index of the part that is not whitespace is in a tile. Any
width. -/
theorem tiles_cover (c : Nat → Bool) (width start n i : Nat) (h1 : start ≤ i) (h2 : i < n)
    (hi : c i = false) : ∃ t ∈ tiles true c width start n, t.1 ≤ i ∧ i < t.2 := by
  unfold tiles
  by_cases h : 0 < width ∧ width < n - start
  · rw [ite_eq_left h]
    exact loop_cover c _ n h.1 _ _ (Nat.le_refl _) i h1 h2 hi
  · rw [ite_eq_right h]
    exact ⟨_, List.mem_singleton.mpr rfl, h1, h2⟩

/-- Every tile is a range inside the part and at most `width` long. Both versions. -/
theorem tiles_bounds (fixed : Bool) (c : Nat → Bool) {width start n : Nat} (hw : 0 < width)
    (hsn : start ≤ n) : ∀ t ∈ tiles fixed c width start n,
      start ≤ t.1 ∧ t.1 ≤ t.2 ∧ t.2 ≤ n ∧ t.2 - t.1 ≤ width := by
  intro t ht
  unfold tiles at ht
  by_cases h : 0 < width ∧ width < n - start
  · rw [ite_eq_left h] at ht
    have hb := loop_bounds fixed c _ n hw _ _ t ht
    refine ⟨?_, ?_, ?_, ?_⟩ <;> omega
  · rw [ite_eq_right h] at ht
    have e := List.mem_singleton.mp ht
    rw [e]
    refine ⟨?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega

/-- Starts and ends both strictly increase along the tiles. Both versions, any width. -/
theorem tiles_ordered (fixed : Bool) (c : Nat → Bool) (width start n : Nat) :
    (tiles fixed c width start n).Pairwise (fun a b => a.1 < b.1 ∧ a.2 < b.2) := by
  unfold tiles
  by_cases h : 0 < width ∧ width < n - start
  · rw [ite_eq_left h]; exact loop_ordered fixed c _ n h.1 _ _
  · rw [ite_eq_right h]
    exact List.pairwise_cons.mpr ⟨fun _ h => by simp at h, List.Pairwise.nil⟩

/-- There is a last tile, and it ends at `n` or everything after it is whitespace. Both versions,
any width. -/
theorem tiles_end (fixed : Bool) (c : Nat → Bool) (width start n : Nat) :
    ∃ t, (tiles fixed c width start n).getLast? = some t
      ∧ (t.2 = n ∨ ∀ i, t.2 ≤ i → i < n → c i = true) := by
  unfold tiles
  by_cases h : 0 < width ∧ width < n - start
  · rw [ite_eq_left h]
    exact loop_end fixed c _ n h.1 _ _ (Nat.le_refl _) (by omega)
  · rw [ite_eq_right h]
    exact ⟨_, rfl, Or.inl rfl⟩

/-! ### No read past the part

Swift traps on `chars[k]` with `k` out of range. Two texts that agree below `n` get the same
tiles, so no index at or past `n` is read. (Below 0 there is one candidate, `chars[k - 1]` in
`snapped`, and it is behind `guard lo > 0`.) -/

theorem down_congr {c c' : Nat → Bool} : ∀ (j e : Nat), (∀ k, k ≤ e → c k = c' k) →
    down c j e = down c' j e := by
  intro j
  induction j with
  | zero => intro e _; rfl
  | succ j ih =>
    intro e h
    rw [down, down, h e (Nat.le_refl _), ih (e - 1) (fun k hk => h k (by omega))]

theorem up_congr {c c' : Nat → Bool} : ∀ (j k : Nat), 0 < k → (∀ i, i + 1 < k + j → c i = c' i) →
    up c j k = up c' j k := by
  intro j
  induction j with
  | zero => intro k _ _; rfl
  | succ j ih =>
    intro k hk h
    rw [up, up, h (k - 1) (by omega), ih (k + 1) (by omega) (fun i hi => h i (by omega))]

theorem snapped_congr {c c' : Nat → Bool} (lo top slack : Nat) (hlt : lo ≤ top)
    (h : ∀ i, i < top → c i = c' i) : snapped c lo top slack = snapped c' lo top slack := by
  unfold snapped
  by_cases hlo : 0 < lo
  · rw [ite_eq_left hlo, ite_eq_left hlo, up_congr _ _ hlo (fun i hi => h i (by omega))]
  · rw [ite_eq_right hlo, ite_eq_right hlo]

theorem skip_congr {c c' : Nat → Bool} (n : Nat) (h : ∀ i, i < n → c i = c' i) :
    ∀ (f pos : Nat), skip c n f pos = skip c' n f pos := by
  intro f
  induction f with
  | zero => intro pos; rfl
  | succ f ih =>
    intro pos
    rw [skip, skip, ih (pos + 1)]
    by_cases hp : pos < n
    · rw [h pos hp]
    · have h1 : ¬ (pos < n ∧ c pos = true) := fun hh => hp hh.1
      have h2 : ¬ (pos < n ∧ c' pos = true) := fun hh => hp hh.1
      rw [ite_eq_right h1, ite_eq_right h2]

theorem cut_congr {c c' : Nat → Bool} (width slack pos : Nat) (h : ∀ k, k ≤ pos + width → c k = c' k) :
    cut c width slack pos = cut c' width slack pos := by
  unfold cut
  rw [down_congr _ _ h]

theorem loop_congr (fixed : Bool) {c c' : Nat → Bool} {width : Nat} (slack n : Nat)
    (h : ∀ i, i < n → c i = c' i) :
    ∀ (f pos : Nat), loop fixed c width slack n f pos = loop fixed c' width slack n f pos := by
  intro f
  induction f with
  | zero => intro pos; rfl
  | succ f ih =>
    intro pos
    by_cases hpos : pos < n
    · by_cases hlast : n - pos ≤ width
      · have e : lastStart fixed c width slack n pos = lastStart fixed c' width slack n pos := by
          unfold lastStart
          rw [snapped_congr _ _ _ (Nat.sub_le _ _) h]
        rw [loop_last _ _ _ _ _ _ _ hpos hlast, loop_last _ _ _ _ _ _ _ hpos hlast, e]
      · rw [loop_step _ _ _ _ _ _ _ hpos hlast, loop_step _ _ _ _ _ _ _ hpos hlast,
          cut_congr width slack pos (fun k hk => h k (by omega)), skip_congr n h, ih]
    · rw [loop_done _ _ _ _ _ _ _ hpos, loop_done _ _ _ _ _ _ _ hpos]

/-- The tiles depend only on the characters below `n`. Both versions. -/
theorem tiles_reads (fixed : Bool) {c c' : Nat → Bool} (width start n : Nat)
    (h : ∀ i, i < n → c i = c' i) : tiles fixed c width start n = tiles fixed c' width start n := by
  unfold tiles
  by_cases hw : 0 < width ∧ width < n - start
  · rw [ite_eq_left hw, ite_eq_left hw, loop_congr fixed _ n h]
  · rw [ite_eq_right hw, ite_eq_right hw]

/-! ### The code before the fix, refuted -/

/-- 20 x "a", "b", " ", 18 x "c". -/
def a20_b_sp_c18 : List Bool := List.replicate 21 false ++ [true] ++ List.replicate 18 false

/-- Width 20: the first tile is cut hard at 20, the last is snapped from 20 forward to 22, just
after the space, and "b" at index 20 is in no tile. With the fix the last tile starts at 20. -/
theorem current_misses :
    tiles false (ws a20_b_sp_c18) 20 0 40 = [(0, 20), (22, 40)]
      ∧ ws a20_b_sp_c18 20 = false
      ∧ tiles true (ws a20_b_sp_c18) 20 0 40 = [(0, 20), (20, 40)] := by
  decide

/-- 15 x "a", "b", " ", 13 x "c". -/
def a15_b_sp_c13 : List Bool := List.replicate 16 false ++ [true] ++ List.replicate 13 false

/-- The same at width 15, the smallest width whose slack (3) lets `snapped` pass a character. -/
theorem current_misses_15 :
    tiles false (ws a15_b_sp_c13) 15 0 30 = [(0, 15), (17, 30)]
      ∧ ws a15_b_sp_c13 15 = false
      ∧ tiles true (ws a15_b_sp_c13) 15 0 30 = [(0, 15), (15, 30)] := by
  decide

/-- "aa" and two spaces at width 1: the tiles are 0..<1 and 1..<2 and the last ends at 2, not
at 4, in both versions. Only whitespace is left out. -/
theorem last_not_at_end :
    tiles false (ws [false, false, true, true]) 1 0 4 = [(0, 1), (1, 2)]
      ∧ tiles true (ws [false, false, true, true]) 1 0 4 = [(0, 1), (1, 2)] := by
  decide

end Omni.Tiles
