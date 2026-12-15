import Omni.Bytes

/-
The pool of `BulkDirWalker.walk` (Sources/OmniKit/BulkDirWalker.swift; invariant 9 of the engine
inventory).

INVARIANT. Under the lock, `pending == stack.count + (directories popped and not yet finished)`.
The pool's workers leave on `pending <= 0`, so a count that ran low would end the walk with
folders unread, and one that ran high would leave every worker waiting for good.

Proved here, for the transition system below:
  `inv_init`, `inv_pop`, `inv_stop`, `inv_finish`, `reachable_inv`
                          the count holds at the start and after every pop, stop and finish;
  `pending_nonneg`        so `pending` is never negative and `pending <= 0` means zero;
  `pop_has_dir`           a worker past both tests finds the stack non-empty (`removeLast` is safe);
  `exit_means_done`, `reachable_exit`
                          a worker exits only when the walk was stopped, or when the stack is
                          empty and no directory is in flight;
  `wait_means_in_flight`  a worker waits only while some directory is in flight, whose finish
                          broadcasts;
  `wait_not_exit`         the wait and exit tests never both hold.
Nothing is refuted. NOT PROVED: termination (that every admitted directory is listed and the call
returns); it needs fairness of the lock and is outside this model.

HOW THE MODEL MAPS TO THE SWIFT. The state is what `Shared` holds under `shared.lock`, plus
`inFlight`, which the Swift does not store: the directories popped and not yet finished. Each
transition is one critical section.
  `pop`     a worker past `while stack.isEmpty && !stopped && pending > 0 { wait }` and past
            `if stopped || (stack.isEmpty && pending <= 0) { break }` does `stack.removeLast()`;
  `stop`    a worker holding a directory finds `!shouldContinue()` and sets `stopped = true`. It
            leaves, and its directory is never finished: it stays counted in `inFlight`;
  `finish`  a worker holding a directory appends the subdirectories it admits and does
            `pending += subdirs.count - 1`. This runs after a stop as well, as in the Swift.
Which directory `removeLast` returns, what `list` reads, `shouldDescend`, `keep`, `deliver` and
`unreadable` play no part in the count and are not modelled: `finish` takes any list of
subdirectories.
-/
namespace Omni.Walker
open Omni

structure State where
  stack : List Path
  pending : Int
  inFlight : Nat
  stopped : Bool

/-- `init(_ roots: [String]) { stack = roots; pending = roots.count }` -/
def init (roots : List Path) : State := ⟨roots, roots.length, 0, false⟩

/-- `shared.stack.isEmpty && !shared.stopped && shared.pending > 0`: the worker waits. -/
def waits (s : State) : Bool := s.stack.isEmpty && !s.stopped && decide (s.pending > 0)

/-- `shared.stopped || (shared.stack.isEmpty && shared.pending <= 0)`: the worker leaves. -/
def exits (s : State) : Bool := s.stopped || (s.stack.isEmpty && decide (s.pending ≤ 0))

/-- `let dir = shared.stack.removeLast()` -/
def pop (s : State) : State := { s with stack := s.stack.dropLast, inFlight := s.inFlight + 1 }

/-- `shared.stopped = true` -/
def stop (s : State) : State := { s with stopped := true }

/-- `shared.stack.append(contentsOf: subdirs); shared.pending += subdirs.count - 1` -/
def finish (subdirs : List Path) (s : State) : State :=
  { s with stack := s.stack ++ subdirs, pending := s.pending + ((subdirs.length : Int) - 1),
           inFlight := s.inFlight - 1 }

/-- `pending` counts the work outstanding. -/
def Inv (s : State) : Prop := s.pending = (s.stack.length : Int) + (s.inFlight : Int)

theorem inv_init (roots : List Path) : Inv (init roots) := by
  show ((roots.length : Nat) : Int) = ((roots.length : Nat) : Int) + ((0 : Nat) : Int)
  omega

theorem inv_pop {s : State} (h : Inv s) (hne : s.stack ≠ []) : Inv (pop s) := by
  have hpos : 0 < s.stack.length := by
    cases hst : s.stack with
    | nil => exact absurd hst hne
    | cons x xs => simp
  unfold Inv at h
  show s.pending = ((s.stack.dropLast.length : Nat) : Int) + ((s.inFlight + 1 : Nat) : Int)
  rw [List.length_dropLast]
  omega

theorem inv_stop {s : State} (h : Inv s) : Inv (stop s) := h

theorem inv_finish {s : State} (h : Inv s) (hf : 0 < s.inFlight) (subdirs : List Path) :
    Inv (finish subdirs s) := by
  unfold Inv at h
  show s.pending + ((subdirs.length : Int) - 1)
    = (((s.stack ++ subdirs).length : Nat) : Int) + ((s.inFlight - 1 : Nat) : Int)
  rw [List.length_append]
  omega

theorem pending_nonneg {s : State} (h : Inv s) : 0 ≤ s.pending := by
  unfold Inv at h
  omega

/-- A worker that neither waits nor leaves has a directory to take. -/
theorem pop_has_dir {s : State} (hw : waits s = false) (he : exits s = false) : s.stack ≠ [] := by
  intro hnil
  unfold waits at hw
  unfold exits at he
  rw [hnil] at hw he
  cases hs : s.stopped <;> simp [hs] at hw he
  all_goals omega

/-- ... and the walk is not stopped. -/
theorem pop_not_stopped {s : State} (he : exits s = false) : s.stopped = false := by
  unfold exits at he
  cases hs : s.stopped with
  | false => rfl
  | true => rw [hs] at he; simp at he

/-- A WORKER EXITS ONLY WHEN STOPPED OR WHEN NOTHING IS LEFT: the stack is empty and no directory
is in flight. -/
theorem exit_means_done {s : State} (h : Inv s) (he : exits s = true) :
    s.stopped = true ∨ (s.stack = [] ∧ s.inFlight = 0) := by
  unfold exits at he
  cases hs : s.stopped with
  | true => exact Or.inl rfl
  | false =>
    right
    rw [hs] at he
    simp only [Bool.false_or, Bool.and_eq_true, List.isEmpty_iff, decide_eq_true_eq] at he
    obtain ⟨hnil, hp⟩ := he
    refine ⟨hnil, ?_⟩
    unfold Inv at h
    rw [hnil] at h
    simp only [List.length_nil] at h
    omega

/-- A worker waits only while a directory is in flight. -/
theorem wait_means_in_flight {s : State} (h : Inv s) (hw : waits s = true) : 0 < s.inFlight := by
  unfold waits at hw
  simp only [Bool.and_eq_true, List.isEmpty_iff, Bool.not_eq_true', decide_eq_true_eq] at hw
  obtain ⟨⟨hnil, _⟩, hp⟩ := hw
  unfold Inv at h
  rw [hnil] at h
  simp only [List.length_nil] at h
  omega

theorem wait_not_exit {s : State} (hw : waits s = true) : exits s = false := by
  unfold waits at hw
  simp only [Bool.and_eq_true, List.isEmpty_iff, Bool.not_eq_true', decide_eq_true_eq] at hw
  obtain ⟨⟨_, hs⟩, hp⟩ := hw
  unfold exits
  rw [hs]
  simp only [Bool.false_or, Bool.and_eq_false_iff, decide_eq_false_iff_not]
  right
  omega

/-- The states the pool can reach from `Shared(live)`. -/
inductive Reachable (roots : List Path) : State → Prop
  | start : Reachable roots (init roots)
  | pop {s : State} : Reachable roots s → waits s = false → exits s = false → Reachable roots (pop s)
  | stop {s : State} : Reachable roots s → 0 < s.inFlight → Reachable roots (stop s)
  | finish {s : State} (subdirs : List Path) : Reachable roots s → 0 < s.inFlight →
      Reachable roots (finish subdirs s)

/-- `pending == stack.count + inFlight` in every state the pool reaches. -/
theorem reachable_inv {roots : List Path} {s : State} (h : Reachable roots s) : Inv s := by
  induction h with
  | start => exact inv_init roots
  | pop _ hw he ih => exact inv_pop ih (pop_has_dir hw he)
  | stop _ _ ih => exact inv_stop ih
  | finish subdirs _ hf ih => exact inv_finish ih hf subdirs

/-- In every reachable state a worker that leaves does so because the walk was stopped or because
nothing is left. -/
theorem reachable_exit {roots : List Path} {s : State} (h : Reachable roots s) (he : exits s = true) :
    s.stopped = true ∨ (s.stack = [] ∧ s.inFlight = 0) :=
  exit_means_done (reachable_inv h) he

end Omni.Walker
