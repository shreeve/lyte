/-!
# Cutting a frame into shards

`FecGeometry` and `FecGeometryTable` in `Wire/Sources/LyteWire/Fec/FecGeometry.swift`,
and the `fec` field that carries a geometry, `FecField.swift` beside it. A frame of
`total` bytes becomes `k` data shards of equal size, the last one short, and `m` parity
shards.
-/

namespace Lyte.Geometry

/-- `maxPlaintextShardByteCount`. -/
def limit : Nat := 1112

structure Geometry where
  k : Nat
  m : Nat
  total : Nat
  deriving Repr, DecidableEq, Inhabited

namespace Geometry

/-- `shardByteCount`. -/
def size (g : Geometry) : Nat := (g.total + g.k - 1) / g.k

/-- `byteRange`: where data shard `i` starts and ends. -/
def start (g : Geometry) (i : Nat) : Nat := i * g.size
def stop (g : Geometry) (i : Nat) : Nat := min (i * g.size + g.size) g.total

/-- `wireByteCount`. -/
def wire (g : Geometry) (i : Nat) : Nat :=
  if i + 1 = g.k then g.total - (g.k - 1) * g.size else g.size

/-- What `FecGeometry.init` accepts. -/
def valid (g : Geometry) : Bool :=
  1 ≤ g.k && g.k + g.m ≤ 255 && 1 ≤ g.total && g.total ≤ g.k * limit &&
    (g.k - 1) * g.size < g.total

end Geometry

inductive Regime
  | clean
  | lossy
  deriving Repr, DecidableEq

/-- The ladder's parity for `k` data shards, before the check that they fit a block. -/
def parity : Regime → Nat → Nat
  | .clean, k =>
    if k ≤ 2 then 1 else if k ≤ 8 then 2
    else if k ≤ 32 then (k * 15 + 99) / 100 else (k * 10 + 99) / 100
  | .lossy, k =>
    if k ≤ 2 then 2 else if k ≤ 8 then (k * 50 + 99) / 100
    else if k ≤ 32 then (k * 35 + 99) / 100 else (k * 25 + 99) / 100

/-- `FecGeometryTable.geometry`; `none` where it throws. -/
def ladder (r : Regime) (budget total : Nat) : Option Geometry :=
  if total = 0 || budget = 0 || limit < budget then none
  else
    let k := (total + budget - 1) / budget
    let g : Geometry := { k, m := parity r k, total }
    if 255 < k || 255 < k + parity r k || !g.valid then none else some g

/-- `maxDataShards`. -/
def most : Regime → Nat
  | .clean => 231
  | .lossy => 204

/-! ## The split -/

theorem valid_iff {g : Geometry} : g.valid = true ↔ 1 ≤ g.k ∧ g.k + g.m ≤ 255 ∧ 1 ≤ g.total ∧
    g.total ≤ g.k * limit ∧ (g.k - 1) * g.size < g.total := by
  simp [Geometry.valid, and_assoc]

theorem size_covers {g : Geometry} (h : g.valid = true) : g.total ≤ g.k * g.size := by
  obtain ⟨k, _, _, _, _⟩ := valid_iff.1 h
  have := Nat.lt_div_mul_add (a := g.total + g.k - 1) k
  rw [Nat.mul_comm]
  change _ < g.size * g.k + g.k at this
  omega

theorem size_le {g : Geometry} (h : g.valid = true) : g.size ≤ limit := by
  obtain ⟨k, _, _, fits, _⟩ := valid_iff.1 h
  exact Nat.lt_succ_iff.1 ((Nat.div_lt_iff_lt_mul k).2 (by
    rw [Nat.succ_mul, Nat.mul_comm]; omega))

theorem stop_eq {g : Geometry} (h : g.valid = true) {i : Nat} (hi : i < g.k) :
    g.stop i = g.start i + g.wire i ∧ (i + 1 < g.k → g.stop i = g.start (i + 1)) := by
  obtain ⟨_, _, _, _, last⟩ := valid_iff.1 h
  have cover := size_covers h
  unfold Geometry.stop Geometry.start Geometry.wire
  constructor
  · split
    · next e =>
      have e : i = g.k - 1 := by omega
      subst e
      have : g.k * g.size = (g.k - 1) * g.size + g.size := by
        rw [← Nat.succ_mul]; congr 1; omega
      omega
    · have := Nat.mul_le_mul_right g.size (show i + 1 ≤ g.k - 1 by omega)
      rw [Nat.succ_mul] at this
      omega
  · intro l
    have := Nat.mul_le_mul_right g.size (show i + 1 ≤ g.k - 1 by omega)
    rw [Nat.succ_mul] at this ⊢
    omega

/-- Laid end to end, the data shards are the frame: every byte once and in order. -/
theorem split_is_the_frame {g : Geometry} (h : g.valid = true) :
    (List.range g.k).flatMap (fun i => List.range' (g.start i) (g.wire i)) =
      List.range g.total := by
  have upto : ∀ j, j < g.k →
      (List.range j).flatMap (fun i => List.range' (g.start i) (g.wire i)) =
        List.range (g.start j) := by
    intro j
    induction j with
    | zero => intro _; simp [Geometry.start]
    | succ j ih =>
      intro l
      have e := stop_eq h (show j < g.k by omega)
      rw [List.range_succ, List.flatMap_append, ih (by omega), ← e.2 l, e.1]
      simp [List.range_eq_range', ← List.range'_append_1]
  obtain ⟨k, _, _, _, last⟩ := valid_iff.1 h
  have e := (stop_eq h (show g.k - 1 < g.k by omega)).1
  have cover := size_covers h
  have full : g.stop (g.k - 1) = g.total := by
    have : g.k * g.size = (g.k - 1) * g.size + g.size := by
      rw [← Nat.succ_mul]; congr 1; omega
    unfold Geometry.stop; omega
  rw [show List.range g.k = List.range (g.k - 1) ++ [g.k - 1] by
      rw [← List.range_succ]; congr 1; omega,
    List.flatMap_append, upto _ (by omega), ← full, e]
  simp [List.range_eq_range', ← List.range'_append_1]

/-- No data shard is empty, and none is over the limit. -/
theorem shard_fits {g : Geometry} (h : g.valid = true) (i : Nat) :
    1 ≤ g.wire i ∧ g.wire i ≤ limit := by
  obtain ⟨k, _, total, _, last⟩ := valid_iff.1 h
  have cover := size_covers h
  have small := size_le h
  have : g.k * g.size = (g.k - 1) * g.size + g.size := by
    rw [← Nat.succ_mul]; congr 1; omega
  have pos : 1 ≤ g.size := by
    rcases Nat.eq_zero_or_pos g.size with e | e
    · rw [e] at cover; omega
    · exact e
  unfold Geometry.wire
  split <;> omega

/-! ## The ladder -/

theorem parity_fits (r : Regime) (k : Nat) (h : k ≤ most r) :
    1 ≤ parity r k ∧ k + parity r k ≤ 255 := by
  cases r <;> simp only [parity, most] at * <;> (repeat' split) <;> omega

/-- Every frame the ladder has room for is cut: at least one parity shard, at most 255 in
all, each within the budget. -/
theorem ladder_cuts (r : Regime) {budget total : Nat} (b : 1 ≤ budget) (b' : budget ≤ limit)
    (t : 1 ≤ total) (fits : total ≤ most r * budget) :
    ∃ g, ladder r budget total = some g ∧ g.valid = true ∧ g.total = total ∧ 1 ≤ g.m ∧
      g.size ≤ budget := by
  have hk : (total + budget - 1) / budget ≤ most r := by
    refine Nat.lt_succ_iff.1 ((Nat.div_lt_iff_lt_mul b).2 ?_)
    rw [Nat.succ_mul]; omega
  generalize hdef : (total + budget - 1) / budget = k at hk
  have pos : 1 ≤ k := by
    rw [← hdef]; exact (Nat.le_div_iff_mul_le b).2 (by omega)
  have lower : (k - 1) * budget < total := by
    have := Nat.div_mul_le_self (total + budget - 1) budget
    rw [hdef] at this
    have e : k * budget = (k - 1) * budget + budget := by
      rw [← Nat.succ_mul]; congr 1; omega
    omega
  have upper : total ≤ k * budget := by
    have := Nat.lt_div_mul_add (a := total + budget - 1) b
    rw [hdef] at this; omega
  obtain ⟨p, block⟩ := parity_fits r k hk
  let g : Geometry := { k, m := parity r k, total }
  have small : g.size ≤ budget := by
    refine Nat.lt_succ_iff.1 ((Nat.div_lt_iff_lt_mul pos).2 ?_)
    rw [Nat.succ_mul, Nat.mul_comm]
    change total + k - 1 < k * budget + k
    omega
  have ok : g.valid = true := by
    refine valid_iff.2 ⟨pos, block, t, ?_, ?_⟩
    · exact Nat.le_trans upper (Nat.mul_le_mul_left k b')
    · exact Nat.lt_of_le_of_lt (Nat.mul_le_mul_left (k - 1) small) lower
  refine ⟨g, ?_, ok, rfl, p, small⟩
  have : ¬ (255 < k ∨ 255 < k + parity r k) := by omega
  simp only [ladder, hdef]
  rw [ite_eq_right (by simp; omega), ite_eq_right]
  simp only [Bool.or_eq_true, decide_eq_true_eq, not_or, Bool.not_eq_true']
  exact ⟨⟨by omega, by omega⟩, by simpa using ok⟩

/-! ## The wire -/

/-- `FecField.encoded`, shard `i` of `g`. -/
def encode (i : Nat) (g : Geometry) : Nat :=
  i + g.k * 2 ^ 8 + g.m * 2 ^ 16 + 1 * 2 ^ 24 + g.total * 2 ^ 32

/-- `FecField.decode`, but for the scheme `none`, which carries no shard. -/
def decode (raw : Nat) : Option (Nat × Geometry) :=
  let g : Geometry :=
    { k := raw / 2 ^ 8 % 256, m := raw / 2 ^ 16 % 256, total := raw / 2 ^ 32 % 2 ^ 24 }
  if raw / 2 ^ 24 % 256 = 1 && g.valid && raw % 256 < g.k + g.m then some (raw % 256, g) else none

theorem digits {i k m t : Nat} (hi : i < 256) (hk : k < 256) (hm : m < 256)
    (ht : t < 2 ^ 24) (raw : Nat)
    (e : raw = i + k * 2 ^ 8 + m * 2 ^ 16 + 1 * 2 ^ 24 + t * 2 ^ 32) :
    raw < 2 ^ 64 ∧ raw % 256 = i ∧ raw / 2 ^ 8 % 256 = k ∧ raw / 2 ^ 16 % 256 = m ∧
      raw / 2 ^ 24 % 256 = 1 ∧ raw / 2 ^ 32 % 2 ^ 24 = t := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> omega

/-- The receiver reads back the geometry the sender cut with, from any one shard, so both
compute the same split. -/
theorem same_geometry {g : Geometry} (h : g.valid = true) {i : Nat} (hi : i < g.k + g.m) :
    encode i g < 2 ^ 64 ∧ decode (encode i g) = some (i, g) := by
  obtain ⟨k, block, t, fits, _⟩ := valid_iff.1 h
  have small : g.total < 2 ^ 24 := by
    have := Nat.mul_le_mul_right limit (show g.k ≤ 255 by omega)
    simp only [limit] at *; omega
  obtain ⟨z, a, b, c, d, e⟩ := digits (show i < 256 by omega) (show g.k < 256 by omega)
    (show g.m < 256 by omega) small (encode i g) rfl
  refine ⟨z, ?_⟩
  simp only [decode, a, b, c, d, e]
  simp [h, hi]

/-- Whatever a field says, a shard is taken only with a geometry that can be cut. -/
theorem decoded_is_valid {raw i : Nat} {g : Geometry} (h : decode raw = some (i, g)) :
    g.valid = true ∧ i < g.k + g.m := by
  simp only [decode] at h
  split at h
  · next e =>
    simp only [Bool.and_eq_true, decide_eq_true_eq] at e
    cases h; exact ⟨e.1.2, e.2⟩
  · cases h

end Lyte.Geometry
