import Omni.Bytes

/-
The two answers to "which files does a folder delete remove" (candidate C1 of the store inventory).

  resident  `PathTable.filesUnder(folder, semantics: .bytes)` (Sources/OmniKit/PathTable.swift):
            every file in a directory whose bytes start with `folder + "/"`, PLUS the file whose
            whole path is the folder (`m.folderID = id(m.folder)`, `out[Int(e)] = true`);
  SQL       `StoreSchema.fileIDsUnderFolder` (Sources/OmniKit/StoreSchema.swift), alone before
            2026-12-14:
            `SELECT id FROM files WHERE dir_id IN (SELECT id FROM dirs WHERE path = ?1 OR
            (path >= ?1 || '/' AND path < ?1 || '0'))`.

INVARIANT. `VectorStore.deleteUnderFolderLocked` takes its memory victims from the first and
deletes the second in SQL, in one transaction: rows tombstoned and slots released in memory must
be the rows deleted in SQL.

Proved here:
  `dirMatch_eq_sql`       the per-directory decision is the SQL predicate, for every file;
  `sql_iff_under`         the SQL set is exactly the files strictly under the folder (path starts
                          with folder ++ "/"), for names without a slash (`folder_range`);
  `resident_iff`          the resident set is the SQL set plus the file at path == folder;
  `sql_false_of_path_eq`  the file at path == folder is never in the SQL set;
  `differ_iff`            so the two answers differ on a file exactly when its path is the folder;
  `sets_eq_iff`           and the two sets are equal exactly when no file has the folder's path.
Refuted: "the two sets are equal" (`witness`: folder "/a/b", a file "b" in directory "/a").
The fix, which the Swift has (`sqlFixed`, `sqlFixed_eq_resident`): the SQL victims also name the file at the folder's
own path. The other direction (`residentDirOnly_eq_sql`) drops that file from the resident set.

HOW THE MODEL MAPS TO THE SWIFT. A file is (dir, name) and its path is dir ++ "/" ++ name.
`PathTable.append` splits a path after its last "/", so the table's directory bytes are
`dir ++ "/"` (`withDirBytes`: "including its trailing /") and a name holds no "/"; SQL keeps the
directory without the trailing slash. Paths are bytes. The per-directory test is `memcmp` in the
Swift and list prefix here, the same thing. `id(m.folder)` looks the folder up by canonical String
equality and the model compares bytes: the two agree on paths in one normal form. A folder bound
with a trailing slash is not modelled (`filesUnder` appends "/" regardless, SQL binds it raw).
A file directly in the root directory has the SQL directory "/" (`StoreSchema.splitPath`) and the
model directory "": both answers are false for it under every folder `deleteUnderFolder` lets
through its guard (not "" and not "/"), so the difference does not reach a theorem.
-/
namespace Omni.FolderDelete
open Omni

structure File where
  dir : Path
  name : Path
  deriving DecidableEq, Repr

/-- The file's whole path. -/
def File.path (f : File) : Path := f.dir ++ slash :: f.name

/-- `dirMatch[d]` of `PathTable.extend`, `.bytes`: the directory's bytes (with their trailing "/")
start with `folder + "/"`. -/
def dirMatch (folder : Path) (f : File) : Bool := (folder ++ [slash]).isPrefixOf (f.dir ++ [slash])

/-- `PathTable.filesUnder(folder, semantics: .bytes)[i]`: the directory's decision, then
`if let e = m.folderID { out[Int(e)] = true }` for the file whose path is the folder. -/
def resident (folder : Path) (f : File) : Bool := dirMatch folder f || f.path == folder

/-- `StoreSchema.fileIDsUnderFolder`, as SQLite evaluates it on the file's directory row. -/
def sql (folder : Path) (f : File) : Bool :=
  f.dir == folder || (ble (folder ++ [slash]) f.dir && blt f.dir (folder ++ [zero]))

/-- Strictly under the folder: the path starts with folder ++ "/". -/
def Under (folder : Path) (f : File) : Prop := (folder ++ [slash]) <+: f.path

/-! ### The directory decision is the SQL predicate -/

theorem prefix_dir_iff (folder dir : Path) :
    (folder ++ [slash]) <+: (dir ++ [slash]) ↔ dir = folder ∨ (folder ++ [slash]) <+: dir := by
  rw [List.prefix_concat_iff]
  constructor
  · intro h
    rcases h with h | h
    · exact Or.inl (List.append_cancel_right h).symm
    · exact Or.inr h
  · intro h
    rcases h with h | h
    · exact Or.inl (by rw [h])
    · exact Or.inr h

theorem sql_iff (folder : Path) (f : File) :
    sql folder f = true ↔ f.dir = folder ∨ (folder ++ [slash]) <+: f.dir := by
  simp only [sql, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq, folder_range]

theorem dirMatch_iff (folder : Path) (f : File) :
    dirMatch folder f = true ↔ f.dir = folder ∨ (folder ++ [slash]) <+: f.dir := by
  unfold dirMatch
  rw [List.isPrefixOf_iff_prefix, prefix_dir_iff]

/-- One decision per directory in memory, one range over `dirs` in SQL: the same files. -/
theorem dirMatch_eq_sql (folder : Path) (f : File) : dirMatch folder f = sql folder f := by
  rw [Bool.eq_iff_iff, dirMatch_iff, sql_iff]

/-! ### The SQL set is the files strictly under the folder -/

/-- "The folder's closing / must fall inside the directory part, because a name contains no /". -/
theorem under_iff (folder : Path) (f : File) (hn : slash ∉ f.name) :
    Under folder f ↔ f.dir = folder ∨ (folder ++ [slash]) <+: f.dir := by
  constructor
  · intro ⟨t, ht⟩
    have ht' : folder ++ (slash :: t) = (f.dir ++ [slash]) ++ f.name := by simpa [File.path] using ht
    rcases List.append_eq_append_iff.mp ht' with ⟨as, h1, h2⟩ | ⟨bs, _, h2⟩
    · cases as with
      | nil =>
        have h3 : slash :: t = f.name := by simpa using h2
        exact absurd (by rw [← h3]; simp) hn
      | cons y ys =>
        have h3 : slash = y ∧ t = ys ++ f.name := by simpa using h2
        exact (prefix_dir_iff folder f.dir).mp ⟨ys, by rw [h1, ← h3.1]; simp⟩
    · exact absurd (by rw [h2]; simp) hn
  · intro h
    rcases h with h | ⟨t, ht⟩
    · exact ⟨f.name, by simp [File.path, h]⟩
    · exact ⟨t ++ slash :: f.name, by simp [File.path, ← ht]⟩

/-- THE SQL SET IS EXACTLY THE FILES STRICTLY UNDER THE FOLDER. -/
theorem sql_iff_under (folder : Path) (f : File) (hn : slash ∉ f.name) :
    sql folder f = true ↔ Under folder f := by
  rw [sql_iff, under_iff folder f hn]

/-! ### The resident set is that plus the file at the folder's own path -/

theorem resident_iff (folder : Path) (f : File) :
    resident folder f = true ↔ sql folder f = true ∨ f.path = folder := by
  simp [resident, dirMatch_eq_sql]

/-- The file at path == folder lives in the folder's parent directory: SQL never names it. -/
theorem sql_false_of_path_eq {folder : Path} {f : File} (h : f.path = folder) : sql folder f = false := by
  cases hs : sql folder f with
  | false => rfl
  | true =>
    have hl : folder.length = f.dir.length + 1 + f.name.length := by
      rw [← h]
      simp only [File.path, List.length_append, List.length_cons]
      omega
    rcases (sql_iff folder f).mp hs with e | e
    · rw [e] at hl; omega
    · have := e.length_le
      simp only [List.length_append, List.length_cons, List.length_nil] at this
      omega

/-- THE TWO ANSWERS DIFFER ON A FILE EXACTLY WHEN ITS PATH IS THE FOLDER. -/
theorem differ_iff (folder : Path) (f : File) : resident folder f ≠ sql folder f ↔ f.path = folder := by
  constructor
  · intro h
    cases hs : sql folder f with
    | true => exact absurd (by rw [hs]; exact (resident_iff folder f).mpr (Or.inl hs)) h
    | false =>
      cases hr : resident folder f with
      | false => exact absurd (by rw [hr, hs]) h
      | true =>
        rcases (resident_iff folder f).mp hr with e | e
        · rw [hs] at e; cases e
        · exact e
  · intro h hne
    have h1 := sql_false_of_path_eq h
    have h2 := (resident_iff folder f).mpr (Or.inr h)
    rw [hne, h1] at h2
    cases h2

/-- REFUTED: the two sets are equal. Folder "/a/b", and a file named "b" in directory "/a": memory
marks it, SQL does not. -/
theorem witness :
    resident [47, 97, 47, 98] ⟨[47, 97], [98]⟩ = true ∧ sql [47, 97, 47, 98] ⟨[47, 97], [98]⟩ = false := by
  decide

/-! ### As sets over a file table -/

/-- The files memory tombstones (`folderVictimsLocked(under)`, `removeRowsLocked { under[$0.fid] }`). -/
def residentSet (folder : Path) (files : List File) : List File := files.filter (resident folder)

/-- The files SQL deletes (`CREATE TEMP TABLE victims AS fileIDsUnderFolder`). -/
def sqlSet (folder : Path) (files : List File) : List File := files.filter (sql folder)

theorem mem_sqlSet (folder : Path) (files : List File) (f : File) (hn : slash ∉ f.name) :
    f ∈ sqlSet folder files ↔ f ∈ files ∧ Under folder f := by
  simp only [sqlSet, List.mem_filter, sql_iff_under folder f hn]

theorem mem_residentSet (folder : Path) (files : List File) (f : File) :
    f ∈ residentSet folder files ↔ f ∈ sqlSet folder files ∨ (f ∈ files ∧ f.path = folder) := by
  simp only [residentSet, sqlSet, List.mem_filter, resident_iff]
  constructor
  · intro ⟨h1, h2⟩
    rcases h2 with h2 | h2
    · exact Or.inl ⟨h1, h2⟩
    · exact Or.inr ⟨h1, h2⟩
  · intro h
    rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
    · exact ⟨h1, Or.inl h2⟩
    · exact ⟨h1, Or.inr h2⟩

/-- The two sets are one set exactly when no file sits at the folder's own path. -/
theorem sets_eq_iff (folder : Path) (files : List File) :
    residentSet folder files = sqlSet folder files ↔ ∀ f ∈ files, f.path ≠ folder := by
  constructor
  · intro h f hf hp
    have hr : f ∈ residentSet folder files :=
      List.mem_filter.mpr ⟨hf, (resident_iff folder f).mpr (Or.inr hp)⟩
    rw [h] at hr
    have hs := (List.mem_filter.mp hr).2
    rw [sql_false_of_path_eq hp] at hs
    cases hs
  · intro h
    apply List.filter_congr
    intro f hf
    apply Classical.byContradiction
    intro hne
    exact h f hf ((differ_iff folder f).mp hne)

/-! ### The fix -/

/-- THE FIX, on the SQL side: the victims table also takes the file whose path is the folder
(`UNION SELECT id FROM files WHERE id = ` `StoreSchema.fileIDByPath`, bound to the folder). -/
def sqlFixed (folder : Path) (f : File) : Bool := sql folder f || f.path == folder

theorem sqlFixed_eq_resident (folder : Path) (f : File) : sqlFixed folder f = resident folder f := by
  simp [sqlFixed, resident, dirMatch_eq_sql]

/-- The other direction: the final transaction's mask without the `folderID` line is the SQL set. -/
theorem residentDirOnly_eq_sql (folder : Path) (files : List File) :
    files.filter (dirMatch folder) = sqlSet folder files :=
  List.filter_congr (fun f _ => dirMatch_eq_sql folder f)

end Omni.FolderDelete
