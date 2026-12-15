/-
A call over a link and its continuation (Sources/OmniLink/LinkChannel.swift, `call`, `dispatch`,
`shutdown`; lines 94-123, 172-213 when this was written).

INVARIANT. Each call's continuation is resumed exactly once, by the first of: a reply or error
frame, the timeout, the caller's cancel, the channel's close. A second resume traps
(CheckedContinuation), a missing one hangs the caller for good.

Proved here, for every list of events on the channel's serial queue:
  `resumed_at_most_once`  no continuation is resumed twice;
  `resumed_iff`           a continuation has been resumed exactly when its call registered and is
                          no longer in `pending`;
  `after_shutdown`        once the channel is closed, every call that registered, before the close
                          or after it, has been resumed exactly once;
  `closed_stays`, `shutdown_closes`, `timeout_settles`, `fresh_id`.
Nothing is refuted: the Swift holds as the inventory expected.

HOW THE MODEL MAPS TO THE SWIFT. Every block the Swift puts on `queue` is one `Ev`. `pending` is the
set of ids with a continuation waiting, `resumes i` counts the calls of `resume` on the
continuation of call `i`, `registered i` says the registration block of call `i` ran (line 103),
`early i` is that call's `CancelledEarly.value`.

ABSTRACTIONS.
  - The timeout block may run at any time and more than once (Swift: once, `timeout` seconds after
    the registration, and only for a call that was put in `pending`). The cancel block likewise
    (Swift: at most once a call). Both only add behaviours.
  - A reply or error frame may name any id at any time: the peer is not trusted.
  - `shutdown` is one event whatever called it (a failed connection, a send error, a bad frame,
    `close()`).
  - The serving side (`serving`, incoming requests) and the bytes on the wire are not modelled.
  - Time is not modelled: "resumed within `timeout`" is here only `timeout_settles`, that the
    timeout block leaves the call out of `pending`.
-/
namespace Omni.LinkChannel

structure S where
  nextID : Nat
  closed : Bool
  pending : Nat → Bool
  registered : Nat → Bool
  early : Nat → Bool
  resumes : Nat → Nat

def init : S := ⟨0, false, fun _ => false, fun _ => false, fun _ => false, fun _ => 0⟩

def set {α : Type} (f : Nat → α) (i : Nat) (v : α) : Nat → α := fun j => if j = i then v else f j

/-- `c.resume(...)` on the continuation of call `id`. -/
def resume (s : S) (id : Nat) : S := { s with resumes := set s.resumes id (s.resumes id + 1) }

/-- `guard let c = pending.removeValue(forKey: id) else { return }; c.resume(...)`: lines 109-111,
118-120, 192, 194. -/
def settle (s : S) (id : Nat) : S :=
  if s.pending id = true then resume { s with pending := set s.pending id false } id else s

inductive Ev where
  /-- `queue.sync { defer { nextID += 1 }; return nextID }` (line 99). -/
  | newCall
  /-- The block of line 103, for the call that was given `id`. It runs once a call. -/
  | register (id : Nat)
  /-- The block of line 108. -/
  | timeout (id : Nat)
  /-- The `onCancel` block of line 116. -/
  | cancel (id : Nat)
  /-- A frame "r" or "e" naming `id` (lines 191-194). -/
  | frame (id : Nat)
  /-- `shutdown` (lines 202-213). -/
  | shutdown

def step (s : S) : Ev → S
  | .newCall => { s with nextID := s.nextID + 1 }
  | .register id =>
    if id < s.nextID ∧ s.registered id = false then
      let s := { s with registered := set s.registered id true }
      if s.early id = true then resume s id              -- the cancel got here first
      else if s.closed = true then resume s id           -- guard !closed
      else { s with pending := set s.pending id true }   -- pending[id] = cont
    else s
  | .timeout id => settle s id
  | .cancel id => settle { s with early := set s.early id true } id
  | .frame id => settle s id
  | .shutdown =>
    if s.closed = true then s
    else { s with closed := true, pending := fun _ => false,
                  resumes := fun j => if s.pending j = true then s.resumes j + 1 else s.resumes j }

def run (s : S) (es : List Ev) : S := es.foldl step s

/-- Each id is unregistered and never resumed, or waiting in `pending` and never resumed, or out
of `pending` and resumed once; a closed channel has nobody waiting; only issued ids register. -/
def Inv (s : S) : Prop :=
  (∀ i, s.pending i = true → s.registered i = true ∧ s.resumes i = 0)
  ∧ (∀ i, s.registered i = true → s.pending i = false → s.resumes i = 1)
  ∧ (∀ i, s.registered i = false → s.resumes i = 0)
  ∧ (s.closed = true → ∀ i, s.pending i = false)
  ∧ (∀ i, s.registered i = true → i < s.nextID)

theorem inv_init : Inv init := by simp [Inv, init]

theorem settle_inv {s : S} (h : Inv s) (id : Nat) : Inv (settle s id) := by
  obtain ⟨hp, hd, hn, hs, hi⟩ := h
  unfold settle
  split
  · rename_i hid
    obtain ⟨hreg, h0⟩ := hp id hid
    refine ⟨?_, ?_, ?_, ?_, ?_⟩
    · intro i
      have := hp i
      by_cases e : i = id <;> simp_all [resume, set]
    · intro i
      have := hd i
      by_cases e : i = id <;> simp_all [resume, set]
    · intro i
      have := hn i
      by_cases e : i = id <;> simp_all [resume, set]
    · intro hc i
      have := hs hc i
      by_cases e : i = id <;> simp_all [resume, set]
    · intro i
      have := hi i
      simp_all [resume]
  · exact ⟨hp, hd, hn, hs, hi⟩

theorem inv_step (s : S) (e : Ev) (h : Inv s) : Inv (step s e) := by
  cases e with
  | newCall =>
    obtain ⟨hp, hd, hn, hs, hi⟩ := h
    exact ⟨hp, hd, hn, hs, fun i hr => Nat.lt_succ_of_lt (hi i hr)⟩
  | timeout id => exact settle_inv h id
  | frame id => exact settle_inv h id
  | cancel id => exact settle_inv (s := { s with early := set s.early id true }) h id
  | shutdown =>
    obtain ⟨hp, hd, hn, hs, hi⟩ := h
    simp only [step]
    split
    · exact ⟨hp, hd, hn, hs, hi⟩
    · refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · intro i hpi; simp at hpi
      · intro i hreg _
        have := hp i
        have := hd i
        cases hpi : s.pending i <;> simp_all
      · intro i hreg
        have := hp i
        have := hn i
        cases hpi : s.pending i <;> simp_all
      · intro _ i; rfl
      · exact hi
  | register id =>
    obtain ⟨hp, hd, hn, hs, hi⟩ := h
    simp only [step]
    split
    · rename_i hc
      obtain ⟨hlt, hnr⟩ := hc
      have hnp : s.pending id = false := by
        cases hpi : s.pending id
        · rfl
        · have := (hp id hpi).1; simp_all
      have h0 := hn id hnr
      split
      · refine ⟨?_, ?_, ?_, ?_, ?_⟩
        · intro i
          have := hp i
          by_cases e : i = id <;> simp_all [resume, set]
        · intro i
          have := hd i
          by_cases e : i = id <;> simp_all [resume, set]
        · intro i
          have := hn i
          by_cases e : i = id <;> simp_all [resume, set]
        · intro hc i
          have := hs hc i
          simp_all [resume]
        · intro i
          have := hi i
          by_cases e : i = id <;> simp_all [resume, set]
      · split
        · refine ⟨?_, ?_, ?_, ?_, ?_⟩
          · intro i
            have := hp i
            by_cases e : i = id <;> simp_all [resume, set]
          · intro i
            have := hd i
            by_cases e : i = id <;> simp_all [resume, set]
          · intro i
            have := hn i
            by_cases e : i = id <;> simp_all [resume, set]
          · intro hc i
            have := hs hc i
            simp_all [resume]
          · intro i
            have := hi i
            by_cases e : i = id <;> simp_all [resume, set]
        · rename_i hopen
          refine ⟨?_, ?_, ?_, ?_, ?_⟩
          · intro i
            have := hp i
            by_cases e : i = id <;> simp_all [set]
          · intro i
            have := hd i
            by_cases e : i = id <;> simp_all [set]
          · intro i
            have := hn i
            by_cases e : i = id <;> simp_all [set]
          · intro hc; simp_all
          · intro i
            have := hi i
            by_cases e : i = id <;> simp_all [set]
    · exact ⟨hp, hd, hn, hs, hi⟩

theorem inv_run (s : S) (h : Inv s) (es : List Ev) : Inv (run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (step s e) (inv_step s e h)

theorem inv_reachable (es : List Ev) : Inv (run init es) := inv_run init inv_init es

/-- No continuation is resumed twice, whatever the order of reply, error, timeout, cancel and
close, and whatever ids the peer's frames name. -/
theorem resumed_at_most_once (es : List Ev) (i : Nat) : (run init es).resumes i ≤ 1 := by
  obtain ⟨hp, hd, hn, _, _⟩ := inv_reachable es
  cases hr : (run init es).registered i
  · rw [hn i hr]; exact Nat.zero_le 1
  · cases hpi : (run init es).pending i
    · rw [hd i hr hpi]; exact Nat.le_refl 1
    · rw [(hp i hpi).2]; exact Nat.zero_le 1

/-- Resumed exactly when the call registered and is no longer waiting. -/
theorem resumed_iff (es : List Ev) (i : Nat) :
    (run init es).resumes i = 1 ↔ ((run init es).registered i = true ∧ (run init es).pending i = false) := by
  obtain ⟨hp, hd, hn, _, _⟩ := inv_reachable es
  constructor
  · intro h1
    cases hr : (run init es).registered i
    · rw [hn i hr] at h1; cases h1
    · cases hpi : (run init es).pending i
      · exact ⟨rfl, rfl⟩
      · rw [(hp i hpi).2] at h1; cases h1
  · intro ⟨hr, hpi⟩; exact hd i hr hpi

/-- Once the channel is closed, every call that registered has been resumed exactly once: those
waiting at the close by `shutdown`, those that register later in their own registration. -/
theorem after_shutdown (es : List Ev) (i : Nat) (hc : (run init es).closed = true)
    (hr : (run init es).registered i = true) : (run init es).resumes i = 1 := by
  obtain ⟨_, hd, _, hs, _⟩ := inv_reachable es
  exact hd i hr (hs hc i)

theorem shutdown_closes (s : S) : (step s .shutdown).closed = true := by
  simp only [step]; split <;> simp_all

/-- Nothing reopens a closed channel. -/
theorem closed_stays (s : S) (e : Ev) (h : s.closed = true) : (step s e).closed = true := by
  cases e <;> simp only [step, settle, resume] <;> (repeat' split) <;> simp_all

/-- The timeout block leaves its call out of `pending`. -/
theorem timeout_settles (s : S) (id : Nat) : (step s (.timeout id)).pending id = false := by
  simp only [step, settle]
  split
  · simp [resume, set]
  · simp_all

/-- The id the next call is given belongs to no call: nothing waits under it and nothing
registered under it, so `pending[id] = cont` never overwrites a waiting continuation. -/
theorem fresh_id (es : List Ev) :
    (run init es).pending (run init es).nextID = false ∧ (run init es).registered (run init es).nextID = false := by
  obtain ⟨hp, _, _, _, hi⟩ := inv_reachable es
  have hreg : (run init es).registered (run init es).nextID = false := by
    cases hr : (run init es).registered (run init es).nextID
    · rfl
    · exact absurd (hi _ hr) (Nat.lt_irrefl _)
  refine ⟨?_, hreg⟩
  cases hpi : (run init es).pending (run init es).nextID
  · rfl
  · have := (hp _ hpi).1; simp_all

end Omni.LinkChannel
