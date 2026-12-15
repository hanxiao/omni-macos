/-
Pages of a served search and the `more` flag (App/Serving/MCPAdapter.swift: `poolDepth` 141-143,
the page 448 and 461, `deeper` 469, the text line's guard 159, the structured `"more"` 650;
REST twin App/Serving/SchemaAdapters.swift 417-452, schema 481-482; line numbers when written).

INVARIANT. For a fixed query, filter and `top_k = k` over an unchanged index: the page at offset n
is `ranking[n ..< n + k]`; the pages at n and n + k are adjacent and disjoint; and `more == true`
names a next offset the tool accepts.

REFUTED (the structured answer, both surfaces, before 2026-12-14):
  `ce7`                         top_k 50, offset 100, a pool 150 deep: `more` is true and the next
                                offset, 150, is past `maxOffset` 140, which the schema check refuses.
  `more_names_refused_offset`   the same for EVERY accepted request whose page ends past the largest
                                offset, when the pool is full: so the last accepted page of a long
                                ranking always says `more: true`. Instances `tool_more_refused`
                                (the MCP tool), `rest_more_refused` and `rest_ce` (/v1/search:
                                top_k 200, offset 200, next offset 400, maximum 200).
PROVED:
  `moreGuarded_accepted`        with the extra conjunct (`MCPAdapter.more`, both surfaces now), `offset + shown <= maxOffset`, a true `more`
                                implies the next offset is accepted.
  `first_disjunct_small`, `guard_on_deeper_suffices`
                                the first disjunct (`offset + shown < pool.count`) can only be true
                                below `summaryPool`, so the conjunct is needed on the `deeper`
                                disjunct alone, which is where the text line already has it.
  `page_eq`, `page_of_prefix`, `pages_adjacent`, `pages_disjoint`, `page_append`
                                the page is `ranking[n ..< n + k]` whenever its pool is a prefix of
                                the ranking that reaches the page's end; two such pages at n and
                                n + k are adjacent, and disjoint when the ranking repeats nothing.
  `poolDepth_reaches`           `poolDepth` reaches the page's end for every request the tool's
                                schema accepts (and for /v1/search's, `rest_poolDepth_reaches`).

NOT PROVED HERE, and assumed by the page theorems: that the pool of a deeper search is a prefix of
the same ranking as a shallower one. That is a property of the store's top-k and of the grouping,
outside this file. Also assumed: the grouped pool is no longer than its limit (`pool.count <=
poolSize`).

The model is the arithmetic and the slice, line for line. A pool is a list; `hits.count`, `asked`
and `pool.count` are numbers.
-/
namespace Omni.Paging

/-- `MCPAdapter.summaryPool` -/
def summaryPool : Nat := 30
/-- `MCPAdapter.maxOffset`: the search tool's schema maximum for `offset`. -/
def maxOffset : Nat := 140
/-- The search tool's schema maximum for `top_k`. -/
def maxTopK : Nat := 50
/-- The `cap:` the tool passes to `poolDepth`. -/
def toolCap : Nat := 190
/-- /v1/search: `cap: 400`, and its schema's maxima for `top_k` and `offset`. -/
def restCap : Nat := 400
def restMaxTopK : Nat := 200
def restMaxOffset : Nat := 200

/-- `MCPAdapter.poolDepth(topK:offset:byDate:cap:)` -/
def poolDepth (topK offset : Nat) (byDate : Bool) (cap : Nat) : Nat :=
  if byDate then max topK summaryPool else min (max (topK + offset) summaryPool) cap

/-- `offset < pool.count ? Array(pool[offset ..< min(pool.count, offset + k)]) : []` -/
def page {α : Type} (pool : List α) (offset k : Nat) : List α :=
  if offset < pool.length then (pool.take (min pool.length (offset + k))).drop offset else []

/-- `!byDate && (pool.count >= poolSize || hits.count >= asked)` -/
def deeper (byDate : Bool) (poolCount poolSize hits asked : Nat) : Bool :=
  !byDate && (decide (poolCount ≥ poolSize) || decide (hits ≥ asked))

/-- The structured answer's `"more"`: `offset + groups.count < pool.count || deeper && !groups.isEmpty`. -/
def more (offset shown poolCount : Nat) (deeper : Bool) : Bool :=
  decide (offset + shown < poolCount) || (deeper && decide (shown ≠ 0))

/-- The schema check on the next request (`invalidArgument`): `offset` at most the maximum. -/
def accepted (maxOff offset : Nat) : Bool := decide (offset ≤ maxOff)

/-! ### The page is a slice -/

theorem page_eq {α : Type} (pool : List α) (offset k : Nat) :
    page pool offset k = (pool.drop offset).take k := by
  unfold page
  split
  · rw [List.drop_take]
    by_cases h : pool.length ≤ offset + k
    · rw [Nat.min_eq_left h, List.take_of_length_le (by simp), List.take_of_length_le (by simp; omega)]
    · rw [Nat.min_eq_right (by omega)]
      congr 1
      omega
  · rw [List.drop_of_length_le (by omega)]
    simp

theorem page_length {α : Type} (pool : List α) (offset k : Nat) :
    (page pool offset k).length = min k (pool.length - offset) := by
  rw [page_eq]; simp

/-- A pool that is the ranking's first `d` and reaches the page's end gives `ranking[n ..< n + k]`,
whatever `d` is. -/
theorem page_of_prefix {α : Type} (ranking : List α) (d n k : Nat) (h : n + k ≤ d) :
    page (ranking.take d) n k = (ranking.drop n).take k := by
  rw [page_eq, List.drop_take, List.take_take]
  congr 1
  omega

/-- ADJACENT. The pages at n and n + k, each cut from its own pool, are together
`ranking[n ..< n + 2k]`: nothing skipped between them. -/
theorem pages_adjacent {α : Type} (ranking : List α) (d₁ d₂ n k : Nat) (h₁ : n + k ≤ d₁) (h₂ : n + k + k ≤ d₂) :
    page (ranking.take d₁) n k ++ page (ranking.take d₂) (n + k) k = (ranking.drop n).take (k + k) := by
  rw [page_of_prefix _ _ _ _ h₁, page_of_prefix _ _ _ _ h₂, List.take_add, List.drop_drop]

/-- DISJOINT. In a ranking that names nothing twice, no result is on both pages. -/
theorem pages_disjoint {α : Type} (ranking : List α) (hnd : ranking.Nodup) (d₁ d₂ n k : Nat)
    (h₁ : n + k ≤ d₁) (h₂ : n + k + k ≤ d₂) :
    ∀ x ∈ page (ranking.take d₁) n k, x ∉ page (ranking.take d₂) (n + k) k := by
  have hsub : ((ranking.drop n).take (k + k)).Pairwise (· ≠ ·) :=
    List.Pairwise.sublist ((List.take_sublist _ _).trans (List.drop_sublist _ _)) hnd
  rw [← pages_adjacent ranking d₁ d₂ n k h₁ h₂] at hsub
  intro x hx hx'
  exact (List.pairwise_append.mp hsub).2.2 x hx x hx' rfl

/-- One pool, as under `sort: date` whose depth does not move with the offset. -/
theorem page_append {α : Type} (pool : List α) (n k : Nat) :
    page pool n k ++ page pool (n + k) k = page pool n (k + k) := by
  rw [page_eq, page_eq, page_eq, List.take_add, List.drop_drop]

/-- For every request the tool accepts, by relevance, the pool reaches the page's end. -/
theorem poolDepth_reaches (k o : Nat) (hk : k ≤ maxTopK) (ho : o ≤ maxOffset) :
    o + k ≤ poolDepth k o false toolCap := by
  simp only [poolDepth, maxTopK, maxOffset, toolCap, summaryPool, Bool.false_eq_true, ite_false] at *
  omega

theorem rest_poolDepth_reaches (k o : Nat) (hk : k ≤ restMaxTopK) (ho : o ≤ restMaxOffset) :
    o + k ≤ poolDepth k o false restCap := by
  simp only [poolDepth, restMaxTopK, restMaxOffset, restCap, summaryPool, Bool.false_eq_true, ite_false] at *
  omega

/-! ### `more`, refuted -/

/-- CE-7 from the real constants: an accepted request (top_k 50, offset 100), a ranking 150 deep
or more cut at the pool's depth of 150. The page is results 101 to 150, `more` is true, and the
offset it points at, 150, is refused. -/
theorem ce7 :
    let k := 50
    let offset := 100
    let poolSize := poolDepth k offset false toolCap
    let pool := (List.range 200).take poolSize
    let shown := (page pool offset k).length
    k ≤ maxTopK ∧ accepted maxOffset offset = true
      ∧ poolSize = 150 ∧ pool.length = 150 ∧ shown = 50
      ∧ more offset shown pool.length (deeper false pool.length poolSize pool.length poolSize) = true
      ∧ accepted maxOffset (offset + shown) = false := by
  decide +kernel

/-- Not one request but all of them: any request whose page ends past the largest offset, on a
pool as deep as `poolDepth` asked for, answers `more: true` and names an offset that is refused. -/
theorem more_names_refused_offset (cap maxOff k o poolCount hits asked : Nat)
    (hcap : o + k ≤ cap) (hpool : summaryPool ≤ o + k) (hpast : maxOff < o + k) (ho : o ≤ maxOff)
    (hfull : poolCount = poolDepth k o false cap) :
    more o (min k (poolCount - o)) poolCount (deeper false poolCount (poolDepth k o false cap) hits asked) = true
      ∧ accepted maxOff (o + min k (poolCount - o)) = false := by
  have hd : poolDepth k o false cap = k + o := by
    simp only [poolDepth, summaryPool, Bool.false_eq_true, ite_false] at *
    omega
  rw [hd] at hfull
  subst hfull
  rw [hd]
  have hs : min k (k + o - o) = k := by omega
  rw [hs]
  constructor
  · simp only [more, deeper, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, Bool.not_false,
      Bool.true_and]
    right
    exact ⟨Or.inl (Nat.le_refl _), by omega⟩
  · simp only [accepted, decide_eq_false_iff_not]
    omega

/-- The MCP tool: top_k up to 50, offset up to 140, cap 190. -/
theorem tool_more_refused (k o hits asked : Nat) (hk : k ≤ maxTopK) (ho : o ≤ maxOffset)
    (hpast : maxOffset < o + k) :
    let pc := poolDepth k o false toolCap
    more o (min k (pc - o)) pc (deeper false pc pc hits asked) = true
      ∧ accepted maxOffset (o + min k (pc - o)) = false :=
  more_names_refused_offset toolCap maxOffset k o _ hits asked
    (by simp only [maxTopK, maxOffset, toolCap] at *; omega)
    (by simp only [maxOffset, summaryPool] at *; omega) hpast ho rfl

/-- /v1/search: top_k up to 200, offset up to 200, cap 400. -/
theorem rest_more_refused (k o hits asked : Nat) (hk : k ≤ restMaxTopK) (ho : o ≤ restMaxOffset)
    (hpast : restMaxOffset < o + k) :
    let pc := poolDepth k o false restCap
    more o (min k (pc - o)) pc (deeper false pc pc hits asked) = true
      ∧ accepted restMaxOffset (o + min k (pc - o)) = false :=
  more_names_refused_offset restCap restMaxOffset k o _ hits asked
    (by simp only [restMaxTopK, restMaxOffset, restCap] at *; omega)
    (by simp only [restMaxOffset, summaryPool] at *; omega) hpast ho rfl

/-- /v1/search with its own largest request: top_k 200, offset 200, next offset 400. -/
theorem rest_ce :
    let pc := poolDepth 200 200 false restCap
    pc = 400 ∧ accepted restMaxOffset 200 = true
      ∧ more 200 (min 200 (pc - 200)) pc (deeper false pc pc 0 1) = true
      ∧ accepted restMaxOffset (200 + min 200 (pc - 200)) = false := by
  decide

/-! ### `more`, guarded -/

/-- The structured `"more"` with the conjunct the text line has: `... && offset + groups.count <= maxOffset`. -/
def moreGuarded (maxOff offset shown poolCount : Nat) (deeper : Bool) : Bool :=
  more offset shown poolCount deeper && decide (offset + shown ≤ maxOff)

/-- With the conjunct, `more == true` names an offset the tool accepts. -/
theorem moreGuarded_accepted (maxOff offset shown poolCount : Nat) (d : Bool)
    (h : moreGuarded maxOff offset shown poolCount d = true) : accepted maxOff (offset + shown) = true := by
  simp only [moreGuarded, Bool.and_eq_true] at h
  exact h.2

/-- The first disjunct is true only under `summaryPool`: a page that ends inside its pool ends
before result 30, on either sort order and for any cap. -/
theorem first_disjunct_small (k o poolCount cap : Nat) (byDate : Bool)
    (hpool : poolCount ≤ poolDepth k o byDate cap)
    (h : o + min k (poolCount - o) < poolCount) : o + min k (poolCount - o) < summaryPool := by
  cases byDate <;> simp only [poolDepth, summaryPool, Bool.false_eq_true, ite_false, ite_true] at * <;> omega

/-- So the conjunct is needed on the `deeper` disjunct alone, as on the text line (line 159):
`offset + shown < pool.count || deeper && shown > 0 && offset + shown <= maxOffset`. -/
theorem guard_on_deeper_suffices (maxOff k o poolCount cap : Nat) (byDate d : Bool)
    (hmax : summaryPool ≤ maxOff + 1) (hpool : poolCount ≤ poolDepth k o byDate cap)
    (h : (decide (o + min k (poolCount - o) < poolCount)
          || (d && decide (min k (poolCount - o) ≠ 0) && decide (o + min k (poolCount - o) ≤ maxOff))) = true) :
    accepted maxOff (o + min k (poolCount - o)) = true := by
  simp only [Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq] at h
  simp only [accepted, decide_eq_true_eq]
  rcases h with h | h
  · have := first_disjunct_small k o poolCount cap byDate hpool h
    omega
  · exact h.2

end Omni.Paging
