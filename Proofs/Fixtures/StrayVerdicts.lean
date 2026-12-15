import Omni.StrayScan

/-
The cases `SymlinkScopeTests.testVerdictsAreTheProvedOnes` runs through the Swift, answered by the
definition the theorems of Omni/StrayScan.lean are about. One line per list of covered folders: the
folders, then FNV-1a 64 over its verdicts for every directory, in order. From Proofs/:

  lake env lean --run Fixtures/StrayVerdicts.lean > ../Fixtures/stray_verdicts.txt

Run it again when `verdict` changes on either side.
-/
open Omni Omni.StrayScan

def b (s : String) : Path := s.toUTF8.toList.map UInt8.toNat

/-- Names that sort around "a/": "a-" and "a." before it, "a0" and "ab" after. -/
def names : List String := ["a", "a-", "a.", "a0", "ab", "b"]

def dirs : List String :=
  let one := names.map ("/" ++ ·)
  let two := one.flatMap fun d => names.map (d ++ "/" ++ ·)
  ["/"] ++ one ++ two ++ two.flatMap fun d => names.map (d ++ "/" ++ ·)

def pool : List String := ["/", "/a", "/a/", "/a-", "/a0", "/b", "/a/a", "/a/b", "/a/b/", "/a/a-", "/ab/a", "/a/b/a"]

def sets : List (List String) := [[]] ++ pool.map ([·]) ++ pool.flatMap fun x => (pool.filter (· ≠ x)).map ([x, ·])

def text (p : Path) : List Nat := p ++ [10]

def line : Verdict × Resume → List Nat
  | (v, r) =>
    (match v with
      | .covered => [67, 10]
      | .folder a => 70 :: text a
      | .filesIn x => 68 :: text x) ++ text r.from ++ [if r.inclusive then 49 else 48, 10]

def fnv (h : UInt64) (l : List Nat) : UInt64 := l.foldl (fun h x => (h ^^^ UInt64.ofNat x) * 1099511628211) h

def main : IO Unit := do
  let ds := dirs.map b
  for s in sets do
    let c := s.map b
    let h := ds.foldl (fun h d => fnv h (line (verdict c d))) 14695981039346656037
    IO.println s!"{",".intercalate s}\t{h}"
