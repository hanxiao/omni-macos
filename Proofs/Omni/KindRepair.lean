/-
The kind codes a rebuild numbered as it met them, read back (Sources/OmniKit/KindRepair.swift:
`readings`, `Plan.candidates`, `Plan.proved`, `examine`, `apply`; issue #37).

INVARIANT. A row the repair rewrites becomes what it is, and a row it keeps carries the table's
number for what it is. A row it can prove neither of is not kept: its files leave the index and are
read again.

Proved here, for every index that two runs explain (`History`):
  `second_not_refused`  a row the table numbered is never refused by a name, so
  `first_through`       every row up to one a name refuses is of the first run (`id <= through`);
  `go_complete`         the search of `readings` finds every one-to-one reading, so
  `reading_complete`    the true numbering's kind for a number is among that number's readings;
  `rewrite_right`       a row up to `through` whose number has ONE reading is of that kind (step 1 of `apply`);
  `truth_candidate`     past `through`, what a first run's row is, is among its number's candidates,
                        also for a number no proved row carries;
  `kept_right`          past `through`, a row the stream does not mark open carries the table's number;
  `repair_sound`        the three together.
Not proved: that the repair rewrites as much as could be (it need not: an open row costs a file
read again, never a wrong kind), and nothing about SQL. The file rows (steps 3 and 4) and the snippet
rows follow their first chunk and their content, and `apply` ends by asking the index for a row its
name refuses: none, or the transaction is rolled back.

HOW THE MODEL MAPS TO THE SWIFT.
- A row is a content: the number it carries, what the names of the files holding it allow it to be
  (`says`: the meet over its occurrences of `kind_ev.first` or `.rest`, everything where no name
  speaks), and what it is, which the repair never sees.
- The index is its contents in id order: the first run's (`First`: numbered by a one-to-one `σ`),
  then the table's (`Second`). A content's id is past every id there when it is written, and a wipe
  leaves none, so the first run is the front of the list.
- `refused` is the SQL `c.kind > 4 OR (mask >> c.kind) & 1 = 0`, and `through` the last refused row;
  the model cuts the list at ANY refused row `r`, which is all the proofs need.
- `reading` is `readings(allowed)[c]` asked of one kind; `go` is its inner function, `used` a list
  where the Swift keeps a bit mask; `codes` are the numbers below six that a row up to `through`
  carries (`allowed[c] != nil`).
- `candidates` is `Plan.candidates`: no kind for a number of six or more (`examine` gives such an
  index up as unexplained before any plan), the reading of a number present, and for one absent
  every kind no proved number has taken.
- `scan` is `settle()` in `examine`, a row at a time: `true` is a row put in `kind_amb`. Once a row
  can be of no first run, every row after it is the table's and none is marked.
-/
namespace Omni.KindRepair

/-- text 0, image 1, scan 2, video 3, audio 4 (`StoreSchema.knownKinds`). -/
abbrev Kind := Fin 5

def allKinds : List Kind := [0, 1, 2, 3, 4]

theorem mem_allKinds (k : Kind) : k ∈ allKinds := by
  match k with
  | ⟨0, _⟩ => simp [allKinds]
  | ⟨1, _⟩ => simp [allKinds]
  | ⟨2, _⟩ => simp [allKinds]
  | ⟨3, _⟩ => simp [allKinds]
  | ⟨4, _⟩ => simp [allKinds]

structure Row where
  /-- The number the row carries. -/
  code : Nat
  /-- What the names of the files that hold it allow it to be. -/
  says : Kind → Bool
  /-- What it is. -/
  kind : Kind

/-- A numbering: the kind a number stands for, if any. -/
abbrev Numbering := Nat → Option Kind

/-- A kind that is met takes the next free number: no two numbers for one kind. -/
def OneToOne (σ : Numbering) : Prop := ∀ a b k, σ a = some k → σ b = some k → a = b

/-- A row of the first run: its number is the numbering's for what it is. -/
def First (σ : Numbering) (x : Row) : Prop := σ x.code = some x.kind
/-- A row of the second run: its number is the table's. -/
def Second (x : Row) : Prop := x.code = x.kind.val
/-- A name does not lie: what the row is, is among what its names allow. -/
def Sound (x : Row) : Prop := x.says x.kind = true

/-- An index two runs explain: `a` numbered by `σ`, then `b` numbered by the table. -/
structure History (σ : Numbering) (a b : List Row) : Prop where
  one : OneToOne σ
  /-- Five kinds and the empty name: the first run's numbers are below six. -/
  six : ∀ c k, σ c = some k → c < 6
  first : ∀ x ∈ a, First σ x
  second : ∀ x ∈ b, Second x
  sound : ∀ x ∈ a ++ b, Sound x

/-- A row its names refuse when it is read by the table. -/
def refused (x : Row) : Bool := if h : x.code < 5 then !x.says ⟨x.code, h⟩ else true

theorem second_not_refused {x : Row} (h2 : Second x) (hs : Sound x) : refused x = false := by
  have hlt : x.code < 5 := by rw [h2]; exact x.kind.isLt
  have hk : (⟨x.code, hlt⟩ : Kind) = x.kind := Fin.ext h2
  unfold refused
  rw [dite_eq_left hlt, hk, hs]
  rfl

/-- Every row up to a refused one is of the first run: the first run is `pre ++ r :: c`. -/
theorem first_through {σ : Numbering} {a b pre post : List Row} {r : Row} (h : History σ a b)
    (hcut : pre ++ r :: post = a ++ b) (hr : refused r = true) :
    ∃ c, a = pre ++ r :: c ∧ post = c ++ b := by
  have hrb : r ∉ b := by
    intro hin
    have hs : Sound r := h.sound r (List.mem_append_right a hin)
    rw [second_not_refused (h.second r hin) hs] at hr
    exact Bool.noConfusion hr
  rcases List.append_eq_append_iff.mp hcut with ⟨c, ha, hp⟩ | ⟨c, hp, hb⟩
  · cases c with
    | nil =>
      simp only [List.nil_append] at hp
      exact absurd (hp ▸ List.mem_cons_self) hrb
    | cons y c =>
      simp only [List.cons_append, List.cons.injEq] at hp
      exact ⟨c, by rw [ha, hp.1], hp.2⟩
  · exact absurd (hb ▸ List.mem_append_right c List.mem_cons_self) hrb

/-! ### The readings of a number -/

/-- `go` in `readings`: the numbers still to read and the kinds taken; every way to read them one to one. -/
def go (allowed : Nat → Kind → Bool) : List Nat → List Kind → List (List (Nat × Kind))
  | [], _ => [[]]
  | c :: cs, used =>
    (allKinds.filter (fun k => allowed c k && !used.contains k)).flatMap
      (fun k => (go allowed cs (k :: used)).map (fun rest => (c, k) :: rest))

/-- `readings(allowed)[c]`, asked of one kind: some one-to-one reading gives `c` that kind. -/
def reading (allowed : Nat → Kind → Bool) (codes : List Nat) (c : Nat) (k : Kind) : Bool :=
  (go allowed codes []).any (fun pick => pick.contains (c, k))

/-- The search leaves no one-to-one reading out. -/
theorem go_complete {allowed : Nat → Kind → Bool} {τ : Numbering} (hτ : OneToOne τ) :
    ∀ (cs : List Nat) (used : List Kind), cs.Nodup →
      (∀ c ∈ cs, ∃ k, τ c = some k ∧ allowed c k = true ∧ k ∉ used) →
      ∃ pick ∈ go allowed cs used, ∀ c ∈ cs, ∀ k, τ c = some k → (c, k) ∈ pick := by
  intro cs
  induction cs with
  | nil => intro used _ _; exact ⟨[], by simp [go], by simp⟩
  | cons c cs ih =>
    intro used hnd hall
    obtain ⟨k, hk, hallow, hfree⟩ := hall c List.mem_cons_self
    have hnd' := List.nodup_cons.mp hnd
    have hrest : ∀ c' ∈ cs, ∃ k', τ c' = some k' ∧ allowed c' k' = true ∧ k' ∉ k :: used := by
      intro c' hc'
      obtain ⟨k', hk', ha', hf'⟩ := hall c' (List.mem_cons_of_mem c hc')
      refine ⟨k', hk', ha', ?_⟩
      intro hmem
      rcases List.mem_cons.mp hmem with heq | hin
      · have : c' = c := hτ c' c k (heq ▸ hk') hk
        exact hnd'.1 (this ▸ hc')
      · exact hf' hin
    obtain ⟨pick, hpick, hcover⟩ := ih (k :: used) hnd'.2 hrest
    refine ⟨(c, k) :: pick, ?_, ?_⟩
    · simp only [go, List.mem_flatMap, List.mem_filter, List.mem_map, Bool.and_eq_true,
        Bool.not_eq_true', List.contains_eq_mem, decide_eq_false_iff_not]
      exact ⟨k, ⟨mem_allKinds k, hallow, hfree⟩, pick, hpick, rfl⟩
    · intro c'' hc'' k'' hk''
      rcases List.mem_cons.mp hc'' with heq | hin
      · subst heq
        have : k'' = k := Option.some.inj (hk''.symm.trans hk)
        subst this
        exact List.mem_cons_self
      · exact List.mem_cons_of_mem _ (hcover c'' hin k'' hk'')

/-- What the rows up to `through` allow a number: `allowed[c]`, the meet of what their names say. -/
def allowedOf (p : List Row) (c : Nat) (k : Kind) : Bool := p.all (fun x => x.code != c || x.says k)

/-- Whether a row up to `through` carries the number: `allowed[c] != nil`. -/
def present (p : List Row) (c : Nat) : Bool := p.any (fun x => x.code == c)

/-- The numbers read: those below six that a row carries. -/
def codesOf (p : List Row) : List Nat := (List.range 6).filter (present p)

theorem codesOf_nodup (p : List Row) : (codesOf p).Nodup :=
  List.Pairwise.sublist List.filter_sublist List.nodup_range

/-- A numbering the rows up to `through` agree with: one to one, and each row's number a kind its names allow. -/
def Consistent (τ : Numbering) (p : List Row) : Prop :=
  OneToOne τ ∧ ∀ x ∈ p, x.code < 6 ∧ ∃ k, τ x.code = some k ∧ x.says k = true

theorem reading_complete {τ : Numbering} {p : List Row} (h : Consistent τ p) :
    ∀ x ∈ p, ∀ k, τ x.code = some k → reading (allowedOf p) (codesOf p) x.code k = true := by
  intro x hx k hk
  have hall : ∀ c ∈ codesOf p, ∃ k, τ c = some k ∧ allowedOf p c k = true ∧ k ∉ ([] : List Kind) := by
    intro c hc
    have hpres : present p c = true := (List.mem_filter.mp hc).2
    obtain ⟨y, hy, hyc⟩ := List.any_eq_true.mp hpres
    have hyc' : y.code = c := by simpa using hyc
    obtain ⟨_, k', hk', _⟩ := h.2 y hy
    refine ⟨k', hyc' ▸ hk', ?_, by simp⟩
    refine List.all_eq_true.mpr ?_
    intro z hz
    by_cases hzc : z.code = c
    · obtain ⟨_, k'', hk'', hs''⟩ := h.2 z hz
      have : k'' = k' := Option.some.inj (hk''.symm.trans (hzc ▸ hyc' ▸ hk'))
      simp [this ▸ hs'']
    · simp [hzc]
  obtain ⟨pick, hpick, hcover⟩ := go_complete h.1 (codesOf p) [] (codesOf_nodup p) hall
  have hxc : x.code ∈ codesOf p := by
    refine List.mem_filter.mpr ⟨List.mem_range.mpr (h.2 x hx).1, ?_⟩
    exact List.any_eq_true.mpr ⟨x, hx, by simp⟩
  refine List.any_eq_true.mpr ⟨pick, hpick, ?_⟩
  simpa using hcover x.code hxc k hk

/-- The first run's own numbering is one the rows up to `through` agree with. -/
theorem first_consistent {σ : Numbering} {a b p : List Row} (h : History σ a b) (hp : ∀ x ∈ p, x ∈ a) :
    Consistent σ p :=
  ⟨h.one, fun x hx => ⟨h.six x.code x.kind (h.first x (hp x hx)), x.kind, h.first x (hp x hx),
    h.sound x (List.mem_append_left b (hp x hx))⟩⟩

/-- `Plan.proved`: the number has one reading. -/
def ProvedAs (rd : Nat → Kind → Bool) (c : Nat) (k : Kind) : Prop :=
  rd c k = true ∧ ∀ k', rd c k' = true → k' = k

/-- STEP 1 OF `apply`: a row up to `through` whose number has one reading is of that kind. -/
theorem rewrite_right {σ : Numbering} {a b p : List Row} (h : History σ a b) (hp : ∀ x ∈ p, x ∈ a)
    {x : Row} (hx : x ∈ p) {k : Kind} (hk : ProvedAs (reading (allowedOf p) (codesOf p)) x.code k) :
    x.kind = k :=
  hk.2 x.kind (reading_complete (first_consistent h hp) x hx x.kind (h.first x (hp x hx)))

/-! ### Past the last proved row -/

/-- `Plan.candidates`: what a number can have meant in the first run. -/
def candidates (rd : Nat → Kind → Bool) (pres : Nat → Bool) (taken : Kind → Bool) (c : Nat) (k : Kind) : Bool :=
  if c < 6 then (if pres c then rd c k else !taken k) else false

/-- What a row of the first run is, is among its number's candidates, wherever the row stands. -/
theorem truth_candidate {σ : Numbering} {a b p : List Row} (h : History σ a b) (hp : ∀ x ∈ p, x ∈ a)
    {taken : Kind → Bool}
    (htaken : ∀ k, taken k = true → ∃ c, present p c = true ∧ ProvedAs (reading (allowedOf p) (codesOf p)) c k)
    {x : Row} (hx : First σ x) :
    candidates (reading (allowedOf p) (codesOf p)) (present p) taken x.code x.kind = true := by
  have hcons := first_consistent h hp
  have hsix : x.code < 6 := h.six x.code x.kind hx
  unfold candidates
  rw [ite_eq_left hsix]
  by_cases hpres : present p x.code = true
  · rw [ite_eq_left hpres]
    obtain ⟨y, hy, hyc⟩ := List.any_eq_true.mp hpres
    have hyc' : y.code = x.code := by simpa using hyc
    have := reading_complete hcons y hy x.kind (hyc' ▸ hx)
    rwa [hyc'] at this
  · rw [ite_eq_right hpres]
    cases ht : taken x.kind with
    | false => rfl
    | true =>
      obtain ⟨c, hc, hproved⟩ := htaken x.kind ht
      obtain ⟨y, hy, hyc⟩ := List.any_eq_true.mp hc
      have hyc' : y.code = c := by simpa using hyc
      have hyk : y.kind = x.kind :=
        hproved.2 y.kind (hyc' ▸ reading_complete hcons y hy y.kind (h.first y (hp y hy)))
      have hcode : y.code = x.code := h.one y.code x.code x.kind (hyk ▸ h.first y (hp y hy)) hx
      exact absurd (hcode ▸ hyc' ▸ hc) hpres

/-- `settle()` past `through`, a row at a time: `true` puts the row in `kind_amb`. -/
def scan (cand : Nat → Kind → Bool) : List Row → List Bool
  | [] => []
  | x :: rest =>
    if (allKinds.filter (fun k => cand x.code k && x.says k)).isEmpty then (x :: rest).map (fun _ => false)
    else if (allKinds.filter (fun k => cand x.code k && x.says k)).all (fun k => k.val == x.code)
      then false :: scan cand rest
      else true :: scan cand rest

/-- Past `through`, a row the stream does not mark open carries the table's number for what it is. -/
theorem kept_right {σ : Numbering} {cand : Nat → Kind → Bool}
    (hcand : ∀ x, First σ x → cand x.code x.kind = true) :
    ∀ (c b : List Row), (∀ x ∈ c, First σ x) → (∀ x ∈ b, Second x) → (∀ x ∈ c ++ b, Sound x) →
      ∀ (i : Nat) (x : Row), (c ++ b)[i]? = some x → (scan cand (c ++ b))[i]? = some false → Second x := by
  intro c
  induction c with
  | nil =>
    intro b _ hb _ i x hx _
    exact hb x (List.mem_of_getElem? hx)
  | cons y c ih =>
    intro b hc hb hs i x hx hv
    have hy : First σ y := hc y List.mem_cons_self
    have hys : y.says y.kind = true := hs y (by simp)
    have hmem : y.kind ∈ allKinds.filter (fun k => cand y.code k && y.says k) :=
      List.mem_filter.mpr ⟨mem_allKinds _, by simp [hcand y hy, hys]⟩
    have hne : (allKinds.filter (fun k => cand y.code k && y.says k)).isEmpty = false := by
      cases hf : allKinds.filter (fun k => cand y.code k && y.says k) with
      | nil => rw [hf] at hmem; exact absurd hmem List.not_mem_nil
      | cons _ _ => rfl
    have hc' : ∀ z ∈ c, First σ z := fun z hz => hc z (List.mem_cons_of_mem y hz)
    have hs' : ∀ z ∈ c ++ b, Sound z := fun z hz => hs z (by simpa using Or.inr (List.mem_append.mp hz))
    simp only [List.cons_append, scan, hne, Bool.false_eq_true, ite_false] at hv
    by_cases hall : (allKinds.filter (fun k => cand y.code k && y.says k)).all (fun k => k.val == y.code) = true
    · rw [ite_eq_left hall] at hv
      cases i with
      | zero =>
        have hxy : x = y := by simpa using hx.symm
        have := List.all_eq_true.mp hall y.kind hmem
        subst hxy
        exact (by simpa using this : x.kind.val = x.code).symm
      | succ j => exact ih b hc' hb hs' j x (by simpa using hx) (by simpa using hv)
    · rw [ite_eq_right hall] at hv
      cases i with
      | zero => simp at hv
      | succ j => exact ih b hc' hb hs' j x (by simpa using hx) (by simpa using hv)

/-- THE REPAIR IS SOUND. For an index two runs explain, cut at a row `r` its names refuse:
every row up to `r` whose number has one reading is of that kind, and every row past `r` that the
stream leaves unmarked carries the table's number. The other rows are not kept. -/
theorem repair_sound {σ : Numbering} {a b pre post : List Row} {r : Row} (h : History σ a b)
    (hcut : pre ++ r :: post = a ++ b) (hr : refused r = true)
    {taken : Kind → Bool}
    (htaken : ∀ k, taken k = true → ∃ c, present (pre ++ [r]) c = true ∧
      ProvedAs (reading (allowedOf (pre ++ [r])) (codesOf (pre ++ [r]))) c k) :
    (∀ x ∈ pre ++ [r], ∀ k, ProvedAs (reading (allowedOf (pre ++ [r])) (codesOf (pre ++ [r]))) x.code k → x.kind = k) ∧
    (∀ (i : Nat) (x : Row), post[i]? = some x →
      (scan (candidates (reading (allowedOf (pre ++ [r])) (codesOf (pre ++ [r]))) (present (pre ++ [r])) taken) post)[i]?
        = some false → x.code = x.kind.val) := by
  obtain ⟨c, ha, hpost⟩ := first_through h hcut hr
  have hp : ∀ x ∈ pre ++ [r], x ∈ a := by
    intro x hx
    rw [ha]
    rcases List.mem_append.mp hx with hin | hin
    · exact List.mem_append_left _ hin
    · exact List.mem_append_right _ (by simpa using Or.inl (List.mem_singleton.mp hin))
  refine ⟨fun x hx k hk => rewrite_right h hp hx hk, ?_⟩
  intro i x hx hv
  rw [hpost] at hx hv
  have hc : ∀ z ∈ c, First σ z := fun z hz => h.first z (by rw [ha]; simp [hz])
  have hs : ∀ z ∈ c ++ b, Sound z := by
    intro z hz
    refine h.sound z ?_
    rw [ha]
    rcases List.mem_append.mp hz with hin | hin
    · simp [hin]
    · simp [hin]
  exact kept_right (fun z hz => truth_candidate h hp htaken hz) c b hc h.second hs i x hx hv

end Omni.KindRepair
