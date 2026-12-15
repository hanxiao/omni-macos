/-
Where a content-defined cut can land (Sources/OmniKit/ContentChunker.swift: the gear table
104-115, the masks 83-85, the hash loop of `cutPoints` 153-163; line numbers when written).

DESIGN CLAIM. The content picks the boundary: the rolling hash can cut at any character.

REFUTED, as the inventory's A4 expected. The hash is `hash = (hash << 1) &+ gear[b]` on UInt64 and
a cut needs `hash & mask == 0` with a mask whose bit 0 is set. Proved here:
  `roll_bit0`, `roll_lsb`   bit 0 of the new hash is bit 0 of `gear[b]`, whatever the hash was;
  `cut_needs_even`          so a hash cut lands only on a byte whose gear value is even;
  `odd_gear_never_cuts`     and a byte whose gear value is odd never carries one, after any
                            history of bytes and under either mask;
  `mask_bit0`, `masks_odd`, `default_masks`
                            both masks have bit 0 set, for every `Params.forMaxChars`.
And from the table itself, computed as the Swift computes it (SplitMix64 from state 0):
  `even_count`              123 of the 256 gear values are even;
  `odd_bytes`               the 133 byte values that can never carry a hash cut;
  `named_leads`             0xE0, 0xE3, 0xE4, 0xE5, 0xE8, 0xEA, 0xEB, 0xEC, 0xED and 0x0A are odd,
                            0x20 is even;
  `cut_bytes`               the 94 scalar-start bytes (ASCII or a lead byte) that can carry one.
So text in Thai, Lao, Tibetan or Devanagari (lead 0xE0), kana (0xE3), Hangul (0xEA to 0xED) and
the CJK ideographs led by 0xE4, 0xE5 or 0xE8 gets a hash cut only on some other byte among them:
a space, an ASCII letter with an even value, an ideograph led by 0xE6, 0xE7 or 0xE9. A newline
never carries one. A run with no such byte is cut at `maxChars` (then `snapToLine`), not by content.

HOW THE MODEL MAPS TO THE SWIFT. `roll` is the hash line on `BitVec 64`, which is UInt64's
arithmetic (`<<` drops the top bit, `&+` wraps). The table is on `Nat` with every wrapping
operation reduced mod 2^64, so that the kernel can evaluate it; `gear_matches_splitmix` checks its
first values against SplitMix64's published outputs for seed 0, and the same table computed by
the Swift code gave the same 123, the same list and the same sum of entries (`gear_sum`).

ABSTRACTIONS.
  - Only the hash test of the loop is modelled: the floor (`minChars`), the hard end, `snapToLine`
    and `alignToScalar` move or replace cuts and are not here. `snapToLine` can move a cut forward
    to just past a newline, so a chunk can still END at one; the hash cut it started from was on
    an even byte.
  - `maskBits` is `Nat.log2 targetChars`, which is `64 - leadingZeroBitCount - 1` for a non-zero
    UInt64.
-/
namespace Omni.Gear

/-! ### Bit 0 of the rolling hash -/

/-- `hash = (hash << 1) &+ gear[Int(bytes[i])]` -/
def roll (hash g : BitVec 64) : BitVec 64 := (hash <<< 1) + g

/-- Bit 0 of the new hash is bit 0 of the gear value. -/
theorem roll_bit0 (hash g : BitVec 64) : (roll hash g).toNat % 2 = g.toNat % 2 := by
  simp only [roll, BitVec.toNat_add, BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, Nat.reducePow]
  omega

theorem roll_lsb (hash g : BitVec 64) : (roll hash g).getLsbD 0 = g.getLsbD 0 := by
  simp only [BitVec.getLsbD, Nat.testBit_zero, roll_bit0]

/-- `if hash & mask == 0`: with bit 0 of the mask set, the gear value of the byte is even. -/
theorem cut_needs_even (hash g mask : BitVec 64) (hm : mask.toNat % 2 = 1)
    (hc : roll hash g &&& mask = 0#64) : g.toNat % 2 = 0 := by
  have h0 : (roll hash g &&& mask).toNat.testBit 0 = false := by rw [hc]; rfl
  rw [BitVec.toNat_and, Nat.testBit_and, Nat.testBit_zero, Nat.testBit_zero, roll_bit0] at h0
  simp [hm] at h0
  omega

/-! ### The masks -/

/-- `(1 << b) - 1` has bit 0 set for every shift from 1 to 63. -/
theorem mask_bit0 : ∀ b, b < 64 → 1 ≤ b → ((1#64 <<< b) - 1#64).toNat % 2 = 1 := by decide

/-- `Params.maskBits` -/
def maskBits (targetChars : Nat) : Nat := Nat.log2 targetChars
/-- `Params.maskStrict`: `(1 << (maskBits + UInt64(normalization))) - 1` -/
def maskStrict (targetChars normalization : Nat) : BitVec 64 :=
  (1#64 <<< (maskBits targetChars + normalization)) - 1#64
/-- `Params.maskLax`: `(1 << (maskBits - UInt64(normalization))) - 1` -/
def maskLax (targetChars normalization : Nat) : BitVec 64 :=
  (1#64 <<< (maskBits targetChars - normalization)) - 1#64

/-- `Params.forMaxChars`: the target is at least 200 and the normalization is 2, so both masks
have bit 0 set (the strict one as long as its shift stays under 64). -/
theorem masks_odd (t : Nat) (ht : 200 ≤ t) (hbits : maskBits t + 2 < 64) :
    (maskStrict t 2).toNat % 2 = 1 ∧ (maskLax t 2).toNat % 2 = 1 := by
  have h7 : 7 ≤ Nat.log2 t := (Nat.le_log2 (by omega)).mpr (by omega)
  unfold maskBits at hbits
  exact ⟨mask_bit0 _ hbits (by omega), mask_bit0 _ (by unfold maskBits; omega) (by unfold maskBits; omega)⟩

/-- `Params.default` (`forMaxChars(1800)`): twelve bits before the target, eight after. -/
theorem default_masks : maskStrict 1800 2 = 0xFFF#64 ∧ maskLax 1800 2 = 0xFF#64 := by decide

/-! ### The gear table -/

def M : Nat := 2 ^ 64

/-- `z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB;
z ^ (z >> 31)` -/
def mix (state : Nat) : Nat :=
  let z := ((state ^^^ (state >>> 30)) * 0xBF58476D1CE4E5B9) % M
  let z := ((z ^^^ (z >>> 27)) * 0x94D049BB133111EB) % M
  z ^^^ (z >>> 31)

/-- `ContentChunker.gear`: `state &+= 0x9E3779B97F4A7C15; table[i] = mix(state)`, 256 times from
state 0. -/
def gearTable : List Nat :=
  ((List.range 256).foldl (fun (acc : Nat × List Nat) _ =>
      let state := (acc.1 + 0x9E3779B97F4A7C15) % M
      (state, mix state :: acc.2)) (0, [])).2.reverse

/-- `gear[b]` -/
def gear (b : Nat) : Nat := gearTable.getD b 0

/-- `b & 0xC0 != 0x80` -/
def isScalarStart (b : Nat) : Bool := (b &&& 0xC0) != 0x80

/-- The table is SplitMix64's sequence for seed 0 (its first three published outputs), 256 long. -/
theorem gear_matches_splitmix :
    gearTable.take 3 = [0xE220A8397B1DCDAF, 0x6E789E6AA1B965F4, 0x06C45D188009454F]
      ∧ gearTable.length = 256 := by
  decide +kernel

/-- The wrapping sum of the entries, the same number the Swift table gives. -/
theorem gear_sum : gearTable.foldl (fun a b => (a + b) % M) 0 = 413322133703661077 := by
  decide +kernel

/-- 123 of the 256 gear values are even. -/
theorem even_count : (gearTable.filter (· % 2 = 0)).length = 123 := by decide +kernel

/-- The byte values whose gear value is odd: none of these can carry a hash cut. -/
theorem odd_bytes :
    (List.range 256).filter (fun b => gear b % 2 = 1)
      = [0, 2, 4, 6, 8, 10, 12, 13, 14, 15, 16, 20, 21, 24, 25, 30, 31, 33, 34, 35, 36, 37, 38, 39, 43, 45,
         46, 47, 48, 50, 52, 53, 55, 56, 59, 60, 62, 63, 65, 67, 71, 74, 75, 77, 78, 83, 84, 85, 88, 90, 91,
         92, 93, 94, 96, 97, 104, 107, 109, 111, 112, 115, 117, 119, 122, 125, 127, 128, 130, 132, 136, 137,
         139, 142, 143, 144, 147, 150, 151, 152, 154, 155, 156, 157, 159, 160, 161, 163, 165, 166, 167, 169,
         171, 173, 174, 175, 177, 178, 186, 188, 189, 191, 194, 198, 200, 201, 204, 205, 206, 207, 208, 210,
         211, 215, 217, 220, 222, 224, 227, 228, 229, 232, 234, 235, 236, 237, 238, 239, 241, 242, 246, 250,
         251] := by
  decide +kernel

/-- The lead bytes the inventory named, and the two ASCII breaks: all odd but the space. -/
theorem named_leads :
    [0xE0, 0xE3, 0xE4, 0xE5, 0xE8, 0xEA, 0xEB, 0xEC, 0xED, 0x0A, 0x20].map (fun b => gear b % 2)
      = [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0] := by
  decide +kernel

/-- The bytes a hash cut can land on: a scalar's first byte with an even gear value. 94 of the
192 scalar-start byte values; 61 of them ASCII. -/
theorem cut_bytes :
    (List.range 256).filter (fun b => gear b % 2 = 0 && isScalarStart b)
      = [1, 3, 5, 7, 9, 11, 17, 18, 19, 22, 23, 26, 27, 28, 29, 32, 40, 41, 42, 44, 49, 51, 54, 57, 58, 61,
         64, 66, 68, 69, 70, 72, 73, 76, 79, 80, 81, 82, 86, 87, 89, 95, 98, 99, 100, 101, 102, 103, 105,
         106, 108, 110, 113, 114, 116, 118, 120, 121, 123, 124, 126, 192, 193, 195, 196, 197, 199, 202, 203,
         209, 212, 213, 214, 216, 218, 219, 221, 223, 225, 226, 230, 231, 233, 240, 243, 244, 245, 247, 248,
         249, 252, 253, 254, 255] := by
  decide +kernel

/-- A byte whose gear value is odd never carries a hash cut: whatever the bytes before it made of
the hash, and under any mask with bit 0 set. -/
theorem odd_gear_never_cuts (b : Nat) (hodd : gear b % 2 = 1) (hash mask : BitVec 64)
    (hm : mask.toNat % 2 = 1) : roll hash (BitVec.ofNat 64 (gear b)) &&& mask ≠ 0#64 := by
  intro hc
  have h := cut_needs_even hash _ mask hm hc
  simp only [BitVec.toNat_ofNat, Nat.reducePow] at h
  omega

/-- Under the shipped parameters, before the target and after it, no cut by the hash lands on a
newline, or on a character led by 0xE0, 0xE3, 0xE4, 0xE5, 0xE8, 0xEA, 0xEB, 0xEC or 0xED. -/
theorem default_never_cuts_on (b : Nat) (hb : b ∈ [0x0A, 0xE0, 0xE3, 0xE4, 0xE5, 0xE8, 0xEA, 0xEB, 0xEC, 0xED])
    (hash : BitVec 64) :
    roll hash (BitVec.ofNat 64 (gear b)) &&& maskStrict 1800 2 ≠ 0#64
      ∧ roll hash (BitVec.ofNat 64 (gear b)) &&& maskLax 1800 2 ≠ 0#64 := by
  have hodd : gear b % 2 = 1 := by
    have hall : ([0x0A, 0xE0, 0xE3, 0xE4, 0xE5, 0xE8, 0xEA, 0xEB, 0xEC, 0xED].all fun b => gear b % 2 == 1) = true := by
      decide +kernel
    have := List.all_eq_true.mp hall b hb
    simpa using this
  have hm := masks_odd 1800 (by omega) (by decide)
  exact ⟨odd_gear_never_cuts b hodd hash _ hm.1, odd_gear_never_cuts b hodd hash _ hm.2⟩

end Omni.Gear
