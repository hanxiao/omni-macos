import Omni.Bytes

/-
The scan for rows outside every folder the index is for (Sources/OmniKit/StrayScan.swift,
VectorStore.strays; issue #34).

INVARIANT. Every file row is at or under a covered folder. The open path restores it by removing
what is not, and what it removes must be exactly that: a covered row removed is a user's folder
re-embedded, a stray row left is a file served from a folder that was never a source.

Proved here, for paths as bytes:
  `scan_safe`      nothing the scan removes is at or under a covered folder;
  `scan_complete`  every row outside the covered folders is removed, though the scan skips whole
                   trees and never looks at most rows;
  `verdict_beyond` each step resumes past the row it met, so the scan ends.
Refuted: the first version's resume (`v1_misses`), which the generated trees of SymlinkScopeTests
found before this file was written.

The model follows the Swift line for line. Where Swift compares strings by canonical equivalence
(RootScope.covers) the model compares bytes: the two agree on every path whose bytes are in one
normal form, and the Swift takes the tree jump only when the bytes themselves match.
-/
namespace Omni.StrayScan
open Omni

/-- `c.hasSuffix("/") ? String(c.dropLast()) : c` -/
def base (c : Path) : Path := if c.getLast? = some slash then c.dropLast else c

/-- `RootScope.covers(a, p)`: `p == a || p.hasPrefix(a.hasSuffix("/") ? a : a + "/")`. -/
def covers (a p : Path) : Bool := p == a || (base a ++ [slash]).isPrefixOf p

/-- The prefixes of `dir` the loop tries, shallowest first: cut before each '/' past the first
byte, then `dir` itself. -/
def cuts (dir : Path) : List Path :=
  ((List.range dir.length).filter (fun j => decide (1 ≤ j) && dir[j]? == some slash)).map (fun j => dir.take j) ++ [dir]

inductive Verdict where
  | covered
  | folder (folder : Path)
  | filesIn (dir : Path)
  deriving DecidableEq, Repr

structure Resume where
  «from» : Path
  inclusive : Bool
  deriving DecidableEq, Repr

/-- `StrayScan.verdict(_:covered:)`. -/
def verdict (covered : List Path) (dir : Path) : Verdict × Resume :=
  match covered.find? (fun c => covers c dir) with
  | some c =>
    if base c ≠ [] ∧ (base c ++ [slash]).isPrefixOf dir = true then (.covered, ⟨base c ++ [zero], true⟩)
    else (.covered, ⟨dir, false⟩)
  | none =>
    match (cuts dir).find? (fun a => decide (1 < a.length) && !covered.any (fun c => covers a c)) with
    | some a => (.folder a, if a = dir then ⟨dir, false⟩ else ⟨a ++ [zero], true⟩)
    | none => (.filesIn dir, ⟨dir, false⟩)

/-- `WHERE path >= ?1` or `WHERE path > ?1`. -/
def atOrAfter (r : Resume) (d : Path) : Bool := if r.inclusive then ble r.from d else blt r.from d

inductive Action where
  | folder (folder : Path)
  | filesIn (dir : Path)
  deriving DecidableEq, Repr

/-- The loop of `VectorStore.strays` over the directory table, in path order: the first row at or
after the resume point, its verdict, on from the verdict's resume point. `n` bounds the steps. -/
def scan (covered table : List Path) : Nat → Resume → List Action
  | 0, _ => []
  | n + 1, r =>
    match table.find? (atOrAfter r) with
    | none => []
    | some d =>
      match verdict covered d with
      | (.covered, r') => scan covered table n r'
      | (.folder a, r') => .folder a :: scan covered table n r'
      | (.filesIn x, r') => .filesIn x :: scan covered table n r'

/-- What `deleteUnderFolder(a)` removes: `path = a OR (path >= a || '/' AND path < a || '0')`,
which is the folder and its subtree (`folder_range`). -/
def Under (a p : Path) : Prop := p = a ∨ (a ++ [slash]) <+: p

/-- The directory rows an action removes: a folder's tree, or the files directly in one directory. -/
def removes : Action → Path → Prop
  | .folder a, p => Under a p
  | .filesIn x, p => p = x

def Stray (covered : List Path) (p : Path) : Prop := ∀ c ∈ covered, covers c p = false

/-! ### Folders and prefixes -/

theorem base_prefix (a : Path) : base a <+: a := by
  unfold base
  split
  · exact List.dropLast_prefix a
  · exact List.prefix_refl a

/-- `base a ++ "/"` is `a` when `a` ends in a slash, else `a ++ "/"`: a prefix of `a ++ "/"` either way. -/
theorem base_slash_prefix (a : Path) : (base a ++ [slash]) <+: (a ++ [slash]) := by
  unfold base
  split
  · rename_i h
    obtain ⟨ys, rfl⟩ := List.getLast?_eq_some_iff.mp h
    rw [List.dropLast_concat]
    exact List.prefix_append _ _
  · exact List.prefix_refl _

theorem covers_iff (a p : Path) : covers a p = true ↔ p = a ∨ (base a ++ [slash]) <+: p := by
  simp [covers, List.isPrefixOf_iff_prefix]

/-- What is at or under `a` by the delete's range is covered by `a` as `RootScope.covers` reads it. -/
theorem covers_of_under {a p : Path} (h : Under a p) : covers a p = true := by
  rw [covers_iff]
  rcases h with h | h
  · exact Or.inl h
  · exact Or.inr ((base_slash_prefix a).trans h)

theorem covers_trans_under {c a p : Path} (hc : (base c ++ [slash]) <+: a) (h : Under a p) : covers c p = true := by
  rw [covers_iff]
  rcases h with rfl | h
  · exact Or.inr hc
  · exact Or.inr (hc.trans ((List.prefix_append a [slash]).trans h))

/-- Every prefix the loop tries holds the directory: it is the directory or a folder above it. -/
theorem under_of_mem_cuts {dir a : Path} (h : a ∈ cuts dir) : Under a dir := by
  simp only [cuts, List.mem_append, List.mem_map, List.mem_filter, List.mem_range, List.mem_singleton,
    Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at h
  rcases h with ⟨j, ⟨hj, _, hs⟩, rfl⟩ | rfl
  · right
    obtain ⟨hlt, hget⟩ := List.getElem?_eq_some_iff.mp hs
    have : dir.take j ++ [slash] = dir.take (j + 1) := by rw [← hget]; exact List.take_append_getElem hlt
    rw [this]
    exact List.take_prefix _ _
  · exact Or.inl rfl

/-! ### One step is safe -/

theorem verdict_none {covered : List Path} {dir : Path} {v : Verdict} {r : Resume}
    (h : verdict covered dir = (v, r)) (hv : v ≠ .covered) : Stray covered dir := by
  unfold verdict at h
  split at h
  · split at h <;> simp at h <;> exact absurd h.1.symm hv
  · rename_i hnone
    intro c hc
    have := List.find?_eq_none.mp hnone c hc
    simpa using this

/-- A folder the scan names holds no covered folder and is under none: nothing at or under it is
covered. -/
theorem folder_safe {covered : List Path} {dir a : Path} {r : Resume}
    (h : verdict covered dir = (.folder a, r)) {p : Path} (hp : Under a p) : Stray covered p := by
  have hstray := verdict_none h (by simp)
  unfold verdict at h
  split at h
  · split at h <;> simp at h
  · split at h
    · rename_i a' hfind
      simp only [Prod.mk.injEq, Verdict.folder.injEq] at h
      obtain ⟨rfl, _⟩ := h
      have hmem := List.mem_of_find?_eq_some hfind
      have hclean := List.find?_some hfind
      simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true', List.any_eq_false] at hclean
      have hdir := under_of_mem_cuts hmem
      intro c hc
      have hca : covers a' c = false := by simpa using hclean.2 c hc
      cases hcp : covers c p with
      | false => rfl
      | true =>
        exfalso
        rcases (covers_iff c p).mp hcp with rfl | hpre
        · -- the covered folder is at or under the named one
          rw [covers_of_under hp] at hca; exact absurd hca (by simp)
        · rcases hp with rfl | hp
          · -- the covered folder is above the named one, so it covers the directory
            have := covers_trans_under hpre hdir
            rw [hstray c hc] at this; exact absurd this (by simp)
          · rcases List.prefix_or_prefix_of_prefix hpre hp with hle | hle
            · rcases List.prefix_concat_iff.mp hle with heq | hle
              · -- base c = a': the covered folder is the named one (or it with a slash)
                have hbase : base c = a' := by
                  have := congrArg List.dropLast heq
                  simpa [List.dropLast_concat] using this
                have : covers a' c = true := by
                  rw [covers_iff]
                  by_cases hlast : c.getLast? = some slash
                  · right
                    obtain ⟨ys, rfl⟩ := List.getLast?_eq_some_iff.mp hlast
                    have : ys = a' := by simpa [base, hlast, List.dropLast_concat] using hbase
                    subst this
                    exact base_slash_prefix ys
                  · left; simpa [base, hlast] using hbase
                rw [this] at hca; exact absurd hca (by simp)
              · have := covers_trans_under hle hdir
                rw [hstray c hc] at this; exact absurd this (by simp)
            · -- the named folder, with its slash, is a prefix of the covered folder's
              have : covers a' c = true := by
                rw [covers_iff]
                rcases List.prefix_concat_iff.mp hle with heq | hle
                · have hbase : a' = base c := by
                    have := congrArg List.dropLast heq
                    simpa [List.dropLast_concat] using this
                  by_cases hlast : c.getLast? = some slash
                  · right
                    obtain ⟨ys, rfl⟩ := List.getLast?_eq_some_iff.mp hlast
                    have : a' = ys := by simpa [base, hlast, List.dropLast_concat] using hbase
                    subst this
                    exact base_slash_prefix a'
                  · left; simpa [base, hlast] using hbase.symm
                · right
                  exact (base_slash_prefix a').trans (hle.trans (base_prefix c))
              rw [this] at hca; exact absurd hca (by simp)
    · simp at h

theorem filesIn_eq {covered : List Path} {dir x : Path} {r : Resume}
    (h : verdict covered dir = (.filesIn x, r)) : x = dir := by
  unfold verdict at h
  split at h
  · split at h <;> simp at h
  · split at h
    · simp at h
    · simp only [Prod.mk.injEq, Verdict.filesIn.injEq] at h; exact h.1.symm

/-- SAFETY. Whatever the table and however far the scan runs, what it removes is outside every
covered folder. -/
theorem scan_safe (covered table : List Path) (n : Nat) (r : Resume) :
    ∀ a ∈ scan covered table n r, ∀ p, removes a p → Stray covered p := by
  induction n generalizing r with
  | zero => simp [scan]
  | succ n ih =>
    intro a ha p hp
    unfold scan at ha
    split at ha
    · simp at ha
    · rename_i d _
      split at ha
      · exact ih _ a ha p hp
      · rename_i a' r' hv
        rcases List.mem_cons.mp ha with rfl | ha
        · exact folder_safe hv hp
        · exact ih _ a ha p hp
      · rename_i x r' hv
        rcases List.mem_cons.mp ha with rfl | ha
        · have hx := filesIn_eq hv
          have : p = d := by simpa [removes, hx] using hp
          subst this
          exact verdict_none hv (by simp)
        · exact ih _ a ha p hp

/-! ### One step moves forward, and passes over nothing it should have removed -/

/-- What a step does to the row it met and to every row it passes over. -/
structure StepOK (covered : List Path) (d : Path) (v : Verdict) (r' : Resume) : Prop where
  /-- The resume point is past the row: the scan never meets a row twice. -/
  beyond : ∀ y, atOrAfter r' y = true → blt d y = true
  /-- A row after `d` that the resume point passes over is covered, or removed by this step. -/
  passed : ∀ y, blt d y = true → atOrAfter r' y = false →
    (v = .covered ∧ ¬ Stray covered y) ∨ (∃ a, v = .folder a ∧ Under a y)
  /-- The row itself is covered, or removed by this step. -/
  here : v = .covered ∨ (∃ a, v = .folder a ∧ Under a d) ∨ v = .filesIn d

private theorem jump {b d : Path} (hpre : (b ++ [slash]) <+: d) :
    (∀ y, atOrAfter ⟨b ++ [zero], true⟩ y = true → blt d y = true) ∧
    (∀ y, blt d y = true → atOrAfter ⟨b ++ [zero], true⟩ y = false → (b ++ [slash]) <+: y) := by
  constructor
  · intro y hy
    simp only [atOrAfter, ite_true] at hy
    exact blt_of_blt_of_ble (blt_succ_of_prefix hpre) hy
  · intro y hdy hy
    simp only [atOrAfter, ite_true, ble, Bool.not_eq_false'] at hy
    exact (folder_range b y).mp ⟨ble_of_blt (blt_of_ble_of_blt (ble_of_prefix hpre) hdy), hy⟩

private theorem stay (d : Path) :
    (∀ y, atOrAfter ⟨d, false⟩ y = true → blt d y = true) ∧
    (∀ y, blt d y = true → atOrAfter ⟨d, false⟩ y = false → False) := by
  constructor
  · intro y hy; simpa [atOrAfter] using hy
  · intro y hdy hy; simp [atOrAfter, hdy] at hy

theorem verdict_ok (covered : List Path) (d : Path) : StepOK covered d (verdict covered d).1 (verdict covered d).2 := by
  unfold verdict
  split
  · rename_i c hfind
    have hc : c ∈ covered := List.mem_of_find?_eq_some hfind
    split
    · rename_i hj
      have hpre := List.isPrefixOf_iff_prefix.mp hj.2
      obtain ⟨hb, hp⟩ := jump hpre
      refine ⟨hb, ?_, Or.inl rfl⟩
      intro y hdy hy
      left
      refine ⟨rfl, fun hs => ?_⟩
      have : covers c y = true := (covers_iff c y).mpr (Or.inr (hp y hdy hy))
      rw [hs c hc] at this; exact absurd this (by simp)
    · obtain ⟨hb, hp⟩ := stay d
      exact ⟨hb, fun y hdy hy => (hp y hdy hy).elim, Or.inl rfl⟩
  · split
    · rename_i a hfind
      have hdir := under_of_mem_cuts (List.mem_of_find?_eq_some hfind)
      by_cases had : a = d
      · subst had
        obtain ⟨hb, hp⟩ := stay a
        simp only [ite_true]
        exact ⟨hb, fun y hdy hy => (hp y hdy hy).elim, Or.inr (Or.inl ⟨a, rfl, Or.inl rfl⟩)⟩
      · have hpre : (a ++ [slash]) <+: d := by
          rcases hdir with h | h
          · exact absurd h.symm had
          · exact h
        obtain ⟨hb, hp⟩ := jump hpre
        simp only [had, ite_false]
        exact ⟨hb, fun y hdy hy => Or.inr ⟨a, rfl, Or.inr (hp y hdy hy)⟩, Or.inr (Or.inl ⟨a, rfl, Or.inr hpre⟩)⟩
    · obtain ⟨hb, hp⟩ := stay d
      exact ⟨hb, fun y hdy hy => (hp y hdy hy).elim, Or.inr (Or.inr rfl)⟩

/-- PROGRESS. The resume point of a step is past the row it met, so on a table of `n` rows the
loop of `VectorStore.strays` runs at most `n` times. -/
theorem verdict_beyond (covered : List Path) (d y : Path)
    (h : atOrAfter (verdict covered d).2 y = true) : blt d y = true :=
  (verdict_ok covered d).beyond y h

/-! ### The whole scan removes every stray -/

private theorem scan_core (covered table : List Path) (hsorted : table.Pairwise (fun a b => blt a b = true)) :
    ∀ (s pre : List Path) (r : Resume), table = pre ++ s → (∀ y ∈ pre, atOrAfter r y = false) →
    ∀ n, s.length ≤ n → ∀ d ∈ s, atOrAfter r d = true → Stray covered d →
    ∃ a ∈ scan covered table n r, removes a d := by
  intro s
  induction s with
  | nil => intro pre r _ _ n _ d hd; simp at hd
  | cons x s' ih =>
    intro pre r htable hpre n hn d hd hat hstray
    have hsplit : table = (pre ++ [x]) ++ s' := by simp [htable]
    obtain ⟨hpw_pre, hpw_xs, hcross⟩ := List.pairwise_append.mp (htable ▸ hsorted)
    obtain ⟨hx_lt, _⟩ := List.pairwise_cons.mp hpw_xs
    by_cases hx : atOrAfter r x = true
    · -- the scan meets `x`
      obtain ⟨m, rfl⟩ : ∃ m, n = m + 1 := ⟨n - 1, by simp at hn; omega⟩
      have hfirst : table.find? (atOrAfter r) = some x := by
        rw [htable, List.find?_append]
        have : pre.find? (atOrAfter r) = none := List.find?_eq_none.mpr (fun y hy => by simp [hpre y hy])
        simp [this, hx]
      have hok := verdict_ok covered x
      -- nothing up to `x` is at or after the new resume point
      have hpre' : ∀ y ∈ pre ++ [x], atOrAfter (verdict covered x).2 y = false := by
        intro y hy
        cases hc : atOrAfter (verdict covered x).2 y with
        | false => rfl
        | true =>
          have hlt := hok.beyond y hc
          rcases List.mem_append.mp hy with hy | hy
          · have := hcross y hy x (by simp)
            rw [blt_asymm this] at hlt; exact absurd hlt (by simp)
          · simp at hy; subst hy; simp [blt_irrefl] at hlt
      have hm : s'.length ≤ m := by simp at hn; omega
      -- the rest of the rows: on with the induction, or removed here
      have rest : ∀ a ∈ scan covered table m (verdict covered x).2, a ∈ scan covered table (m + 1) r := by
        intro a ha
        rw [scan, hfirst]
        rcases hv : verdict covered x with ⟨v, r'⟩
        rw [hv] at ha
        cases v <;> simp_all
      rcases List.mem_cons.mp hd with rfl | hd'
      · -- `d` is the row met
        rcases hok.here with hv | ⟨a, hv, hu⟩ | hv
        · -- covered: then it is no stray
          exfalso
          have : (verdict covered d).1 = .covered := hv
          unfold verdict at this
          split at this
          · rename_i c hfind
            have := hstray c (List.mem_of_find?_eq_some hfind)
            rw [List.find?_some hfind] at this; exact absurd this (by simp)
          · split at this <;> simp at this
        · refine ⟨.folder a, ?_, hu⟩
          rw [scan, hfirst]
          rcases hv' : verdict covered d with ⟨v, r'⟩
          rw [hv'] at hv; simp at hv; subst hv; simp [hv']
        · refine ⟨.filesIn d, ?_, rfl⟩
          rw [scan, hfirst]
          rcases hv' : verdict covered d with ⟨v, r'⟩
          rw [hv'] at hv; simp at hv; subst hv; simp [hv']
      · -- `d` comes after the row met
        have hxd : blt x d = true := hx_lt d hd'
        cases hnext : atOrAfter (verdict covered x).2 d with
        | true =>
          obtain ⟨a, ha, hrem⟩ := ih (pre ++ [x]) (verdict covered x).2 hsplit hpre' m hm d hd' hnext hstray
          exact ⟨a, rest a ha, hrem⟩
        | false =>
          rcases hok.passed d hxd hnext with ⟨_, hns⟩ | ⟨a, hv, hu⟩
          · exact absurd hstray hns
          · refine ⟨.folder a, ?_, hu⟩
            rw [scan, hfirst]
            rcases hv' : verdict covered x with ⟨v, r'⟩
            rw [hv'] at hv; simp at hv; subst hv; simp [hv']
    · -- `x` is before the resume point: the scan does not meet it
      have hx' : atOrAfter r x = false := by simpa using hx
      rcases List.mem_cons.mp hd with rfl | hd'
      · rw [hat] at hx'; exact absurd hx' (by simp)
      · have hpre' : ∀ y ∈ pre ++ [x], atOrAfter r y = false := by
          intro y hy
          rcases List.mem_append.mp hy with hy | hy
          · exact hpre y hy
          · simp at hy; subst hy; exact hx'
        exact ih (pre ++ [x]) r hsplit hpre' n (by simp at hn; omega) d hd' hat hstray

/-- COMPLETENESS. On a directory table in path order whose rows are absolute paths, the scan from
"/" removes every row outside the covered folders, in at most one step a row. -/
theorem scan_complete (covered table : List Path)
    (hsorted : table.Pairwise (fun a b => blt a b = true))
    (habs : ∀ d ∈ table, [slash] <+: d) :
    ∀ d ∈ table, Stray covered d → ∃ a ∈ scan covered table table.length ⟨[slash], true⟩, removes a d := by
  intro d hd hstray
  exact scan_core covered table hsorted table [] ⟨[slash], true⟩ (by simp) (by simp) table.length (Nat.le_refl _) d hd
    (by simpa [atOrAfter] using ble_of_prefix (habs d hd)) hstray

/-! ### The first version, refuted

From a stray folder's own row the first version resumed at `a ++ "0"`. "/a-" sorts between "/a"
and "/a/" and is another folder: it was passed over, and stayed in the index. -/

def verdictV1 (covered : List Path) (dir : Path) : Verdict × Resume :=
  match covered.find? (fun c => covers c dir) with
  | some c =>
    if base c ≠ [] ∧ (base c ++ [slash]).isPrefixOf dir = true then (.covered, ⟨base c ++ [zero], true⟩)
    else (.covered, ⟨dir, false⟩)
  | none =>
    match (cuts dir).find? (fun a => decide (1 < a.length) && !covered.any (fun c => covers a c)) with
    | some a => (.folder a, ⟨a ++ [zero], true⟩)
    | none => (.filesIn dir, ⟨dir, false⟩)

def scanV1 (covered table : List Path) : Nat → Resume → List Action
  | 0, _ => []
  | n + 1, r =>
    match table.find? (atOrAfter r) with
    | none => []
    | some d =>
      match verdictV1 covered d with
      | (.covered, r') => scanV1 covered table n r'
      | (.folder a, r') => .folder a :: scanV1 covered table n r'
      | (.filesIn x, r') => .filesIn x :: scanV1 covered table n r'

/-- "/a" and "/a-" with "/z" covered: the first version names "/a" and is done; "/a-" is neither
covered nor under "/a". -/
theorem v1_misses :
    let a := [47, 97]; let aDash := [47, 97, 45]; let z := [47, 122]
    scanV1 [z] [a, aDash] 2 ⟨[slash], true⟩ = [.folder a]
      ∧ covers z aDash = false ∧ aDash ≠ a ∧ ¬ (a ++ [slash]) <+: aDash
      ∧ scan [z] [a, aDash] 2 ⟨[slash], true⟩ = [.folder a, .folder aDash] := by
  decide

end Omni.StrayScan
