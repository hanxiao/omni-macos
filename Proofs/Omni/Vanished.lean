import Omni.Bytes

/-
The watcher's gone paths (Sources/OmniKit/Indexer.swift: `vanishedTopmost`, `rootAncestry`,
`classifyTopmost`, applied by `removeVanished` and by `update`).

INVARIANT. (a) The topmost set is the gone paths no other gone path holds. (b) After a finished
batch no stored row remains at or under a gone path, roots excepted: a gone path under a gone
folder is not looked at again (`settledGone`), so the folder's delete has to take it.

Proved here:
  `mem_vanishedTopmost`  (a): a path is topmost exactly when it is gone, not under a missing root,
                         and no absorbing path holds it (`Holds`, which is the loop's own test);
  `mem_cuts`             `rootAncestry` is each root and each folder above it, never "" or "/";
  `gone_rows_removed`    (b), under the hypothesis that no topmost gone path which is a stored
                         file has a stored path strictly under it;
  `gone_rows_removed_of_no_file_above`  the same from a property of the store alone: no stored
                         file path is a folder above another stored file path.
Refuted, for the code before 2026-12-14: (b) without that hypothesis (`stale_file_row_keeps_child`): gone = {"/r/x", "/r/x/y"},
rows at "/r/x" and "/r/x/y", root "/r". "/r/x/y" is held by "/r/x", "/r/x" is a stored file so only
that path is deleted, and "/r/x/y" stays.
Proved for the fix, which the Swift has (`classifyRestFixed`: a topmost path that is a stored file is asked about as a
folder too): `gone_rows_removed_fixed`, (b) with no hypothesis on the store, and
`fixed_removes_child` on the refuting input.
The hypothesis is shown necessary on that one input only. A general converse is not proved.

HOW THE MODEL MAPS TO THE SWIFT.
- Paths are bytes. Swift's Set lookups, `hasPrefix` and `lastIndex(of: "/")` compare Strings by
  canonical equivalence; the two agree on paths in one normal form.
- THE HASH. The loop tests `hashes.contains(h) && absorbing.contains(prefix)`. On bytes the
  second implies the first (the hash of a member is in the hash set), so the model keeps the
  membership test alone. In the Swift a prefix equal to an absorbing path as a String but not as
  bytes misses the hash and is left topmost.
- `missing` (roots that `access` does not find, or a screen history still pending) is a parameter.
- The store is the list of file paths it holds. `known[path] != nil` is membership;
  `foldersWithRows` keeps a folder that is not "" or "/" and has a stored path strictly under it
  (the SQL set of FolderDelete.lean); `deletePaths` removes the exact paths and
  `deleteUnderFolder` what is strictly under the folder. A file row with no chunk rows is not
  told apart from one with rows.
- Only the gone half of `update` is modelled, for a batch that finished (`finished == true`).
-/
namespace Omni.Vanished
open Omni

/-! ### Cutting a path at a slash -/

theorem getElem?_append_slash (a rest : Path) : (a ++ slash :: rest)[a.length]? = some slash := by
  rw [List.getElem?_append_right (Nat.le_refl _)]
  simp

theorem take_append_slash (a rest : Path) : (a ++ slash :: rest).take a.length = a :=
  List.take_left' rfl

/-- The folders above `p`, as the loop of `rootAncestry` finds them:
`while let slash = q.lastIndex(of: "/"), slash > q.startIndex { q = q[..<slash]; out.insert(String(q)) }`. -/
def cuts (p : Path) : List Path :=
  ((List.range p.length).filter (fun j => decide (0 < j) && p[j]? == some slash)).map (fun j => p.take j)

/-- `Indexer.rootAncestry(roots)`: each root and every folder above it. -/
def rootAncestry (roots : List Path) : List Path := roots.flatMap (fun r => r :: cuts r)

/-- The folders above `p` are its non-empty prefixes that a slash follows. -/
theorem mem_cuts (p a : Path) : a ∈ cuts p ↔ a ≠ [] ∧ ∃ rest, p = a ++ slash :: rest := by
  simp only [cuts, List.mem_map, List.mem_filter, List.mem_range, Bool.and_eq_true, decide_eq_true_eq,
    beq_iff_eq]
  constructor
  · intro ⟨j, ⟨_, h0, hs⟩, ha⟩
    obtain ⟨hlt, hv⟩ := List.getElem?_eq_some_iff.mp hs
    have hd := List.drop_eq_getElem_cons hlt
    rw [hv] at hd
    refine ⟨?_, p.drop (j + 1), ?_⟩
    · intro e
      have := congrArg List.length (ha.trans e)
      simp only [List.length_take, List.length_nil] at this
      omega
    · rw [← ha, ← hd, List.take_append_drop]
  · intro ⟨hne, rest, hp⟩
    have hpos : 0 < a.length := by
      cases a with
      | nil => exact absurd rfl hne
      | cons _ _ => simp
    refine ⟨a.length, ⟨?_, hpos, ?_⟩, ?_⟩
    · rw [hp]; simp only [List.length_append, List.length_cons]; omega
    · rw [hp]; exact getElem?_append_slash a rest
    · rw [hp]; exact take_append_slash a rest

/-! ### `vanishedTopmost` -/

/-- `missing.isEmpty ? gone : gone.filter { p in !missingDirs.contains { p.hasPrefix($0) } }`,
with `missingDirs = missing.map { $0 + "/" }`. -/
def goneKept (missing gone : List Path) : List Path :=
  if missing.isEmpty then gone else gone.filter (fun p => !missing.any (fun m => (m ++ [slash]).isPrefixOf p))

/-- `gone.filter { !rootAncestry.contains($0) }` -/
def absorbing (anc gone : List Path) : List Path := gone.filter (fun p => !anc.contains p)

/-- The inner loop over `p.utf8`: a "/" at index `i`, `i > 1`, `i < n - 1`, and the bytes before
it an absorbing path. -/
def held (abs : List Path) (p : Path) : Bool :=
  (List.range p.length).any (fun i =>
    p[i]? == some slash && decide (1 < i) && decide (i < p.length - 1) && abs.contains (p.take i))

/-- The rest of `vanishedTopmost`, from `guard !absorbing.isEmpty else { return Array(gone) }` on. -/
def topmostOf (anc g : List Path) : List Path :=
  if (absorbing anc g).isEmpty then g else g.filter (fun p => !held (absorbing anc g) p)

/-- `Indexer.vanishedTopmost(gone, roots:)`. -/
def vanishedTopmost (missing roots gone : List Path) : List Path :=
  topmostOf (rootAncestry roots) (goneKept missing gone)

/-- `a` holds `p`: `a` is two bytes or more, and `p` is `a`, a slash, and something after it. -/
def Holds (a p : Path) : Prop := 2 ≤ a.length ∧ ∃ rest, rest ≠ [] ∧ p = a ++ slash :: rest

theorem held_iff (abs : List Path) (p : Path) : held abs p = true ↔ ∃ a ∈ abs, Holds a p := by
  constructor
  · intro h
    obtain ⟨i, _, hc⟩ := List.any_eq_true.mp h
    simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq, List.contains_iff_mem] at hc
    obtain ⟨⟨⟨hs, h1⟩, h2⟩, hm⟩ := hc
    obtain ⟨hlt, hv⟩ := List.getElem?_eq_some_iff.mp hs
    have hd := List.drop_eq_getElem_cons hlt
    rw [hv] at hd
    refine ⟨p.take i, hm, ?_, p.drop (i + 1), ?_, ?_⟩
    · rw [List.length_take]; omega
    · intro e
      have := congrArg List.length e
      simp only [List.length_drop, List.length_nil] at this
      omega
    · rw [← hd, List.take_append_drop]
  · intro ⟨a, ha, h2, rest, hr, hp⟩
    apply List.any_eq_true.mpr
    have hlen : p.length = a.length + 1 + rest.length := by
      rw [hp]; simp only [List.length_append, List.length_cons]; omega
    have hrest : 0 < rest.length := by
      cases rest with
      | nil => exact absurd rfl hr
      | cons _ _ => simp
    refine ⟨a.length, List.mem_range.mpr (by omega), ?_⟩
    simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq, List.contains_iff_mem]
    refine ⟨⟨⟨?_, by omega⟩, by omega⟩, ?_⟩
    · rw [hp]; exact getElem?_append_slash a rest
    · rw [hp, take_append_slash]; exact ha

theorem mem_goneKept (missing gone : List Path) (p : Path) :
    p ∈ goneKept missing gone ↔ p ∈ gone ∧ ∀ m ∈ missing, ¬ (m ++ [slash]) <+: p := by
  unfold goneKept
  split
  · rename_i h
    have hm : missing = [] := by simpa using h
    simp [hm]
  · simp [List.isPrefixOf_iff_prefix]

theorem mem_absorbing (anc g : List Path) (a : Path) : a ∈ absorbing anc g ↔ a ∈ g ∧ a ∉ anc := by
  simp [absorbing]

theorem mem_topmostOf (anc g : List Path) (p : Path) :
    p ∈ topmostOf anc g ↔ p ∈ g ∧ ∀ a ∈ absorbing anc g, ¬ Holds a p := by
  simp only [topmostOf]
  split
  · rename_i he
    have hnil : absorbing anc g = [] := by simpa using he
    rw [hnil]
    simp
  · rw [List.mem_filter]
    have hh := held_iff (absorbing anc g) p
    constructor
    · intro ⟨h1, h2⟩
      refine ⟨h1, fun a ha hol => ?_⟩
      have ht : held (absorbing anc g) p = true := hh.mpr ⟨a, ha, hol⟩
      simp [ht] at h2
    · intro ⟨h1, h2⟩
      refine ⟨h1, ?_⟩
      cases hc : held (absorbing anc g) p with
      | false => rfl
      | true =>
        obtain ⟨a, ha, hol⟩ := hh.mp hc
        exact absurd hol (h2 a ha)

/-- (a) THE TOPMOST SET: the gone paths, less those under a missing root, that no absorbing path
holds. Absorbing: gone, not under a missing root, and not a root or a folder above one. -/
theorem mem_vanishedTopmost (missing roots gone : List Path) (p : Path) :
    p ∈ vanishedTopmost missing roots gone ↔
      p ∈ goneKept missing gone ∧
      ∀ a ∈ absorbing (rootAncestry roots) (goneKept missing gone), ¬ Holds a p :=
  mem_topmostOf _ _ p

/-! ### Every held path has a topmost holder -/

theorem holds_length {a p : Path} (h : Holds a p) : a.length < p.length := by
  obtain ⟨_, rest, _, hp⟩ := h
  rw [hp]; simp only [List.length_append, List.length_cons]; omega

theorem holds_trans {a b p : Path} (h1 : Holds a b) (h2 : Holds b p) : Holds a p := by
  obtain ⟨ha, r1, _, hb⟩ := h1
  obtain ⟨_, r2, _, hp⟩ := h2
  refine ⟨ha, r1 ++ slash :: r2, by simp, ?_⟩
  rw [hp, hb]; simp

theorem exists_top_holder (abs : List Path) (p : Path) : ∀ (n : Nat) (a : Path), a.length ≤ n → a ∈ abs →
    Holds a p → ∃ t ∈ abs, Holds t p ∧ held abs t = false := by
  intro n
  induction n with
  | zero =>
    intro a hl _ hh
    have := hh.1
    omega
  | succ n ih =>
    intro a hl ha hh
    cases hheld : held abs a with
    | false => exact ⟨a, ha, hh, hheld⟩
    | true =>
      obtain ⟨b, hb, hba⟩ := (held_iff abs a).mp hheld
      have := holds_length hba
      exact ih b (by omega) hb (holds_trans hba hh)

/-- At the gone path or under it. -/
def AtOrUnder (p q : Path) : Prop := q = p ∨ (p ++ [slash]) <+: q

theorem under_of_holds {a p q : Path} (h : Holds a p) (hq : AtOrUnder p q) : (a ++ [slash]) <+: q := by
  obtain ⟨_, rest, _, hp⟩ := h
  have hap : (a ++ [slash]) <+: p := ⟨rest, by rw [hp]; simp⟩
  rcases hq with hq | hq
  · rw [hq]; exact hap
  · exact hap.trans ((List.prefix_append p [slash]).trans hq)

theorem top_of_not_held {anc g : List Path} {a : Path} (ha : a ∈ g) (h : held (absorbing anc g) a = false) :
    a ∈ topmostOf anc g := by
  refine (mem_topmostOf anc g a).mpr ⟨ha, fun b hb hol => ?_⟩
  have ht := (held_iff (absorbing anc g) a).mpr ⟨b, hb, hol⟩
  rw [h] at ht
  cases ht

/-- What is at or under a gone path that is not a root or above one is at or under a topmost
path that is not a root or above one. -/
theorem covered_by_top (anc g : List Path) {p : Path} (hp : p ∈ g) (hanc : p ∉ anc) (h0 : p ≠ [])
    (h1 : p ≠ [slash]) :
    ∃ t ∈ topmostOf anc g, t ∉ anc ∧ t ≠ [] ∧ t ≠ [slash] ∧ ∀ q, AtOrUnder p q → AtOrUnder t q := by
  cases hh : held (absorbing anc g) p with
  | false => exact ⟨p, top_of_not_held hp hh, hanc, h0, h1, fun q hq => hq⟩
  | true =>
    obtain ⟨a, ha, hol⟩ := (held_iff _ p).mp hh
    obtain ⟨t, ht, hth, htn⟩ := exists_top_holder (absorbing anc g) p a.length a (Nat.le_refl _) ha hol
    have htm := (mem_absorbing anc g t).mp ht
    refine ⟨t, top_of_not_held htm.1 htn, htm.2, ?_, ?_, fun q hq => Or.inr (under_of_holds hth hq)⟩
    · intro e
      have := hth.1
      rw [e] at this
      simp at this
    · intro e
      have := hth.1
      rw [e] at this
      simp at this

/-! ### The classification and the deletes -/

/-- Strictly under the folder: what `StoreSchema.fileIDsUnderFolder` names. -/
def under (f q : Path) : Bool := (f ++ [slash]).isPrefixOf q

theorem under_iff (f q : Path) : under f q = true ↔ (f ++ [slash]) <+: q := by
  simp [under, List.isPrefixOf_iff_prefix]

/-- `VectorStore.foldersWithRows(_:)`: `for folder in slice where !folder.isEmpty && folder != "/"`,
kept when a row lies under it. -/
def foldersWithRows (stored rest : List Path) : List Path :=
  rest.filter (fun f => !(f == []) && !(f == [slash]) && stored.any (under f))

/-- `if known[path] != nil { files.insert(path) }` -/
def classifyFiles (stored topmost : List Path) : List Path := topmost.filter (fun p => stored.contains p)

/-- `else if rootAncestry.contains(path) { /* rows kept */ } else { rest.append(path) }` -/
def classifyRest (anc stored topmost : List Path) : List Path :=
  topmost.filter (fun p => !stored.contains p && !anc.contains p)

/-- `Indexer.classifyTopmost(_:known:roots:)`: `(files, store.foldersWithRows(rest))`. -/
def classifyTopmost (anc stored topmost : List Path) : List Path × List Path :=
  (classifyFiles stored topmost, foldersWithRows stored (classifyRest anc stored topmost))

/-- `store.deletePaths(files)`, then `for folder in folders { store.deleteUnderFolder(folder) }`. -/
def applyDeletes (stored files folders : List Path) : List Path :=
  stored.filter (fun q => !files.contains q && !folders.any (fun f => under f q))

/-- The store after a finished batch's gone paths. -/
def afterBatch (missing roots stored gone : List Path) : List Path :=
  applyDeletes stored (classifyFiles stored (vanishedTopmost missing roots gone))
    (foldersWithRows stored (classifyRest (rootAncestry roots) stored (vanishedTopmost missing roots gone)))

theorem afterBatch_eq (missing roots stored gone : List Path) :
    afterBatch missing roots stored gone =
      applyDeletes stored (classifyTopmost (rootAncestry roots) stored (vanishedTopmost missing roots gone)).1
        (classifyTopmost (rootAncestry roots) stored (vanishedTopmost missing roots gone)).2 := rfl

theorem mem_applyDeletes (stored files folders : List Path) (q : Path) :
    q ∈ applyDeletes stored files folders ↔ q ∈ stored ∧ q ∉ files ∧ ∀ f ∈ folders, under f q = false := by
  simp [applyDeletes]

theorem mem_foldersWithRows (stored rest : List Path) (f : Path) :
    f ∈ foldersWithRows stored rest ↔ f ∈ rest ∧ f ≠ [] ∧ f ≠ [slash] ∧ ∃ x ∈ stored, under f x = true := by
  simp [foldersWithRows, and_assoc]

/-- A path whose stored row is named as a file, and which is named as a folder when rows lie
under it, has nothing left at or under it. -/
theorem not_under_after {t q : Path} {s fs fo : List Path}
    (hfile : t ∈ s → t ∈ fs) (hfolder : (∃ x ∈ s, under t x = true) → t ∈ fo)
    (hq : q ∈ applyDeletes s fs fo) : ¬ AtOrUnder t q := by
  obtain ⟨hs, hnf, hnu⟩ := (mem_applyDeletes s fs fo q).mp hq
  intro h
  rcases h with h | h
  · rw [h] at hs hnf
    exact hnf (hfile hs)
  · have hu : under t q = true := (under_iff t q).mpr h
    have hx := hnu t (hfolder ⟨q, hs, hu⟩)
    rw [hu] at hx
    cases hx

/-- (b), FOR THE CODE BEFORE THE FIX. No stored row is left at or under a gone path that is not a root
or a folder above one, PROVIDED no topmost gone path which is itself a stored file has a stored
path strictly under it. -/
theorem gone_rows_removed (missing roots stored gone : List Path)
    (H : ∀ t ∈ vanishedTopmost missing roots gone, t ∈ stored → ∀ x ∈ stored, ¬ (t ++ [slash]) <+: x)
    {p q : Path} (hp : p ∈ goneKept missing gone) (hanc : p ∉ rootAncestry roots)
    (h0 : p ≠ []) (h1 : p ≠ [slash]) (hq : q ∈ afterBatch missing roots stored gone) :
    ¬ AtOrUnder p q := by
  obtain ⟨t, ht, htanc, ht0, ht1, hcov⟩ :=
    covered_by_top (rootAncestry roots) (goneKept missing gone) hp hanc h0 h1
  intro hpq
  refine not_under_after (t := t) ?_ ?_ hq (hcov q hpq)
  · intro hs
    exact List.mem_filter.mpr ⟨ht, by simpa using hs⟩
  · intro ⟨x, hx, hu⟩
    have hts : t ∉ stored := fun hs => H t ht hs x hx ((under_iff t x).mp hu)
    exact (mem_foldersWithRows _ _ t).mpr
      ⟨List.mem_filter.mpr ⟨ht, by simp [hts, htanc]⟩, ht0, ht1, x, hx, hu⟩

/-- No stored file path is a folder above another stored file path. -/
def NoFileAbove (stored : List Path) : Prop := ∀ a ∈ stored, ∀ x ∈ stored, ¬ (a ++ [slash]) <+: x

/-- (b) from a property of the store alone. -/
theorem gone_rows_removed_of_no_file_above (missing roots stored gone : List Path) (H : NoFileAbove stored)
    {p q : Path} (hp : p ∈ goneKept missing gone) (hanc : p ∉ rootAncestry roots)
    (h0 : p ≠ []) (h1 : p ≠ [slash]) (hq : q ∈ afterBatch missing roots stored gone) :
    ¬ AtOrUnder p q :=
  gone_rows_removed missing roots stored gone (fun t _ hs x hx => H t hs x hx) hp hanc h0 h1 hq

/-- REFUTED: (b) with no hypothesis. Root "/r", gone = {"/r/x", "/r/x/y"}, stored rows at "/r/x"
(a stale file row: the path is a folder now) and "/r/x/y". The batch leaves "/r/x/y". -/
theorem stale_file_row_keeps_child :
    afterBatch [] [[47, 114]] [[47, 114, 47, 120], [47, 114, 47, 120, 47, 121]]
        [[47, 114, 47, 120], [47, 114, 47, 120, 47, 121]]
      = [[47, 114, 47, 120, 47, 121]] := by
  decide

/-! ### The fix -/

/-- THE FIX in `classifyTopmost`: a topmost path that is a stored file is still a file, and is
ALSO asked about as a folder unless it is a root or above one:
```
if known[path] != nil { files.insert(path) }
if !rootAncestry.contains(path) { rest.append(path) }
``` -/
def classifyRestFixed (anc topmost : List Path) : List Path := topmost.filter (fun p => !anc.contains p)

def afterBatchFixed (missing roots stored gone : List Path) : List Path :=
  applyDeletes stored (classifyFiles stored (vanishedTopmost missing roots gone))
    (foldersWithRows stored (classifyRestFixed (rootAncestry roots) (vanishedTopmost missing roots gone)))

/-- (b), FOR THE FIX, with no hypothesis on the store. -/
theorem gone_rows_removed_fixed (missing roots stored gone : List Path)
    {p q : Path} (hp : p ∈ goneKept missing gone) (hanc : p ∉ rootAncestry roots)
    (h0 : p ≠ []) (h1 : p ≠ [slash]) (hq : q ∈ afterBatchFixed missing roots stored gone) :
    ¬ AtOrUnder p q := by
  obtain ⟨t, ht, htanc, ht0, ht1, hcov⟩ :=
    covered_by_top (rootAncestry roots) (goneKept missing gone) hp hanc h0 h1
  intro hpq
  refine not_under_after (t := t) ?_ ?_ hq (hcov q hpq)
  · intro hs
    exact List.mem_filter.mpr ⟨ht, by simpa using hs⟩
  · intro ⟨x, hx, hu⟩
    exact (mem_foldersWithRows _ _ t).mpr
      ⟨List.mem_filter.mpr ⟨ht, by simp [htanc]⟩, ht0, ht1, x, hx, hu⟩

/-- The refuting input, through the fix: nothing is left. -/
theorem fixed_removes_child :
    afterBatchFixed [] [[47, 114]] [[47, 114, 47, 120], [47, 114, 47, 120, 47, 121]]
        [[47, 114, 47, 120], [47, 114, 47, 120, 47, 121]] = [] := by
  decide

end Omni.Vanished
