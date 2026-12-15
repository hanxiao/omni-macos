/-
The index-run flags of App/AppModel.swift: one Indexer, one run at a time, and the work that
waits behind a run.

INVARIANTS.
  I1  At most one index run is outstanding per Indexer: `runsOutstanding <= 1`.
  I2  `pendingRootRemovals` is taken only in a turn where no run is outstanding. A removal is
      deferred because a run re-inserts the folder's rows; taken early, the delete races it.
  I3  A consumed `restartAfterPause` starts a pass in that turn or leaves a recorded reason that
      will: the flag set again, `passAfterFolderDrop`, a folder drop whose end is `restartOrPark`,
      or the user's Pause (whose Resume starts the pass).

REFUTED for the code before 2026-12-14 (`current`: neither guard), each by a concrete list of turns
checked by `decide`:
  `ce1_removal_races_pass`   I2: a folder drop's completion takes a deferred removal while the
                             pass it waits for is alive (CE-1).
  `ce2_restart_lost`         I3: a folder drop's completion consumes `restartAfterPause` while a
                             pass runs; nothing starts and nothing is recorded (CE-2).
  `ce3_two_runs`             I1: `restartOrPark` writes `.paused` over a live pass, Resume then
                             commits a second pass on the same Indexer, `runsOutstanding == 2`
                             (CE-3, by a drop whose end is `restartOrPark`).
  `ce3b_two_runs`            I1 again, by the route through `drainDeferredAfterPass`.

PROVED for the code with two guards (`fixed`, which the Swift has since 2026-12-14), for every list
of turns of any length:
  `fixed_one_run` (I1), `fixed_removals_wait` (I2), `fixed_restart_kept` (I3),
  `fixed_flags_describe_run` (`indexState == .indexing` exactly when a pass is out, and the
  counter equals the runs really out).
The proof is an inductive invariant (`inv`): it holds at `init` and `inv_step` shows every turn
keeps it. `inv_step` is by exhaustion: `inv` bounds every counter, so the states that satisfy it
are finitely many, and the kernel evaluates all of them against all 19 turns (`inductive_check`,
`decide +kernel`, no native code). This is a proof for unbounded traces, not a bounded search.
`current_not_inductive` is the control: the same check is false with no guard and with either alone.

THE TWO GUARDS, and each is needed (`drain_guard_needed`, `park_guard_needed`):
  `Guards.drain`  in `drainDeferredAfterPass`, after `guard !isPaperRunning else { return }`:
                  `guard !isIndexWorkInFlight else { return }`
                  (indexState != .indexing, activeRoots.isEmpty, !fsReconcileInFlight).
  `Guards.park`   in `restartOrPark`, first line: `if userPaused { indexState = .paused; return }`
                  becomes `if userPaused { if indexState != .indexing { indexState = .paused }; return }`.

HOW THE MODEL MAPS TO THE SWIFT. One `Ev` is one main-actor turn; `handle` runs the Swift
functions that turn calls, in the Swift's order. Each definition names its function. Line numbers
are the working tree's when this was written.

ABSTRACTIONS, each a place where the model is smaller than the Swift:
  - No stand-down: `ocrRunActive`, `neuralEngineHoldsText`, `powerHold`, `indexWritesBlocked`,
    `isPaperRunning` are false throughout, so `indexStandingDown` is false and the guards on them
    never fire. `vectorSpaceDiffers` is false too.
  - There is always something to index (`activeRootsToIndex` or a Photos source is non-empty).
  - Runs are full passes and watcher reconciles. No catch-up (`pendingCatchUpRoots` empty,
    `catchUpPendingRoots` a no-op), no tag batch (`explicitRetagSince == nil`,
    `scheduleTagBackfill` a no-op), no `drainIdleUpkeep`. `fsDrainThenResume` is false (the event
    wait limit never fires), so `finishPass`'s two `wantFSDrain` branches are not modelled.
  - No model or index switch (`bootstrap`, `abandonStuckUpdateRun`, `releaseOpenIndex`) and no
    watchdog (`lookAtQueue`): `updateRunID` is never stale, and a pass goes stale only by a newer
    `startIndexing`.
  - Sets are a Bool (empty or not). Folder drops in flight are two Bools, one per kind of `then`
    closure, and a drop's completion says whether more of its kind remain (`more`). Whether a
    delete overlaps a root to index is the environment's choice while a drop is in flight
    (`overlapOn`, `deleteDone`); this allows more than the Swift does, which is safe for the proofs,
    and the counterexamples do not use it.
  - A reconcile drains every pending path, and a cancelled one puts every path back.
  - A run that ends reports `cancelled` only if the Indexer's flag is set (`enabled`); it may also
    report a natural end with the flag set (it finished in that instant).
  - I3 is the per-turn statement only: that a recorded reason is later served is not proved here.
-/
namespace Omni.RunState

inductive IndexState where
  | idle | indexing | paused
  deriving DecidableEq, Repr

def IndexState.isIndexing : IndexState → Bool
  | .indexing => true
  | _ => false

def IndexState.isPaused : IndexState → Bool
  | .paused => true
  | _ => false

/-- The two guards. `current`, the code before them, has neither. -/
structure Guards where
  /-- `drainDeferredAfterPass` returns while index work is in flight. -/
  drain : Bool
  /-- `restartOrPark` does not write `.paused` over `.indexing`. -/
  park : Bool
  deriving DecidableEq, Repr

def current : Guards := ⟨false, false⟩
def fixed : Guards := ⟨true, true⟩

structure S where
  /-- `runsOutstanding` -/
  runs : Nat
  /-- `indexState` -/
  st : IndexState
  userPaused : Bool
  /-- `fsReconcileInFlight`; in this model also "a reconcile task is out" (nothing abandons one). -/
  reconcile : Bool
  /-- `!activeRoots.isEmpty` -/
  activeRoots : Bool
  /-- `!pendingRootRemovals.isEmpty` -/
  removals : Bool
  /-- `restartAfterPause` -/
  restart : Bool
  /-- `passAfterFolderDrop` -/
  passAfterDrop : Bool
  /-- `!pendingFSPaths.isEmpty` -/
  fsPending : Bool
  /-- Some pending path is under a root (the reconcile's `touched` is non-empty). -/
  fsTouch : Bool
  /-- Off the main actor: a pass of the current `indexGen` is out (launched, completion not run). -/
  passLive : Bool
  /-- Off the main actor: passes of an older `indexGen` still out. -/
  stale : Nat
  /-- The Indexer's cancel flag (`cancel`, `resetCancelled`). -/
  cancelled : Bool
  /-- A `dropFolders` in flight whose `then` starts nothing (`{}`, `requeuePromoted`). -/
  dropPlain : Bool
  /-- A `dropFolders` in flight whose `then` is `restartOrPark` (from `finishPass`). -/
  dropRestart : Bool
  /-- `overlapsFolderDrop` holds for a root to index: a drop is deleting over it. -/
  dropOverlap : Bool
  /-- This turn: `restartAfterPause` was read true and cleared. -/
  consumed : Bool
  /-- This turn: `startIndexing` committed a pass. -/
  started : Bool
  /-- I2 broken at some turn: removals taken with `runsOutstanding > 0`. -/
  removalRaced : Bool
  /-- I3 broken at some turn. -/
  restartLost : Bool
  /-- The chain of `restartOrPark` and `drainDeferredAfterPass` ran deeper than `fuel`. -/
  fuelOut : Bool
  deriving DecidableEq, Repr

def init : S :=
  ⟨0, .idle, false, false, false, false, false, false, false, false, false, 0, false, false, false, false,
   false, false, false, false, false⟩

/-- `startIndexing` (9068-9207), the main-actor part: the guards in order, then the commit. -/
def startIndexing (s : S) : S :=
  if s.userPaused then s                                     -- guard !userPaused
  else if s.st.isIndexing then s                             -- guard indexState != .indexing
  else if s.activeRoots || s.reconcile then                  -- guard activeRoots.isEmpty, !fsReconcileInFlight
    { s with restart := true, cancelled := true }
  else if s.dropOverlap then { s with passAfterDrop := true }
  else
    { s with st := .indexing, stale := s.stale + s.passLive.toNat, passLive := true,
             cancelled := false,                             -- indexer.resetCancelled()
             runs := s.runs + 1, started := true }

/-- `dropFolders` (7182-7199), the call: a delete and VACUUM start off the main actor. -/
def dropFolders (thenRestart : Bool) (s : S) : S :=
  if thenRestart then { s with dropRestart := true } else { s with dropPlain := true }

/-- `let removed = pendingRootRemovals; pendingRootRemovals.removeAll()` with `removed` non-empty.
Records I2's breach when a run is outstanding. -/
def takeRemovals (s : S) : S :=
  { s with removals := false, removalRaced := s.removalRaced || !(s.runs == 0) }

/-- `drainPendingFSChanges` (9626-9750), the main-actor part up to the launch. -/
def drainFS (s : S) : S :=
  if s.userPaused || !s.fsPending || s.reconcile then s
  else if s.st.isPaused then s                               -- guard indexState != .paused
  else if s.st.isIndexing || s.activeRoots then s            -- guard indexState != .indexing, activeRoots.isEmpty
  else
    { s with cancelled := false, fsPending := false, fsTouch := false, activeRoots := s.fsTouch,
             reconcile := true, runs := s.runs + 1 }

/-- The end of `drainDeferredAfterPass` (9395-9404): `catchUpPendingRoots` (nothing queued), then
the watcher queue, then upkeep and tags (nothing to do). -/
def drainTail (s : S) : S :=
  if !s.st.isIndexing && !s.activeRoots && !s.reconcile then drainFS s else s

/-- `restartOrPark` (9306-9316) when the flag is true, `drainDeferredAfterPass` (9370-9405) when
false. They call each other; the Nat bounds the depth, and `fuelOut` says if it was reached. -/
def chain (g : Guards) : Nat → Bool → S → S
  | 0, _, s => { s with fuelOut := true }
  | n + 1, true, s =>
    if s.userPaused then
      (if g.park && s.st.isIndexing then s else { s with st := .paused })
    else
      let s := startIndexing s
      if s.st.isIndexing then s
      else
        let s := { s with st := .idle }                      -- indexStandingDown is false
        if s.activeRoots || s.reconcile then s
        else chain g n false s
  | n + 1, false, s =>
    if g.drain && (s.st.isIndexing || s.activeRoots || s.reconcile) then s
    else if s.removals then dropFolders false (takeRemovals s)
    else if s.restart then chain g n true { s with restart := false, consumed := true }
    else drainTail s

def fuel : Nat := 6
def restartOrPark (g : Guards) (s : S) : S := chain g fuel true s
def drainDeferredAfterPass (g : Guards) (s : S) : S := chain g fuel false s

/-- `finishPass` (9211-9301) with `p.cancelled = c`, outside a benchmark run. -/
def finishPass (g : Guards) (c : Bool) (s : S) : S :=
  let removed := s.removals
  let s := if removed then takeRemovals s else s
  let wantRestart := s.restart
  let s := { s with restart := false, consumed := s.consumed || wantRestart }
  if removed then dropFolders true { s with st := .idle }
  else if wantRestart then restartOrPark g { s with st := .idle }
  else
    let s := { s with st := .idle }
    if c then restartOrPark g s else drainDeferredAfterPass g s

/-- One main-actor turn. -/
inductive Ev where
  /-- `startIndexing()` called by the app itself (launch, a hold released). -/
  | start
  /-- `resumeIndexing`: Resume, Update, Index, Reindex. -/
  | resume
  /-- `userPauseIndexing` -/
  | userPause
  /-- `removeRoot` (and `deleteRowsUnder`, the same on these flags). -/
  | removeRoot
  /-- `neuralEnginePhaseReached(.media / .video)`: the closure `index`. -/
  | anePhase
  /-- A watcher callback buffers paths. -/
  | fsEvent (underRoot : Bool)
  /-- `drainPendingFSChanges()` called from the watcher's own timer. -/
  | drainFS
  /-- The current pass's completion on the main actor (`p.done`, or the prelude's exit). -/
  | passDone (cancelled : Bool)
  /-- A superseded pass's completion: the counter only (`guard gen == self.indexGen`). -/
  | stalePassDone
  /-- The reconcile's completion. -/
  | reconcileDone (cancelled : Bool)
  /-- A folder drop's last `MainActor.run`. -/
  | dropDone (thenRestart more : Bool)
  /-- The environment: a delete in flight now overlaps a root to index. -/
  | overlapOn
  /-- `MainActor.run { self.folderDropsRunning.subtract(folders) }`: no delete overlaps any more. -/
  | deleteDone
  deriving DecidableEq, Repr

/-- Whether the turn can happen in this state. -/
def enabled (s : S) : Ev → Bool
  | .passDone c => s.passLive && (!c || s.cancelled)
  | .stalePassDone => !(s.stale == 0)
  | .reconcileDone c => s.reconcile && (!c || s.cancelled)
  | .dropDone r _ => if r then s.dropRestart else s.dropPlain
  | .overlapOn => s.dropPlain || s.dropRestart
  | _ => true

def handle (g : Guards) (s : S) : Ev → S
  | .start => startIndexing s
  | .resume => startIndexing { s with userPaused := false }                    -- 9777-9780
  | .userPause =>                                                              -- 9765-9771
    if s.st.isIndexing then { s with userPaused := true, cancelled := true }
    else if s.activeRoots || s.reconcile then { s with userPaused := true, st := .paused, cancelled := true }
    else s
  | .removeRoot =>                                                             -- 7510-7541
    if s.st.isIndexing || s.activeRoots || s.reconcile then { s with removals := true, cancelled := true }
    else dropFolders false s
  | .anePhase => if s.st.isIndexing then { s with restart := true } else startIndexing s   -- 2924
  | .fsEvent u => { s with fsPending := true, fsTouch := s.fsTouch || u }
  | .drainFS => drainFS s
  | .passDone c => finishPass g c { s with passLive := false, runs := s.runs - 1 }          -- 9167-9171, 9194-9204
  | .stalePassDone => { s with stale := s.stale - 1, runs := s.runs - 1 }
  | .reconcileDone c =>                                                        -- 9696-9748
    let s := if c then { s with fsPending := true, fsTouch := s.fsTouch || s.activeRoots } else s
    drainDeferredAfterPass g { s with runs := s.runs - 1, activeRoots := false, reconcile := false }
  | .dropDone r more =>                                                        -- 7192-7197
    let s := if more then s else (if r then { s with dropRestart := false } else { s with dropPlain := false })
    let s := if s.dropPlain || s.dropRestart then s else { s with dropOverlap := false }
    let s := if r then restartOrPark g s else s                                -- then()
    let s := if s.passAfterDrop then startIndexing { s with passAfterDrop := false } else s
    drainDeferredAfterPass g s
  | .overlapOn => { s with dropOverlap := true }
  | .deleteDone => { s with dropOverlap := false }

/-- One turn, and I3 judged at its end: a consumed restart with no pass started and no reason left. -/
def step (g : Guards) (s : S) (e : Ev) : S :=
  if enabled s e then
    let t := handle g s e
    { t with restartLost := t.restartLost ||
               (t.consumed && !(t.started || t.restart || t.passAfterDrop || t.userPaused || t.dropRestart)),
             consumed := false, started := false }
  else s

def run (g : Guards) (s : S) (es : List Ev) : S := es.foldl (step g) s

/-- Every turn of the list can happen where it stands. -/
def feasible (g : Guards) : S → List Ev → Bool
  | _, [] => true
  | s, e :: es => enabled s e && feasible g (step g s e) es

/-! ### The code before the guards, refuted -/

/-- CE-1. Remove folder A while idle (its delete and VACUUM start); Update starts a pass; remove
folder B (deferred behind the pass, which is cancelled); A's VACUUM ends before the pass is back. -/
def ce1 : List Ev := [.removeRoot, .resume, .removeRoot, .dropDone false false]

theorem ce1_removal_races_pass :
    feasible current init ce1 = true
    ∧ (run current init ce1).removalRaced = true      -- B's removal was taken
    ∧ (run current init ce1).passLive = true          -- while the pass it waited for is out
    ∧ (run current init ce1).runs = 1
    ∧ (run current init ce1).dropPlain = true         -- and B's delete is running beside it
    -- the pass then ends and finds no removal left to make
    ∧ (run current init (ce1 ++ [.passDone true])).removals = false := by
  decide

/-- CE-2. A folder drop in flight, a pass running; the Neural Engine's video phase asks for one
more pass; the drop ends and consumes the request; the pass finishes on its own. -/
def ce2 : List Ev := [.removeRoot, .resume, .anePhase, .dropDone false false, .passDone false]

theorem ce2_restart_lost :
    feasible current init ce2 = true
    ∧ (run current init ce2).restartLost = true
    -- at the end: idle, nothing out, nothing recorded
    ∧ (run current init ce2).st = .idle ∧ (run current init ce2).runs = 0
    ∧ (run current init ce2).restart = false ∧ (run current init ce2).passAfterDrop = false
    ∧ (run current init ce2).dropPlain = false ∧ (run current init ce2).dropRestart = false
    -- the same turns with the guards end with the asked-for pass running
    ∧ (run fixed init ce2).st = .indexing ∧ (run fixed init ce2).restartLost = false := by
  decide

/-- CE-3. A pass runs, a folder is removed, the pass ends and its `finishPass` starts the drop
whose end is `restartOrPark`; Update starts a pass; Pause; the drop ends and writes `.paused` over
the pass still winding down; Resume. -/
def ce3 : List Ev :=
  [.resume, .removeRoot, .passDone true, .resume, .userPause, .dropDone true false, .resume]

theorem ce3_two_runs :
    feasible current init ce3 = true
    -- after the drop's end: `.paused`, with the pass out and no flag claiming it
    ∧ (run current init (ce3.take 6)).st = .paused ∧ (run current init (ce3.take 6)).passLive = true
    -- after Resume: two runs on one Indexer, the first revived by `resetCancelled`
    ∧ (run current init ce3).runs = 2 ∧ (run current init ce3).stale = 1
    ∧ (run current init ce3).cancelled = false := by
  decide

/-- CE-3 by the other route: any drop, and `restartAfterPause` set while the pass runs. -/
def ce3b : List Ev := [.removeRoot, .resume, .anePhase, .userPause, .dropDone false false, .resume]

theorem ce3b_two_runs :
    feasible current init ce3b = true ∧ (run current init ce3b).runs = 2 := by
  decide

/-- Each guard is needed: with only the other one, a trace above still breaks an invariant. -/
theorem park_guard_needed : (run ⟨true, false⟩ init ce3).runs = 2 := by decide

theorem drain_guard_needed :
    (run ⟨false, true⟩ init ce1).removalRaced = true ∧ (run ⟨false, true⟩ init ce2).restartLost = true := by
  decide

/-! ### The guarded code: the invariant -/

/-- The inductive invariant. -/
def inv (s : S) : Bool :=
  decide (s.runs ≤ 1) && decide (s.stale = 0)
  && !s.consumed && !s.started && !s.removalRaced && !s.restartLost && !s.fuelOut
  -- the counter is the runs really out
  && (s.runs == s.passLive.toNat + s.reconcile.toNat)
  -- `.indexing` exactly when a pass is out
  && (s.passLive == s.st.isIndexing)
  -- only a reconcile holds `activeRoots` here
  && (!s.activeRoots || s.reconcile)
  -- an overlap, and a pass waiting for a drop's end, have a drop in flight behind them
  && (!s.dropOverlap || s.dropPlain || s.dropRestart)
  && (!s.passAfterDrop || s.dropPlain || s.dropRestart)

theorem inv_init : inv init = true := by decide

theorem inv_bounds {s : S} (h : inv s = true) :
    s.runs ≤ 1 ∧ s.stale = 0 ∧ s.consumed = false ∧ s.started = false ∧ s.removalRaced = false
      ∧ s.restartLost = false ∧ s.fuelOut = false := by
  simp only [inv, Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at h
  obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, _⟩, _⟩, _⟩, _⟩, _⟩ := h
  exact ⟨h1, h2, h3, h4, h5, h6, h7⟩

/-! ### Every state the invariant allows, and every turn -/

def Ev.all : List Ev :=
  [.start, .resume, .userPause, .removeRoot, .anePhase, .fsEvent false, .fsEvent true, .drainFS,
   .passDone false, .passDone true, .stalePassDone, .reconcileDone false, .reconcileDone true,
   .dropDone false false, .dropDone false true, .dropDone true false, .dropDone true true,
   .overlapOn, .deleteDone]

theorem Ev.mem_all (e : Ev) : e ∈ Ev.all := by
  cases e with
  | fsEvent b => cases b <;> decide
  | passDone b => cases b <;> decide
  | reconcileDone b => cases b <;> decide
  | dropDone a b => cases a <;> cases b <;> decide
  | _ => decide

def allB (p : Bool → Bool) : Bool := p false && p true
def allSt (p : IndexState → Bool) : Bool := p .idle && p .indexing && p .paused

theorem allB_spec {p : Bool → Bool} (h : allB p = true) (b : Bool) : p b = true := by
  simp only [allB, Bool.and_eq_true] at h
  cases b
  · exact h.1
  · exact h.2

theorem allSt_spec {p : IndexState → Bool} (h : allSt p = true) (x : IndexState) : p x = true := by
  simp only [allSt, Bool.and_eq_true] at h
  cases x
  · exact h.1.1
  · exact h.1.2
  · exact h.2

/-- `p` on every state with the counter 0 or 1, no stale pass and the per-turn marks clear: the
states `inv` allows are among these (`inv_bounds`). -/
def allStates (p : S → Bool) : Bool :=
  allB fun r => allSt fun st => allB fun up => allB fun rc => allB fun ar => allB fun rm =>
  allB fun rs => allB fun pad => allB fun fp => allB fun ft => allB fun pl => allB fun cn =>
  allB fun dp => allB fun dr => allB fun dov =>
    p ⟨cond r 1 0, st, up, rc, ar, rm, rs, pad, fp, ft, pl, 0, cn, dp, dr, dov, false, false, false, false, false⟩

theorem allStates_spec {p : S → Bool} (h : allStates p = true) (s : S) (hi : inv s = true) : p s = true := by
  obtain ⟨hr, hs, h1, h2, h3, h4, h5⟩ := inv_bounds hi
  obtain ⟨runs, st, up, rc, ar, rm, rs, pad, fp, ft, pl, stale, cn, dp, dr, dov, a1, a2, a3, a4, a5⟩ := s
  dsimp only at hr hs h1 h2 h3 h4 h5
  subst hs h1 h2 h3 h4 h5
  unfold allStates at h
  have key : ∀ r : Bool,
      p ⟨cond r 1 0, st, up, rc, ar, rm, rs, pad, fp, ft, pl, 0, cn, dp, dr, dov, false, false, false, false, false⟩ = true := by
    intro r
    have h := allB_spec h r
    have h := allSt_spec h st
    have h := allB_spec h up
    have h := allB_spec h rc
    have h := allB_spec h ar
    have h := allB_spec h rm
    have h := allB_spec h rs
    have h := allB_spec h pad
    have h := allB_spec h fp
    have h := allB_spec h ft
    have h := allB_spec h pl
    have h := allB_spec h cn
    have h := allB_spec h dp
    have h := allB_spec h dr
    have h := allB_spec h dov
    exact h
  match runs, hr with
  | 0, _ => exact key false
  | 1, _ => exact key true
  | n + 2, hr => omega

/-- Every turn from `s` keeps the invariant. -/
def keeps (g : Guards) (s : S) : Bool := Ev.all.all fun e => inv (step g s e)

/-- The exhaustive check, by the kernel: every state the invariant allows, every turn. -/
theorem inductive_check : allStates (fun s => !inv s || keeps fixed s) = true := by
  decide +kernel

/-- The check can fail: the same exhaustive check is false for the code with neither guard, and with
either guard alone. -/
theorem current_not_inductive :
    allStates (fun s => !inv s || keeps current s) = false
    ∧ allStates (fun s => !inv s || keeps ⟨true, false⟩ s) = false
    ∧ allStates (fun s => !inv s || keeps ⟨false, true⟩ s) = false := by
  decide +kernel

/-- INDUCTIVE. With the two guards, a turn from a state that satisfies the invariant ends in one
that does. -/
theorem inv_step (s : S) (e : Ev) (h : inv s = true) : inv (step fixed s e) = true := by
  have hc := allStates_spec inductive_check s h
  simp only [h, Bool.not_true, Bool.false_or] at hc
  exact List.all_eq_true.mp hc e (Ev.mem_all e)

theorem inv_run (s : S) (h : inv s = true) (es : List Ev) : inv (run fixed s es) = true := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (step fixed s e) (inv_step s e h)

theorem inv_reachable (es : List Ev) : inv (run fixed init es) = true := inv_run init inv_init es

/-- I1. With the guards, after any turns at most one run is outstanding. -/
theorem fixed_one_run (es : List Ev) : (run fixed init es).runs ≤ 1 :=
  (inv_bounds (inv_reachable es)).1

/-- I2. With the guards, no turn ever takes `pendingRootRemovals` with a run outstanding. -/
theorem fixed_removals_wait (es : List Ev) : (run fixed init es).removalRaced = false :=
  (inv_bounds (inv_reachable es)).2.2.2.2.1

/-- I3. With the guards, no turn ever consumes `restartAfterPause` without starting a pass or
leaving a recorded reason. -/
theorem fixed_restart_kept (es : List Ev) : (run fixed init es).restartLost = false :=
  (inv_bounds (inv_reachable es)).2.2.2.2.2.1

/-- With the guards the flags describe the one run: `.indexing` exactly when a pass is out, no
superseded pass is ever out, and `runsOutstanding` is the number of runs really out. -/
theorem fixed_flags_describe_run (es : List Ev) :
    let s := run fixed init es
    (s.st = .indexing ↔ s.passLive = true) ∧ s.stale = 0
      ∧ s.runs = s.passLive.toNat + s.reconcile.toNat ∧ s.fuelOut = false := by
  have h := inv_reachable es
  have hb := inv_bounds h
  simp only [inv, Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true', beq_iff_eq] at h
  obtain ⟨⟨⟨⟨⟨_, hruns⟩, hpass⟩, _⟩, _⟩, _⟩ := h
  refine ⟨?_, hb.2.1, hruns, hb.2.2.2.2.2.2⟩
  rw [hpass]
  cases (run fixed init es).st <;> simp [IndexState.isIndexing]

end Omni.RunState
