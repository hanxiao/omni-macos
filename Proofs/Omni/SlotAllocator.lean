/-
Who owns which row of the vector file (Sources/OmniKit/SlotAllocator.swift; invariant 1 and
candidate C5 of the store inventory).

INVARIANT. Free, quarantined and live slots partition [0, highWater): a slot handed out while it
is live puts two contents on one vector, and a slot in no set is space the file never gets back.

Proved here:
  `inside_init` and `inside_*`   free and quarantine stay inside [0, highWater), for every operation;
  `allocate_fst`, `allocate_min` `allocate` returns the lowest free slot, or highWater when none is free;
  `allocate_not_quarantine_only` it never returns a slot that is only in quarantine;
  `allocate_not_twice`           after `allocate` returns a slot, no later `allocate` returns it
                                 again unless a `release` of it and then a `commit` came between,
                                 whatever else was called (needs free and quarantine disjoint at
                                 the first allocate: `Sep`, kept by the caller protocol, `sep_*`);
  `covers_allocate`, `covers_claim`, `covers_release`, `covers_commit`, `covers_rollback`
                                 `covers(L)` is preserved under the caller protocol;
  `covers_claim_high_iff`, `covers_raise_iff`
                                 a `claim` at or above highWater, or `raiseHighWater`, preserves
                                 `covers` EXACTLY WHEN every slot the mark passes over is live.
Refuted:
  `claim_above_highWater_breaks_covers`, `c5_swift` (candidate C5): highWater 1, live {0},
      `claim(3)`: slots 1 and 2 are in no set and `covers([0, 3])` is false;
  `released_free_slot_allocated_twice`: without `Sep` the "not twice" property fails. A slot that
      is free is released, allocated before the commit, and handed out again after it.
Proved for the fix (`releaseGuarded`, the guard `!free.contains(id)` the Swift has now):
  `guarded_invariant`, `guarded_allocate_not_twice`
                                 `Inside`, `Sep` and "not twice" after ANY sequence of calls on a
                                 restored allocator, with no hypothesis on the caller.

HOW THE MODEL MAPS TO THE SWIFT.
- `free` and `quarantine` are Sets in the Swift and lists here, read through membership only
  (a repeat in a list changes nothing: `allocate` and `claim` remove every copy).
- THE HEAP IS NOT MODELLED. `allocate` pops the heap until it meets a member of `free`; the model
  takes the minimum of `free`. That is the Swift's answer when every member of `free` is in the
  heap and the heap is ordered. Only `allocate_min` uses "minimum": every other theorem uses "a
  member of free, else highWater", which the Swift gives for any heap order.
- Slots are Ints in the Swift and Nats here, so the guards `id >= 0` are dropped.
- `covers(liveIDs:)` compares counts in the Swift. `Covers` here says it by membership: every
  slot below highWater is free, quarantined or live, and none is live and also free or quarantined.
  The two agree when the live set is inside [0, highWater); that equivalence is not proved here.
  `coversSwift` is the count form, used only on the concrete refutation.
- The caller protocol: `release` only a live slot, which then leaves the live set; a slot
  `allocate` returns or `claim` names enters it; `rollback` returns the quarantined slots to it.
  Slots allocated inside a transaction that is rolled back are not returned by `rollback()`, in
  the Swift or here (the store rebuilds the free list after a rollback, by the inventory).
-/
namespace Omni.SlotAllocator

structure Alloc where
  free : List Nat
  quar : List Nat
  hw : Nat
  deriving DecidableEq, Repr

/-- `init(available:highWater:)`. -/
def init (available : List Nat) (highWater : Nat) : Alloc :=
  ⟨available.filter (fun i => decide (i < highWater)), [], highWater⟩

/-- The lowest member, which is what the heap's `popMin` yields. -/
def minOf : List Nat → Option Nat
  | [] => none
  | x :: xs =>
    match minOf xs with
    | none => some x
    | some m => some (if x ≤ m then x else m)

theorem minOf_none {l : List Nat} (h : minOf l = none) : l = [] := by
  cases l with
  | nil => rfl
  | cons x xs =>
    simp only [minOf] at h
    split at h <;> cases h

theorem minOf_spec {l : List Nat} {m : Nat} (h : minOf l = some m) : m ∈ l ∧ ∀ x ∈ l, m ≤ x := by
  induction l generalizing m with
  | nil => simp [minOf] at h
  | cons x xs ih =>
    simp only [minOf] at h
    split at h
    · rename_i hn
      have hx : xs = [] := minOf_none hn
      have hm : x = m := by simpa using h
      subst hx
      subst hm
      simp
    · rename_i m' hm'
      obtain ⟨h1, h2⟩ := ih hm'
      have hm : (if x ≤ m' then x else m') = m := by simpa using h
      by_cases hle : x ≤ m'
      · simp only [hle, ↓reduceIte] at hm
        subst hm
        refine ⟨by simp, fun y hy => ?_⟩
        rcases List.mem_cons.mp hy with hy | hy
        · rw [hy]; exact Nat.le_refl _
        · exact Nat.le_trans hle (h2 y hy)
      · simp only [hle, ↓reduceIte] at hm
        subst hm
        refine ⟨List.mem_cons_of_mem _ h1, fun y hy => ?_⟩
        rcases List.mem_cons.mp hy with hy | hy
        · rw [hy]; omega
        · exact h2 y hy

/-- `allocate()`: the lowest free slot, removed from `free`; else `highWater`, which moves up. -/
def allocate (s : Alloc) : Nat × Alloc :=
  match minOf s.free with
  | some id => (id, { s with free := s.free.filter (· != id) })
  | none => (s.hw, { s with hw := s.hw + 1 })

/-- `claim(_:)`. -/
def claim (id : Nat) (s : Alloc) : Alloc :=
  if id ≥ s.hw then { s with hw := id + 1 }
  else { s with quar := s.quar.filter (· != id), free := s.free.filter (· != id) }

/-- `release(_:)` without the guard (the Swift before 2026-12-14; now `releaseGuarded`). -/
def release (id : Nat) (s : Alloc) : Alloc := if id < s.hw then { s with quar := id :: s.quar } else s

/-- `commit()`: every quarantined slot joins `free`. -/
def commit (s : Alloc) : Alloc := { s with free := s.quar ++ s.free, quar := [] }

/-- `rollback()`. -/
def rollback (s : Alloc) : Alloc := { s with quar := [] }

/-- `raiseHighWater(to:)`. -/
def raiseHighWater (n : Nat) (s : Alloc) : Alloc := if n > s.hw then { s with hw := n } else s

theorem allocate_cases (s : Alloc) :
    (∃ id, id ∈ s.free ∧ (∀ x ∈ s.free, id ≤ x) ∧
        allocate s = (id, { s with free := s.free.filter (· != id) })) ∨
    (s.free = [] ∧ allocate s = (s.hw, { s with hw := s.hw + 1 })) := by
  unfold allocate
  cases h : minOf s.free with
  | none => exact Or.inr ⟨minOf_none h, rfl⟩
  | some id => exact Or.inl ⟨id, (minOf_spec h).1, (minOf_spec h).2, rfl⟩

/-! ### Free and quarantine stay inside [0, highWater) -/

def Inside (s : Alloc) : Prop := (∀ i ∈ s.free, i < s.hw) ∧ (∀ i ∈ s.quar, i < s.hw)

theorem inside_init (available : List Nat) (highWater : Nat) : Inside (init available highWater) := by
  refine ⟨fun i hi => ?_, fun i hi => ?_⟩
  · exact of_decide_eq_true (List.mem_filter.mp hi).2
  · cases hi

theorem inside_allocate {s : Alloc} (h : Inside s) : Inside (allocate s).2 := by
  rcases allocate_cases s with ⟨id, _, _, he⟩ | ⟨_, he⟩ <;> rw [he]
  · exact ⟨fun i hi => h.1 i (List.mem_filter.mp hi).1, h.2⟩
  · exact ⟨fun i hi => Nat.lt_succ_of_lt (h.1 i hi), fun i hi => Nat.lt_succ_of_lt (h.2 i hi)⟩

theorem inside_claim {s : Alloc} (h : Inside s) (id : Nat) : Inside (claim id s) := by
  unfold claim
  split
  · rename_i hge
    refine ⟨fun i hi => ?_, fun i hi => ?_⟩
    · have := h.1 i hi
      show i < id + 1
      omega
    · have := h.2 i hi
      show i < id + 1
      omega
  · exact ⟨fun i hi => h.1 i (List.mem_filter.mp hi).1, fun i hi => h.2 i (List.mem_filter.mp hi).1⟩

theorem inside_release {s : Alloc} (h : Inside s) (id : Nat) : Inside (release id s) := by
  unfold release
  split
  · rename_i hlt
    refine ⟨h.1, fun i hi => ?_⟩
    rcases List.mem_cons.mp hi with hi | hi
    · rw [hi]; exact hlt
    · exact h.2 i hi
  · exact h

theorem inside_commit {s : Alloc} (h : Inside s) : Inside (commit s) := by
  refine ⟨fun i hi => ?_, fun i hi => ?_⟩
  · rcases List.mem_append.mp hi with hi | hi
    · exact h.2 i hi
    · exact h.1 i hi
  · cases hi

theorem inside_rollback {s : Alloc} (h : Inside s) : Inside (rollback s) :=
  ⟨h.1, fun i hi => by cases hi⟩

theorem inside_raise {s : Alloc} (h : Inside s) (n : Nat) : Inside (raiseHighWater n s) := by
  unfold raiseHighWater
  split
  · rename_i hgt
    refine ⟨fun i hi => ?_, fun i hi => ?_⟩
    · have := h.1 i hi
      show i < n
      omega
    · have := h.2 i hi
      show i < n
      omega
  · exact h

/-! ### What `allocate` returns -/

/-- A free slot, or highWater when nothing is free. -/
theorem allocate_fst (s : Alloc) : (allocate s).1 ∈ s.free ∨ (s.free = [] ∧ (allocate s).1 = s.hw) := by
  rcases allocate_cases s with ⟨id, hid, _, he⟩ | ⟨hf, he⟩ <;> rw [he]
  · exact Or.inl hid
  · exact Or.inr ⟨hf, rfl⟩

/-- The lowest free slot. -/
theorem allocate_min (s : Alloc) : ∀ x ∈ s.free, (allocate s).1 ≤ x := by
  rcases allocate_cases s with ⟨id, _, hmin, he⟩ | ⟨hf, he⟩ <;> rw [he]
  · exact hmin
  · intro x hx
    rw [hf] at hx
    cases hx

/-- NEVER A SLOT THAT IS ONLY IN QUARANTINE: a quarantined slot `allocate` returns was free too. -/
theorem allocate_not_quarantine_only {s : Alloc} (h : Inside s) (hq : (allocate s).1 ∈ s.quar) :
    (allocate s).1 ∈ s.free := by
  rcases allocate_fst s with hf | ⟨_, he⟩
  · exact hf
  · rw [he] at hq
    have := h.2 _ hq
    omega

/-! ### Never twice without a release and a commit between -/

/-- Free and quarantine share no slot. -/
def Sep (s : Alloc) : Prop := ∀ i ∈ s.quar, i ∉ s.free

/-- Handed out and not released since. -/
def Owned (id : Nat) (s : Alloc) : Prop := id ∉ s.free ∧ id ∉ s.quar ∧ id < s.hw

/-- Not allocatable: below highWater and not free. -/
def Parked (id : Nat) (s : Alloc) : Prop := id ∉ s.free ∧ id < s.hw

inductive Op where
  | allocate
  | claim (id : Nat)
  | release (id : Nat)
  | commit
  | rollback
  | raise (n : Nat)
  deriving DecidableEq, Repr

def exec : Op → Alloc → Alloc
  | .allocate, s => (allocate s).2
  | .claim id, s => claim id s
  | .release id, s => release id s
  | .commit, s => commit s
  | .rollback, s => rollback s
  | .raise n, s => raiseHighWater n s

def run : List Op → Alloc → Alloc
  | [], s => s
  | op :: ops, s => run ops (exec op s)

/-- No `commit` comes after a `release` of `id`. `rel`: a release of `id` has been seen. -/
def quiet (id : Nat) : Bool → List Op → Bool
  | _, [] => true
  | rel, op :: ops =>
    match op with
    | .release j => quiet id (rel || j == id) ops
    | .commit => !rel && quiet id rel ops
    | _ => quiet id rel ops

theorem allocate_owned {s : Alloc} (h : Inside s) (hs : Sep s) : Owned (allocate s).1 (allocate s).2 := by
  rcases allocate_cases s with ⟨id, hid, _, he⟩ | ⟨hf, he⟩ <;> rw [he]
  · refine ⟨?_, ?_, h.1 id hid⟩
    · show id ∉ s.free.filter (· != id)
      simp
    · show id ∉ s.quar
      exact fun hq => hs id hq hid
  · refine ⟨?_, ?_, ?_⟩
    · show s.hw ∉ s.free
      rw [hf]; simp
    · show s.hw ∉ s.quar
      exact fun hq => by have := h.2 _ hq; omega
    · show s.hw < s.hw + 1
      omega

theorem parked_exec {id : Nat} {s : Alloc} (h : Parked id s) (op : Op) (hop : op ≠ .commit) :
    Parked id (exec op s) := by
  cases op with
  | allocate =>
    show Parked id (allocate s).2
    rcases allocate_cases s with ⟨j, _, _, he⟩ | ⟨_, he⟩ <;> rw [he]
    · exact ⟨fun hm => h.1 (List.mem_filter.mp hm).1, h.2⟩
    · exact ⟨h.1, Nat.lt_succ_of_lt h.2⟩
  | claim j =>
    show Parked id (claim j s)
    unfold claim
    split
    · rename_i hge
      refine ⟨h.1, ?_⟩
      have := h.2
      show id < j + 1
      omega
    · exact ⟨fun hm => h.1 (List.mem_filter.mp hm).1, h.2⟩
  | release j =>
    show Parked id (release j s)
    unfold release
    split
    · exact ⟨h.1, h.2⟩
    · exact h
  | commit => exact absurd rfl hop
  | rollback => exact ⟨h.1, h.2⟩
  | raise n =>
    show Parked id (raiseHighWater n s)
    unfold raiseHighWater
    split
    · rename_i hgt
      refine ⟨h.1, ?_⟩
      have := h.2
      show id < n
      omega
    · exact h

theorem owned_exec {id : Nat} {s : Alloc} (h : Owned id s) (op : Op) (hop : op ≠ .release id) :
    Owned id (exec op s) := by
  cases op with
  | allocate =>
    show Owned id (allocate s).2
    rcases allocate_cases s with ⟨j, _, _, he⟩ | ⟨_, he⟩ <;> rw [he]
    · exact ⟨fun hm => h.1 (List.mem_filter.mp hm).1, h.2.1, h.2.2⟩
    · exact ⟨h.1, h.2.1, Nat.lt_succ_of_lt h.2.2⟩
  | claim j =>
    show Owned id (claim j s)
    unfold claim
    split
    · rename_i hge
      refine ⟨h.1, h.2.1, ?_⟩
      have := h.2.2
      show id < j + 1
      omega
    · exact ⟨fun hm => h.1 (List.mem_filter.mp hm).1, fun hm => h.2.1 (List.mem_filter.mp hm).1, h.2.2⟩
  | release j =>
    show Owned id (release j s)
    unfold release
    split
    · refine ⟨h.1, fun hm => ?_, h.2.2⟩
      rcases List.mem_cons.mp hm with e | hm'
      · exact hop (by rw [e])
      · exact h.2.1 hm'
    · exact h
  | commit =>
    show id ∉ s.quar ++ s.free ∧ id ∉ ([] : List Nat) ∧ id < s.hw
    refine ⟨fun hm => ?_, by simp, h.2.2⟩
    rcases List.mem_append.mp hm with hm | hm
    · exact h.2.1 hm
    · exact h.1 hm
  | rollback =>
    show id ∉ s.free ∧ id ∉ ([] : List Nat) ∧ id < s.hw
    exact ⟨h.1, by simp, h.2.2⟩
  | raise n =>
    show Owned id (raiseHighWater n s)
    unfold raiseHighWater
    split
    · rename_i hgt
      refine ⟨h.1, h.2.1, ?_⟩
      have := h.2.2
      show id < n
      omega
    · exact h

theorem parked_run (id : Nat) : ∀ (ops : List Op) (s : Alloc), Parked id s → quiet id true ops = true →
    Parked id (run ops s) := by
  intro ops
  induction ops with
  | nil => intro s h _; exact h
  | cons op ops ih =>
    intro s h hq
    cases op <;> simp [quiet] at hq
    all_goals exact ih _ (parked_exec h _ (by simp)) hq

theorem owned_run (id : Nat) : ∀ (ops : List Op) (s : Alloc), Owned id s → quiet id false ops = true →
    Parked id (run ops s) := by
  intro ops
  induction ops with
  | nil => intro s h _; exact ⟨h.1, h.2.2⟩
  | cons op ops ih =>
    intro s h hq
    by_cases hr : op = .release id
    · rw [hr] at hq
      have hq' : quiet id true ops = true := by simpa [quiet] using hq
      rw [hr]
      exact parked_run id ops _ (parked_exec ⟨h.1, h.2.2⟩ (.release id) (by simp)) hq'
    · have hq' : quiet id false ops = true := by
        cases op with
        | release j =>
          have hj : j ≠ id := fun e => hr (by rw [e])
          have hb : (j == id) = false := beq_false_of_ne hj
          simpa [quiet, hb] using hq
        | allocate => simpa [quiet] using hq
        | claim j => simpa [quiet] using hq
        | commit => simpa [quiet] using hq
        | rollback => simpa [quiet] using hq
        | raise n => simpa [quiet] using hq
      exact ih _ (owned_exec h op hr) hq'

theorem parked_no_alloc {id : Nat} {s : Alloc} (h : Parked id s) : (allocate s).1 ≠ id := by
  intro e
  rcases allocate_fst s with hf | ⟨_, he⟩
  · rw [e] at hf; exact h.1 hf
  · rw [e] at he
    have := h.2
    omega

/-- NEVER TWICE WITHOUT A RELEASE AND A COMMIT BETWEEN. `allocate` returns a slot; then any
operations run, with no `commit` after a `release` of that slot; the next `allocate` returns
another slot. -/
theorem allocate_not_twice {s : Alloc} (h : Inside s) (hs : Sep s) (ops : List Op)
    (hq : quiet (allocate s).1 false ops = true) :
    (allocate (run ops (allocate s).2)).1 ≠ (allocate s).1 :=
  parked_no_alloc (owned_run _ ops _ (allocate_owned h hs) hq)

/-- REFUTED without `Sep`: free = {5}, highWater 6. `release(5)` of a slot that is already free,
`allocate()` returns 5, `commit()` puts 5 back in `free`, `allocate()` returns 5 again, with no
release between the two. -/
theorem released_free_slot_allocated_twice :
    (allocate (release 5 ⟨[5], [], 6⟩)).1 = 5 ∧
    (allocate (commit (allocate (release 5 ⟨[5], [], 6⟩)).2)).1 = 5 := by
  decide

/-- The caller protocol keeps free and quarantine apart: a released slot was live, so not free. -/
theorem sep_release {s : Alloc} (hs : Sep s) {id : Nat} (hid : id ∉ s.free) : Sep (release id s) := by
  unfold release
  split
  · intro i hi
    rcases List.mem_cons.mp hi with hi | hi
    · rw [hi]; exact hid
    · exact hs i hi
  · exact hs

theorem sep_allocate {s : Alloc} (hs : Sep s) : Sep (allocate s).2 := by
  rcases allocate_cases s with ⟨id, _, _, he⟩ | ⟨_, he⟩ <;> rw [he]
  · exact fun i hi hm => hs i hi (List.mem_filter.mp hm).1
  · exact hs

theorem sep_claim {s : Alloc} (hs : Sep s) (id : Nat) : Sep (claim id s) := by
  unfold claim
  split
  · exact hs
  · exact fun i hi hm => hs i (List.mem_filter.mp hi).1 (List.mem_filter.mp hm).1

theorem sep_commit (s : Alloc) : Sep (commit s) := fun i hi => by cases hi

theorem sep_rollback (s : Alloc) : Sep (rollback s) := fun i hi => by cases hi

/-! ### `covers(L)` under the caller protocol -/

/-- Live slots plus free and quarantined slots exactly cover [0, highWater). -/
def Covers (s : Alloc) (live : Nat → Prop) : Prop :=
  ∀ i, (i < s.hw ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ live i)) ∧ ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ live i)

theorem inside_of_covers {s : Alloc} {live : Nat → Prop} (h : Covers s live) : Inside s :=
  ⟨fun i hi => (h i).1.mpr (Or.inl hi), fun i hi => (h i).1.mpr (Or.inr (Or.inl hi))⟩

/-- `allocate`: the slot it returns enters the live set. -/
theorem covers_allocate {s : Alloc} {live : Nat → Prop} (h : Covers s live) (hs : Sep s) :
    Covers (allocate s).2 (fun i => i = (allocate s).1 ∨ live i) := by
  intro i
  have hi := h i
  rcases allocate_cases s with ⟨id, hid, _, he⟩ | ⟨hf, he⟩ <;> rw [he]
  · have hidc := h id
    have hsep := hs id
    simp only [List.mem_filter, bne_iff_ne, ne_eq]
    grind
  · have hnf : i ∉ s.free := by rw [hf]; simp
    show (i < s.hw + 1 ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ (i = s.hw ∨ live i))) ∧
      ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ (i = s.hw ∨ live i))
    grind

/-- `claim` below highWater: the slot leaves free and quarantine and is live. -/
theorem covers_claim {s : Alloc} {live : Nat → Prop} (h : Covers s live) {id : Nat} (hid : id < s.hw) :
    Covers (claim id s) (fun i => i = id ∨ live i) := by
  intro i
  have hi := h i
  have hc : claim id s = { s with quar := s.quar.filter (· != id), free := s.free.filter (· != id) } := by
    have hn : ¬ id ≥ s.hw := by omega
    unfold claim
    simp only [hn, ↓reduceIte]
  rw [hc]
  simp only [List.mem_filter, bne_iff_ne, ne_eq]
  grind

/-- `release` of a live slot: it leaves the live set for quarantine. -/
theorem covers_release {s : Alloc} {live : Nat → Prop} (h : Covers s live) {id : Nat} (hl : live id) :
    Covers (release id s) (fun i => i ≠ id ∧ live i) := by
  intro i
  have hi := h i
  have hlt : id < s.hw := (h id).1.mpr (Or.inr (Or.inr hl))
  have hc : release id s = { s with quar := id :: s.quar } := by
    unfold release
    simp only [hlt, ↓reduceIte]
  rw [hc]
  simp only [List.mem_cons]
  grind

/-- `commit`: the live set is unchanged. -/
theorem covers_commit {s : Alloc} {live : Nat → Prop} (h : Covers s live) : Covers (commit s) live := by
  intro i
  have hi := h i
  show (i < s.hw ↔ (i ∈ s.quar ++ s.free ∨ i ∈ ([] : List Nat) ∨ live i)) ∧
    ¬ ((i ∈ s.quar ++ s.free ∨ i ∈ ([] : List Nat)) ∧ live i)
  simp only [List.mem_append, List.not_mem_nil]
  grind

/-- `rollback`: the releases never happened, the quarantined slots are live again. -/
theorem covers_rollback {s : Alloc} {live : Nat → Prop} (h : Covers s live) (hs : Sep s) :
    Covers (rollback s) (fun i => i ∈ s.quar ∨ live i) := by
  intro i
  have hi := h i
  have hsep := hs i
  show (i < s.hw ↔ (i ∈ s.free ∨ i ∈ ([] : List Nat) ∨ (i ∈ s.quar ∨ live i))) ∧
    ¬ ((i ∈ s.free ∨ i ∈ ([] : List Nat)) ∧ (i ∈ s.quar ∨ live i))
  simp only [List.not_mem_nil]
  grind

/-- A `claim` AT OR ABOVE highWater moves the mark to `id + 1` and adds nothing to `free`. It
preserves `covers` exactly when the new live set holds every slot from the old mark through `id`. -/
theorem covers_claim_high_iff {s : Alloc} {live : Nat → Prop} (h : Covers s live) {id : Nat}
    (hid : s.hw ≤ id) (live' : Nat → Prop) (hsame : ∀ i, i < s.hw → (live' i ↔ live i)) :
    Covers (claim id s) live' ↔ ∀ i, s.hw ≤ i → (live' i ↔ i ≤ id) := by
  have hc : claim id s = { s with hw := id + 1 } := by
    have hge : id ≥ s.hw := hid
    unfold claim
    simp only [hge, ↓reduceIte]
  rw [hc]
  constructor
  · intro H i hi
    have h1 : (i < id + 1 ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ live' i)) ∧
        ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ live' i) := H i
    have h2 := h i
    grind
  · intro H i
    have h1 := H i
    have h2 := h i
    have h3 := hsame i
    show (i < id + 1 ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ live' i)) ∧ ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ live' i)
    grind

/-- The same for `raiseHighWater(to: n)`: every slot in [old mark, n) has to be live. This is the
hypothesis candidate C5 says the append that bypasses the allocator does not give. -/
theorem covers_raise_iff {s : Alloc} {live : Nat → Prop} (h : Covers s live) {n : Nat}
    (hn : s.hw < n) (live' : Nat → Prop) (hsame : ∀ i, i < s.hw → (live' i ↔ live i)) :
    Covers (raiseHighWater n s) live' ↔ ∀ i, s.hw ≤ i → (live' i ↔ i < n) := by
  have hc : raiseHighWater n s = { s with hw := n } := by
    have hgt : n > s.hw := hn
    unfold raiseHighWater
    simp only [hgt, ↓reduceIte]
  rw [hc]
  constructor
  · intro H i hi
    have h1 : (i < n ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ live' i)) ∧
        ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ live' i) := H i
    have h2 := h i
    grind
  · intro H i
    have h1 := H i
    have h2 := h i
    have h3 := hsame i
    show (i < n ↔ (i ∈ s.free ∨ i ∈ s.quar ∨ live' i)) ∧ ¬ ((i ∈ s.free ∨ i ∈ s.quar) ∧ live' i)
    grind

/-! ### Candidate C5 on concrete values -/

/-- REFUTED: `claim` preserves `covers`. highWater 1 and live {0} cover. `claim(3)` makes the live
set {0, 3} and highWater 4; slot 1 is below the mark and in no set. -/
theorem claim_above_highWater_breaks_covers :
    Covers ⟨[], [], 1⟩ (fun i => i = 0) ∧ ¬ Covers (claim 3 ⟨[], [], 1⟩) (fun i => i = 3 ∨ i = 0) := by
  constructor
  · intro i
    simp only [List.not_mem_nil, false_or, false_and, not_false_eq_true, and_true]
    omega
  · intro h
    have h1 := (h 1).1
    simp [claim] at h1

/-- `covers(liveIDs:)` as the Swift counts it, for lists without repeats. -/
def coversSwift (s : Alloc) (live : List Nat) : Bool :=
  let u := s.free ++ s.quar.filter (fun i => !s.free.contains i)
  !(u.any (fun i => live.contains i)) && u.length + live.length == s.hw

/-- `leaked(liveIDs:)`. -/
def leaked (s : Alloc) (live : List Nat) : List Nat :=
  (List.range s.hw).filter (fun i => !live.contains i && !(s.free.contains i || s.quar.contains i))

/-- The same refutation through the Swift's own two checks. -/
theorem c5_swift :
    coversSwift ⟨[], [], 1⟩ [0] = true ∧ coversSwift (claim 3 ⟨[], [], 1⟩) [0, 3] = false ∧
    leaked (claim 3 ⟨[], [], 1⟩) [0, 3] = [1, 2] := by
  decide

/-! ### The fix: `release` refuses a slot that is already free

`guard id >= 0, id < highWater, !free.contains(id) else { return }`. With it `Sep` needs no
protocol of the caller: it holds after ANY sequence of calls on a fresh allocator, and so does
"never twice". -/

/-- `release(_:)` with the guard. -/
def releaseGuarded (id : Nat) (s : Alloc) : Alloc := if id ∈ s.free then s else release id s

def execG : Op → Alloc → Alloc
  | .release id, s => releaseGuarded id s
  | op, s => exec op s

def runG : List Op → Alloc → Alloc
  | [], s => s
  | op :: ops, s => runG ops (execG op s)

theorem sep_execG {s : Alloc} (hs : Sep s) (op : Op) : Sep (execG op s) := by
  cases op with
  | allocate => exact sep_allocate hs
  | claim id => exact sep_claim hs id
  | release id =>
    show Sep (releaseGuarded id s)
    unfold releaseGuarded
    split
    · exact hs
    · rename_i hid; exact sep_release hs hid
  | commit => exact sep_commit s
  | rollback => exact sep_rollback s
  | raise n =>
    show Sep (raiseHighWater n s)
    unfold raiseHighWater
    split
    · exact hs
    · exact hs

theorem inside_execG {s : Alloc} (h : Inside s) (op : Op) : Inside (execG op s) := by
  cases op with
  | allocate => exact inside_allocate h
  | claim id => exact inside_claim h id
  | release id =>
    show Inside (releaseGuarded id s)
    unfold releaseGuarded
    split
    · exact h
    · exact inside_release h id
  | commit => exact inside_commit h
  | rollback => exact inside_rollback h
  | raise n => exact inside_raise h n

/-- `Inside` and `Sep` after any calls at all, in any order, on a restored allocator. -/
theorem guarded_invariant (available : List Nat) (highWater : Nat) (ops : List Op) :
    Inside (runG ops (init available highWater)) ∧ Sep (runG ops (init available highWater)) := by
  have h : ∀ (ops : List Op) (s : Alloc), Inside s → Sep s → Inside (runG ops s) ∧ Sep (runG ops s) := by
    intro ops
    induction ops with
    | nil => intro s h hs; exact ⟨h, hs⟩
    | cons op ops ih => intro s h hs; exact ih _ (inside_execG h op) (sep_execG hs op)
  exact h ops _ (inside_init available highWater) (fun i hi => by cases hi)

theorem parked_execG {id : Nat} {s : Alloc} (h : Parked id s) (op : Op) (hop : op ≠ .commit) :
    Parked id (execG op s) := by
  cases op with
  | release j =>
    show Parked id (releaseGuarded j s)
    unfold releaseGuarded
    split
    · exact h
    · exact parked_exec h (.release j) hop
  | allocate => exact parked_exec h .allocate hop
  | claim j => exact parked_exec h (.claim j) hop
  | commit => exact absurd rfl hop
  | rollback => exact parked_exec h .rollback hop
  | raise n => exact parked_exec h (.raise n) hop

theorem owned_execG {id : Nat} {s : Alloc} (h : Owned id s) (op : Op) (hop : op ≠ .release id) :
    Owned id (execG op s) := by
  cases op with
  | release j =>
    show Owned id (releaseGuarded j s)
    unfold releaseGuarded
    split
    · exact h
    · exact owned_exec h (.release j) hop
  | allocate => exact owned_exec h .allocate hop
  | claim j => exact owned_exec h (.claim j) hop
  | commit => exact owned_exec h .commit hop
  | rollback => exact owned_exec h .rollback hop
  | raise n => exact owned_exec h (.raise n) hop

theorem parked_runG (id : Nat) : ∀ (ops : List Op) (s : Alloc), Parked id s → quiet id true ops = true →
    Parked id (runG ops s) := by
  intro ops
  induction ops with
  | nil => intro s h _; exact h
  | cons op ops ih =>
    intro s h hq
    cases op <;> simp [quiet] at hq
    all_goals exact ih _ (parked_execG h _ (by simp)) hq

theorem owned_runG (id : Nat) : ∀ (ops : List Op) (s : Alloc), Owned id s → quiet id false ops = true →
    Parked id (runG ops s) := by
  intro ops
  induction ops with
  | nil => intro s h _; exact ⟨h.1, h.2.2⟩
  | cons op ops ih =>
    intro s h hq
    by_cases hr : op = .release id
    · rw [hr] at hq
      have hq' : quiet id true ops = true := by simpa [quiet] using hq
      rw [hr]
      exact parked_runG id ops _ (parked_execG ⟨h.1, h.2.2⟩ (.release id) (by simp)) hq'
    · have hq' : quiet id false ops = true := by
        cases op with
        | release j =>
          have hj : j ≠ id := fun e => hr (by rw [e])
          have hb : (j == id) = false := beq_false_of_ne hj
          simpa [quiet, hb] using hq
        | allocate => simpa [quiet] using hq
        | claim j => simpa [quiet] using hq
        | commit => simpa [quiet] using hq
        | rollback => simpa [quiet] using hq
        | raise n => simpa [quiet] using hq
      exact ih _ (owned_execG h op hr) hq'

/-- NEVER TWICE, WITH NO PROTOCOL OF THE CALLER. Any calls `before` on a restored allocator; then
`allocate` returns a slot; then any calls with no `commit` after a `release` of that slot: the
next `allocate` returns another. -/
theorem guarded_allocate_not_twice (available : List Nat) (highWater : Nat) (before ops : List Op)
    (hq : quiet (allocate (runG before (init available highWater))).1 false ops = true) :
    (allocate (runG ops (allocate (runG before (init available highWater))).2)).1
      ≠ (allocate (runG before (init available highWater))).1 :=
  have h := guarded_invariant available highWater before
  parked_no_alloc (owned_runG _ ops _ (allocate_owned h.1 h.2) hq)

/-- The refuting input through the guard: the second `allocate` extends the file. -/
theorem guarded_released_free_slot :
    (allocate (releaseGuarded 5 ⟨[5], [], 6⟩)).1 = 5 ∧
    (allocate (commit (allocate (releaseGuarded 5 ⟨[5], [], 6⟩)).2)).1 = 6 := by
  decide

end Omni.SlotAllocator
