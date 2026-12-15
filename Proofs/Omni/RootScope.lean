import Omni.Bytes

/-
The crawl roots (Sources/OmniKit/RootScope.swift: `canonical`, `covers`) and the root list the
fast walk starts from (Sources/OmniKit/FileCrawler.swift: `walkBulk`).

INVARIANT. No root covers another, so every path is under at most one root and the walk reaches
every file once. BulkDirWalker pushes each root on one shared stack and has no notion of one root
holding another: a root listed twice, or a root inside another, is a tree walked twice.

Proved here:
  `canonical_subset`        every result is one of the inputs;
  `canonical_apart`         no two results cover each other, in either direction;
  `canonical_nodup`         no result is repeated;
  `canonical_no_cover`      a result that covers a result is that result;
  `canonical_covers_input`  every input is covered by some result;
  `canonical_cover_unique`  any path at all is covered by at most one result;
  `canonical_input_unique`  so each input has exactly one result covering it.
Refuted: "the walk's root list has no repeated path" (`walkRoots_repeats`, and on concrete bytes
`walkRoots_repeats_AL`): two roots that resolve to one real path both stay.
Proved for the fix, which the Swift has and which keeps one entry per resolved path (`walkRootsFixed`):
  `walkRootsFixed_nodup`, `mem_walkRootsFixed` (the same paths as `canonical`, nothing lost),
  `walkRootsFixed_cover_unique` (a path is under at most one of the walk's roots).

HOW THE MODEL MAPS TO THE SWIFT. A path is a list of units and the Swift is followed line for
line. `count` is the length of the list, `hasPrefix` is list prefix, `+ "/"` appends one unit and
`==` is equality of lists. For ASCII paths the units are bytes. Swift counts and compares
Characters under canonical equivalence, and the proofs hold for that reading as well (a unit is
then one Character) because they use nothing about the units but equality. `sorted` is modelled
as an insertion sort by the same comparison: Swift's sort is another algorithm, and the proofs use
only what every correct sort gives (the same elements, lengths never decreasing). The tie break
`$0.path < $1.path` is modelled by `blt`; no theorem depends on it. `realpath` is an arbitrary
function from paths to paths, which also covers the fallback to the unresolved path.
-/
namespace Omni.RootScope
open Omni

/-! ### `covers` -/

/-- `ancestor.hasSuffix("/") ? ancestor : ancestor + "/"` -/
def dirPrefix (a : Path) : Path := if a.getLast? = some slash then a else a ++ [slash]

/-- `RootScope.covers(ancestor, path)`:
`path == ancestor || path.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")`. -/
def covers (a p : Path) : Bool := p == a || (dirPrefix a).isPrefixOf p

theorem covers_iff (a p : Path) : covers a p = true ↔ p = a ∨ dirPrefix a <+: p := by
  simp [covers, List.isPrefixOf_iff_prefix]

theorem covers_refl (a : Path) : covers a a = true := by simp [covers]

theorem dirPrefix_cases (a : Path) : dirPrefix a = a ∨ dirPrefix a = a ++ [slash] := by
  unfold dirPrefix
  split <;> simp

theorem prefix_dirPrefix (a : Path) : a <+: dirPrefix a := by
  rcases dirPrefix_cases a with h | h <;> rw [h]
  · exact List.prefix_refl a
  · exact List.prefix_append a _

/-- A root is a prefix of everything it covers. -/
theorem covers_prefix {a p : Path} (h : covers a p = true) : a <+: p := by
  rcases (covers_iff a p).mp h with h | h
  · rw [h]; exact List.prefix_refl a
  · exact (prefix_dirPrefix a).trans h

theorem covers_length {a p : Path} (h : covers a p = true) : a.length ≤ p.length :=
  (covers_prefix h).length_le

/-- What a root covers that is no longer than the root is the root. This is why sorting by length
makes one pass enough: a later root can cover an earlier one only by being it. -/
theorem covers_eq_of_length {a p : Path} (h : covers a p = true) (hl : p.length ≤ a.length) : p = a := by
  have hp := covers_prefix h
  have := hp.length_le
  exact (hp.eq_of_length (by omega)).symm

theorem covers_of_dirPrefix_prefix {a b : Path} (h : dirPrefix a <+: dirPrefix b) :
    covers a b = true ∨ covers b a = true := by
  rcases dirPrefix_cases b with hb | hb
  · rw [hb] at h
    exact Or.inl ((covers_iff a b).mpr (Or.inr h))
  · rw [hb] at h
    rcases List.prefix_concat_iff.mp h with h | h
    · rcases dirPrefix_cases a with ha | ha
      · -- a ends in a slash and is b ++ "/"
        right
        rw [covers_iff]
        right
        rw [hb, ← h, ha]
        exact List.prefix_refl a
      · rw [ha] at h
        have hab : a = b := List.append_cancel_right h
        rw [hab]
        exact Or.inl (covers_refl b)
    · exact Or.inl ((covers_iff a b).mpr (Or.inr h))

/-- Two roots that cover one path lie on one line: one covers the other. -/
theorem covers_chain {a b p : Path} (ha : covers a p = true) (hb : covers b p = true) :
    covers a b = true ∨ covers b a = true := by
  rcases (covers_iff a p).mp ha with h | ha'
  · rw [h] at hb; exact Or.inr hb
  · rcases (covers_iff b p).mp hb with h | hb'
    · rw [h] at ha; exact Or.inl ha
    · rcases List.prefix_or_prefix_of_prefix ha' hb' with h | h
      · exact covers_of_dirPrefix_prefix h
      · exact (covers_of_dirPrefix_prefix h).symm

/-! ### The sort -/

/-- `$0.path.count != $1.path.count ? $0.path.count < $1.path.count : $0.path < $1.path` -/
def lt (a b : Path) : Bool := if a.length ≠ b.length then decide (a.length < b.length) else blt a b

/-- `sorted`, as an insertion sort by `lt`. -/
def insertSorted (r : Path) : List Path → List Path
  | [] => [r]
  | x :: xs => if lt r x then r :: x :: xs else x :: insertSorted r xs

def sortRoots : List Path → List Path
  | [] => []
  | x :: xs => insertSorted x (sortRoots xs)

theorem lt_length {a b : Path} (h : lt a b = true) : a.length ≤ b.length := by
  unfold lt at h
  split at h
  · have := of_decide_eq_true h; omega
  · rename_i hne
    have : a.length = b.length := Decidable.of_not_not hne
    omega

theorem not_lt_length {a b : Path} (h : lt a b = false) : b.length ≤ a.length := by
  unfold lt at h
  split at h
  · rename_i hne
    have := of_decide_eq_false h
    omega
  · rename_i hne
    have : a.length = b.length := Decidable.of_not_not hne
    omega

theorem mem_insertSorted (r : Path) (l : List Path) (y : Path) : y ∈ insertSorted r l ↔ y = r ∨ y ∈ l := by
  induction l with
  | nil => simp [insertSorted]
  | cons x xs ih =>
    simp only [insertSorted]
    split
    · simp
    · rw [List.mem_cons, ih, List.mem_cons]
      constructor <;> (intro h; rcases h with h | h | h <;> simp [h])

theorem mem_sortRoots (l : List Path) (y : Path) : y ∈ sortRoots l ↔ y ∈ l := by
  induction l with
  | nil => simp [sortRoots]
  | cons x xs ih => simp [sortRoots, mem_insertSorted, ih]

/-- Lengths never decrease along the list. -/
abbrev ByLength (l : List Path) : Prop := l.Pairwise (fun a b => a.length ≤ b.length)

theorem insertSorted_sorted (r : Path) (l : List Path) (h : ByLength l) : ByLength (insertSorted r l) := by
  induction l with
  | nil => simp [insertSorted]
  | cons x xs ih =>
    have h' := List.pairwise_cons.mp h
    simp only [insertSorted]
    split
    · rename_i hlt
      have hrx := lt_length hlt
      refine List.pairwise_cons.mpr ⟨fun y hy => ?_, h⟩
      rcases List.mem_cons.mp hy with hy | hy
      · rw [hy]; exact hrx
      · exact Nat.le_trans hrx (h'.1 y hy)
    · rename_i hlt
      have hxr : x.length ≤ r.length := not_lt_length (by simpa using hlt)
      refine List.pairwise_cons.mpr ⟨fun y hy => ?_, ih h'.2⟩
      rcases (mem_insertSorted r xs y).mp hy with hy | hy
      · rw [hy]; exact hxr
      · exact h'.1 y hy

theorem sortRoots_sorted (l : List Path) : ByLength (sortRoots l) := by
  induction l with
  | nil => simp [sortRoots]
  | cons x xs ih =>
    simp only [sortRoots]
    exact insertSorted_sorted x _ ih

/-! ### `canonical` -/

/-- One turn of `for r in sorted where !out.contains(where: { covers($0.path, r.path) }) { out.append(r) }`. -/
def step (out : List Path) (r : Path) : List Path :=
  if out.any (fun o => covers o r) then out else out ++ [r]

/-- The loop of `RootScope.canonical` over an already sorted list. -/
def canonicalOf (sorted : List Path) : List Path := sorted.foldl step []

/-- `RootScope.canonical(_:)`. -/
def canonical (urls : List Path) : List Path := canonicalOf (sortRoots urls)

/-- Neither covers the other. -/
def Apart (a b : Path) : Prop := covers a b = false ∧ covers b a = false

/-- The loop's invariant. `done` is what the loop has passed, `rest` what is left. -/
theorem fold_inv (rest : List Path) : ∀ (out done : List Path),
    (∀ o ∈ out, o ∈ done) →
    (∀ d ∈ done, ∃ o ∈ out, covers o d = true) →
    out.Pairwise Apart →
    (∀ d ∈ done, ∀ r ∈ rest, d.length ≤ r.length) →
    ByLength rest →
    (∀ o ∈ rest.foldl step out, o ∈ done ∨ o ∈ rest) ∧
    (∀ d, d ∈ done ∨ d ∈ rest → ∃ o ∈ rest.foldl step out, covers o d = true) ∧
    (rest.foldl step out).Pairwise Apart := by
  induction rest with
  | nil =>
    intro out done h1 h2 h3 _ _
    refine ⟨fun o ho => Or.inl (h1 o ho), fun d hd => ?_, h3⟩
    rcases hd with hd | hd
    · exact h2 d hd
    · cases hd
  | cons r rest ih =>
    intro out done h1 h2 h3 hs hr
    rw [List.foldl_cons]
    have hr' := List.pairwise_cons.mp hr
    have key : (∀ o ∈ step out r, o ∈ done ++ [r]) ∧
        (∀ d ∈ done ++ [r], ∃ o ∈ step out r, covers o d = true) ∧ (step out r).Pairwise Apart := by
      unfold step
      split
      · rename_i hany
        refine ⟨fun o ho => List.mem_append_left _ (h1 o ho), fun d hd => ?_, h3⟩
        rcases List.mem_append.mp hd with hd | hd
        · exact h2 d hd
        · have hdr : d = r := by simpa using hd
          rw [hdr]
          exact List.any_eq_true.mp hany
      · rename_i hany
        have hno : ∀ o ∈ out, covers o r = false := by
          intro o ho
          cases hc : covers o r with
          | false => rfl
          | true => exact absurd (List.any_eq_true.mpr ⟨o, ho, hc⟩) hany
        refine ⟨fun o ho => ?_, fun d hd => ?_, ?_⟩
        · rcases List.mem_append.mp ho with ho | ho
          · exact List.mem_append_left _ (h1 o ho)
          · exact List.mem_append_right _ ho
        · rcases List.mem_append.mp hd with hd | hd
          · obtain ⟨o, ho, hc⟩ := h2 d hd
            exact ⟨o, List.mem_append_left _ ho, hc⟩
          · have hdr : d = r := by simpa using hd
            rw [hdr]
            exact ⟨r, by simp, covers_refl r⟩
        · rw [List.pairwise_append]
          refine ⟨h3, List.pairwise_singleton _ _, fun o ho b hb => ?_⟩
          have hbr : b = r := by simpa using hb
          rw [hbr]
          refine ⟨hno o ho, ?_⟩
          cases hc : covers r o with
          | false => rfl
          | true =>
            -- r is no shorter than o, so r can cover o only by being o, and then o covers r
            have hlen : o.length ≤ r.length := hs o (h1 o ho) r (by simp)
            have e : o = r := covers_eq_of_length hc hlen
            have hx := hno o ho
            rw [e, covers_refl] at hx
            cases hx
    have hs' : ∀ d ∈ done ++ [r], ∀ x ∈ rest, d.length ≤ x.length := by
      intro d hd x hx
      rcases List.mem_append.mp hd with hd | hd
      · exact hs d hd x (List.mem_cons_of_mem _ hx)
      · have hdr : d = r := by simpa using hd
        rw [hdr]
        exact hr'.1 x hx
    obtain ⟨g1, g2, g3⟩ := ih (step out r) (done ++ [r]) key.1 key.2.1 key.2.2 hs' hr'.2
    refine ⟨fun o ho => ?_, fun d hd => ?_, g3⟩
    · rcases g1 o ho with h | h
      · rcases List.mem_append.mp h with h | h
        · exact Or.inl h
        · have hor : o = r := by simpa using h
          rw [hor]
          exact Or.inr (by simp)
      · exact Or.inr (List.mem_cons_of_mem _ h)
    · apply g2
      rcases hd with hd | hd
      · exact Or.inl (List.mem_append_left _ hd)
      · rcases List.mem_cons.mp hd with hd | hd
        · rw [hd]; exact Or.inl (by simp)
        · exact Or.inr hd

theorem canonicalOf_spec (s : List Path) (hs : ByLength s) :
    (∀ o ∈ canonicalOf s, o ∈ s) ∧ (∀ d ∈ s, ∃ o ∈ canonicalOf s, covers o d = true) ∧
    (canonicalOf s).Pairwise Apart := by
  obtain ⟨g1, g2, g3⟩ := fold_inv s [] [] (by simp) (by simp) List.Pairwise.nil (by simp) hs
  refine ⟨fun o ho => ?_, fun d hd => g2 d (Or.inr hd), g3⟩
  rcases g1 o ho with h | h
  · cases h
  · exact h

/-- Every result is one of the inputs. -/
theorem canonical_subset {urls : List Path} {r : Path} (h : r ∈ canonical urls) : r ∈ urls :=
  (mem_sortRoots urls r).mp ((canonicalOf_spec _ (sortRoots_sorted urls)).1 r h)

/-- NO TWO RESULTS COVER EACH OTHER: any two entries at different places are apart. -/
theorem canonical_apart (urls : List Path) : (canonical urls).Pairwise Apart :=
  (canonicalOf_spec _ (sortRoots_sorted urls)).2.2

/-- EVERY INPUT IS COVERED by some result. -/
theorem canonical_covers_input {urls : List Path} {u : Path} (h : u ∈ urls) :
    ∃ r ∈ canonical urls, covers r u = true :=
  (canonicalOf_spec _ (sortRoots_sorted urls)).2.1 u ((mem_sortRoots urls u).mpr h)

theorem apart_of_mem {l : List Path} (h : l.Pairwise Apart) {a b : Path} (ha : a ∈ l) (hb : b ∈ l)
    (hne : a ≠ b) : Apart a b := by
  induction l with
  | nil => cases ha
  | cons x xs ih =>
    have h' := List.pairwise_cons.mp h
    rcases List.mem_cons.mp ha with ha | ha <;> rcases List.mem_cons.mp hb with hb | hb
    · exact absurd (ha.trans hb.symm) hne
    · rw [ha]; exact h'.1 b hb
    · rw [hb]; exact ⟨(h'.1 a ha).2, (h'.1 a ha).1⟩
    · exact ih h'.2 ha hb

theorem nodup_of_apart {l : List Path} (h : l.Pairwise Apart) : l.Nodup := by
  induction l with
  | nil => exact List.nodup_nil
  | cons x xs ih =>
    have h' := List.pairwise_cons.mp h
    refine List.nodup_cons.mpr ⟨fun hx => ?_, ih h'.2⟩
    have := (h'.1 x hx).1
    rw [covers_refl] at this
    cases this

/-- No result is repeated. -/
theorem canonical_nodup (urls : List Path) : (canonical urls).Nodup := nodup_of_apart (canonical_apart urls)

/-- A result that covers a result is that result. -/
theorem canonical_no_cover {urls : List Path} {a b : Path} (ha : a ∈ canonical urls)
    (hb : b ∈ canonical urls) (h : covers a b = true) : a = b := by
  apply Classical.byContradiction
  intro hne
  have := (apart_of_mem (canonical_apart urls) ha hb hne).1
  rw [h] at this
  cases this

/-- ANY PATH IS COVERED BY AT MOST ONE RESULT. -/
theorem canonical_cover_unique {urls : List Path} {a b p : Path} (ha : a ∈ canonical urls)
    (hb : b ∈ canonical urls) (hap : covers a p = true) (hbp : covers b p = true) : a = b := by
  rcases covers_chain hap hbp with h | h
  · exact canonical_no_cover ha hb h
  · exact (canonical_no_cover hb ha h).symm

/-- Each input has exactly one result covering it. -/
theorem canonical_input_unique {urls : List Path} {u : Path} (h : u ∈ urls) :
    ∃ r ∈ canonical urls, covers r u = true ∧ ∀ r' ∈ canonical urls, covers r' u = true → r' = r := by
  obtain ⟨r, hr, hc⟩ := canonical_covers_input h
  exact ⟨r, hr, hc, fun r' hr' hc' => canonical_cover_unique hr' hr hc' hc⟩

/-! ### The walk's root list -/

/-- The root list `FileCrawler.walkBulk` hands to `BulkDirWalker.walk`:
```
var resolved = roots.map { (url: $0, path: realpath($0.path) ?? $0.path) }
let keep = Set(RootScope.canonical(resolved.map { URL(fileURLWithPath: $0.path) }).map(\.path))
resolved = resolved.filter { keep.contains($0.path) }
BulkDirWalker.walk(roots: resolved.map { $0.path }, ...)
``` -/
def walkRoots (realpath : Path → Path) (roots : List Path) : List Path :=
  let resolved := roots.map realpath
  let keep := canonical resolved
  resolved.filter (fun p => keep.contains p)

/-- REFUTED: the walk's root list can repeat a path. Two roots with one real path both stay,
because the filter keeps every entry whose resolved path is canonical. -/
theorem walkRoots_repeats (realpath : Path → Path) (a b : Path) (h : realpath a = realpath b) :
    walkRoots realpath [a, b] = [realpath a, realpath a] := by
  have hm : realpath a ∈ canonical [realpath a, realpath a] := by
    obtain ⟨r, hr, _⟩ := canonical_covers_input (urls := [realpath a, realpath a]) (u := realpath a) (by simp)
    have hra : r = realpath a := by simpa using canonical_subset hr
    rw [hra] at hr
    exact hr
  simp [walkRoots, ← h, hm]

/-- The same on concrete bytes: roots "/A" and "/L", with "/L" a symlink to "/A". The walk gets
"/A" twice. -/
theorem walkRoots_repeats_AL :
    walkRoots (fun p => if p = [47, 76] then [47, 65] else p) [[47, 65], [47, 76]] = [[47, 65], [47, 65]] := by
  decide

/-- `var seen = Set<String>(); xs.filter { seen.insert($0).inserted }`: the first of each path
stays (`RootScope.dedupe` is this function). -/
def dedupeFrom (seen : List Path) : List Path → List Path
  | [] => []
  | x :: xs => if seen.contains x then dedupeFrom seen xs else x :: dedupeFrom (x :: seen) xs

theorem mem_dedupeFrom (l : List Path) : ∀ (seen : List Path) (y : Path),
    y ∈ dedupeFrom seen l ↔ y ∈ l ∧ y ∉ seen := by
  induction l with
  | nil => intro seen y; simp [dedupeFrom]
  | cons x xs ih =>
    intro seen y
    simp only [dedupeFrom]
    split
    · rename_i hx
      have hx' : x ∈ seen := by simpa using hx
      rw [ih]
      constructor
      · intro ⟨h1, h2⟩
        exact ⟨List.mem_cons_of_mem _ h1, h2⟩
      · intro ⟨h1, h2⟩
        rcases List.mem_cons.mp h1 with h1 | h1
        · rw [h1] at h2; exact absurd hx' h2
        · exact ⟨h1, h2⟩
    · rename_i hx
      have hx' : x ∉ seen := by simpa using hx
      rw [List.mem_cons, ih]
      constructor
      · intro h
        rcases h with h | ⟨h1, h2⟩
        · rw [h]; exact ⟨by simp, hx'⟩
        · exact ⟨List.mem_cons_of_mem _ h1, fun h => h2 (List.mem_cons_of_mem _ h)⟩
      · intro ⟨h1, h2⟩
        by_cases e : y = x
        · exact Or.inl e
        · right
          rcases List.mem_cons.mp h1 with h | h
          · exact absurd h e
          · refine ⟨h, fun h' => ?_⟩
            rcases List.mem_cons.mp h' with h'' | h''
            · exact e h''
            · exact h2 h''

theorem dedupeFrom_nodup (l : List Path) : ∀ seen : List Path, (dedupeFrom seen l).Nodup := by
  induction l with
  | nil => intro seen; simp [dedupeFrom]
  | cons x xs ih =>
    intro seen
    simp only [dedupeFrom]
    split
    · exact ih seen
    · refine List.nodup_cons.mpr ⟨fun h => ?_, ih _⟩
      exact ((mem_dedupeFrom xs (x :: seen) x).mp h).2 (by simp)

/-- THE FIX: keep one entry per resolved path.
`var seen = Set<String>()` and
`resolved = resolved.filter { keep.contains($0.path) && seen.insert($0.path).inserted }`. -/
def walkRootsFixed (realpath : Path → Path) (roots : List Path) : List Path :=
  dedupeFrom [] (walkRoots realpath roots)

theorem walkRootsFixed_nodup (realpath : Path → Path) (roots : List Path) :
    (walkRootsFixed realpath roots).Nodup := dedupeFrom_nodup _ []

/-- The fix loses nothing: the walk's roots are exactly the canonical resolved paths. -/
theorem mem_walkRootsFixed (realpath : Path → Path) (roots : List Path) (p : Path) :
    p ∈ walkRootsFixed realpath roots ↔ p ∈ canonical (roots.map realpath) := by
  unfold walkRootsFixed
  rw [mem_dedupeFrom]
  simp only [walkRoots, List.mem_filter, List.contains_iff_mem, List.not_mem_nil, not_false_eq_true, and_true]
  exact ⟨fun h => h.2, fun h => ⟨canonical_subset h, h⟩⟩

/-- With the fix a path is under at most one of the walk's roots. -/
theorem walkRootsFixed_cover_unique {realpath : Path → Path} {roots : List Path} {a b p : Path}
    (ha : a ∈ walkRootsFixed realpath roots) (hb : b ∈ walkRootsFixed realpath roots)
    (hap : covers a p = true) (hbp : covers b p = true) : a = b :=
  canonical_cover_unique ((mem_walkRootsFixed realpath roots a).mp ha)
    ((mem_walkRootsFixed realpath roots b).mp hb) hap hbp

end Omni.RootScope
