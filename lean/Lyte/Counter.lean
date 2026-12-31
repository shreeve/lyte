/-!
# The extended counter and the replay window

`ExtendedCounterTracker` in `Wire/Sources/LyteWire/Crypto/Noise/NoiseTransport.swift`,
one definition per Swift method. A datagram carries only the low 16 bits of its
counter; each end rebuilds the rest from the newest counter it has seen.

Counters are natural numbers here and `UInt64` in Swift, so every result assumes a
channel seals fewer than 2^64 datagrams.
-/

namespace Lyte

/-- `highest` is the newest counter accepted. Bit `i` of `window` says that
`highest - i` was accepted. `failures` counts refusals since the last accept. -/
structure Tracker where
  highest : Option Nat := none
  window : BitVec 64 := 0
  failures : Nat := 0
  deriving Repr, DecidableEq

namespace Tracker

/-- `ChannelSeq.distance(to:)`: how far `seq` is ahead of the low 16 bits of `h`,
as a signed 16-bit number. -/
def distance (h seq : Nat) : Int :=
  let ahead := (seq + 65536 - h % 65536) % 65536
  if ahead < 32768 then (ahead : Int) else (ahead : Int) - 65536

/-- `extendedCounter(for:)`. -/
def extend (t : Tracker) (seq : Nat) : Option Nat :=
  match t.highest with
  | none => some seq
  | some h =>
    let d := distance h seq
    if 0 ≤ d then some (h + d.toNat)
    else if (-d).toNat ≤ h then some (h - (-d).toNat)
    else none

inductive Verdict
  | fresh | insideWindow | replayed | stale
  deriving Repr, DecidableEq

/-- `verdict(for:)`. -/
def verdict (t : Tracker) (c : Nat) : Verdict :=
  match t.highest with
  | none => .fresh
  | some h =>
    if h < c then .fresh
    else if 64 ≤ h - c then .stale
    else if t.window.getLsbD (h - c) then .replayed
    else .insideWindow

/-- `accept(_:)`. -/
def accept (t : Tracker) (c : Nat) : Tracker :=
  match t.highest with
  | none => { highest := some c, window := 1#64, failures := 0 }
  | some h =>
    if h < c then
      let slid := if 64 ≤ c - h then 0#64 else t.window <<< (c - h)
      { highest := some c, window := slid ||| 1#64, failures := 0 }
    else { t with window := t.window ||| (1#64 <<< (h - c)), failures := 0 }

/-- `noteFailure()`. -/
def noteFailure (t : Tracker) : Tracker := { t with failures := t.failures + 1 }

/-- `resyncCandidates(for:)`: the next counter past `highest` that carries `seq`
and the four wraps after it, without the one `extend` names. -/
def candidates (t : Tracker) (seq : Nat) : List Nat :=
  let base := match t.highest with
    | none => seq
    | some h =>
      let ahead := (seq + 65536 - h % 65536) % 65536
      h + if ahead = 0 then 65536 else ahead
  ((List.range 5).map fun k => base + k * 65536).filter fun c => t.extend seq ≠ some c

/-! ## What the tracker remembers -/

/-- The tracker agrees with the list of counters accepted so far: `highest` is the
largest of them, and the window records exactly which of the last 64 are in it. -/
def Remembers (t : Tracker) (seen : List Nat) : Prop :=
  match t.highest with
  | none => seen = []
  | some h => h ∈ seen ∧ (∀ c ∈ seen, c ≤ h) ∧
      ∀ i, i < 64 → (t.window.getLsbD i = true ↔ i ≤ h ∧ h - i ∈ seen)

theorem remembers_empty : Remembers {} [] := rfl

theorem noteFailure_remembers {t : Tracker} {seen : List Nat}
    (r : t.Remembers seen) : t.noteFailure.Remembers seen := r

/-- A counter the window passes was never accepted. -/
theorem not_seen_of_verdict {t : Tracker} {seen : List Nat} {c : Nat}
    (r : t.Remembers seen) (v : t.verdict c = .fresh ∨ t.verdict c = .insideWindow) :
    c ∉ seen := by
  unfold Remembers at r
  unfold verdict at v
  split at r
  · simp [r]
  · rename_i h hh
    obtain ⟨_, le, bits⟩ := r
    simp only [hh] at v
    intro mem
    have := le c mem
    have b := bits (h - c)
    have e : h - (h - c) = c := by omega
    rw [e] at b
    split at v
    · omega
    · split at v
      · simp at v
      · split at v
        · simp at v
        · rename_i no
          exact no ((b (by omega)).2 ⟨by omega, mem⟩)

/-- The window refuses nothing it should pass: a counter newer than the 64 newest
places and not yet accepted is let through. -/
theorem verdict_of_not_seen {t : Tracker} {seen : List Nat} {c : Nat}
    (r : t.Remembers seen) (new : c ∉ seen)
    (near : ∀ h, t.highest = some h → h < c + 64) :
    t.verdict c = .fresh ∨ t.verdict c = .insideWindow := by
  unfold Remembers at r
  unfold verdict
  split at r
  · rename_i hh; simp
  · rename_i h hh
    obtain ⟨_, _, bits⟩ := r
    have := near h hh
    have b := bits (h - c)
    split
    · simp
    · have e : h - (h - c) = c := by omega
      rw [e] at b
      split
      · omega
      · split
        · rename_i yes
          exact absurd ((b (by omega)).1 yes).2 new
        · simp

/-- Accepting a counter the window passed records that counter and nothing else. -/
theorem accept_remembers {t : Tracker} {seen : List Nat} {c : Nat}
    (r : t.Remembers seen)
    (near : ∀ h, t.highest = some h → h < c + 64) :
    (t.accept c).Remembers (c :: seen) := by
  unfold Remembers at r
  unfold accept
  split at r
  · rename_i hh
    subst r
    simp only [Remembers]
    refine ⟨by simp, by simp, fun i hi => ?_⟩
    rw [BitVec.getLsbD_one]
    simp only [List.mem_singleton, decide_eq_true_eq, Bool.and_eq_true]
    omega
  · rename_i h hh
    obtain ⟨top, le, bits⟩ := r
    have hc := near h hh
    simp only [hh]
    split
    · rename_i lt
      simp only [Remembers]
      refine ⟨by simp, ?_, fun i hi => ?_⟩
      · intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · omega
        · have := le x hx; omega
      · rw [BitVec.getLsbD_or, BitVec.getLsbD_one]
        have old : (if 64 ≤ c - h then 0#64 else t.window <<< (c - h)).getLsbD i = true ↔
            i ≤ c ∧ c - i ∈ seen := by
          split
          · constructor
            · intro b; simp at b
            · intro ⟨_, m⟩; have := le _ m; omega
          · rw [BitVec.getLsbD_shiftLeft]
            by_cases s : i < c - h
            · constructor
              · intro b; simp [s] at b
              · intro ⟨_, m⟩; have := le _ m; omega
            · have b := bits (i - (c - h)) (by omega)
              have e : h - (i - (c - h)) = c - i := by omega
              rw [e] at b
              simp only [hi, s, decide_true, decide_false, Bool.not_false, Bool.true_and]
              rw [b]
              constructor
              · intro ⟨_, m⟩; exact ⟨by omega, m⟩
              · intro ⟨_, m⟩; exact ⟨by omega, m⟩
        rw [Bool.or_eq_true, old]
        simp only [List.mem_cons, Bool.and_eq_true, decide_eq_true_eq]
        constructor
        · rintro (⟨a, m⟩ | z)
          · exact ⟨a, .inr m⟩
          · exact ⟨by omega, .inl (by omega)⟩
        · rintro ⟨a, m | m⟩
          · exact .inr (by omega)
          · exact .inl ⟨a, m⟩
    · rename_i ge
      simp only [Remembers]
      refine ⟨by simp [top], ?_, fun i hi => ?_⟩
      · intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · omega
        · exact le x hx
      · have one : (1#64 <<< (h - c)).getLsbD i = true ↔ i = h - c := by
          rw [BitVec.getLsbD_shiftLeft, BitVec.getLsbD_one]
          simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true',
            decide_eq_false_iff_not]
          omega
        rw [BitVec.getLsbD_or, Bool.or_eq_true, bits i hi, one]
        simp only [List.mem_cons]
        constructor
        · rintro (⟨a, m⟩ | z)
          · exact ⟨a, .inr m⟩
          · exact ⟨by omega, .inl (by omega)⟩
        · rintro ⟨a, m | m⟩
          · exact .inr (by omega)
          · exact .inl ⟨a, m⟩

/-! ## Rebuilding the counter -/

/-- `distance` is the 16-bit two's-complement subtraction Swift performs. -/
theorem distance_eq_toInt (h : Nat) (seq : BitVec 16) :
    distance h seq.toNat = (seq - BitVec.ofNat 16 h).toInt := by
  have := seq.isLt
  simp only [distance, BitVec.toInt, BitVec.toNat_sub, BitVec.toNat_ofNat]
  split <;> split <;> omega

/-- The two ways `extend` finds a counter: up to 32,767 ahead of the newest, or up
to 32,768 behind it. -/
theorem extend_some {t : Tracker} {h seq x : Nat} (hh : t.highest = some h)
    (e : t.extend seq = some x) :
    let ahead := (seq + 65536 - h % 65536) % 65536
    (ahead < 32768 ∧ x = h + ahead) ∨ (32768 ≤ ahead ∧ x + 65536 = h + ahead) := by
  simp only [extend, hh, distance] at e
  by_cases near : (seq + 65536 - h % 65536) % 65536 < 32768
  · simp only [near, ite_true] at e
    split at e
    · simp only [Option.some.injEq] at e; omega
    · omega
  · simp only [near, ite_false] at e
    split at e
    · omega
    · split at e
      · simp only [Option.some.injEq] at e; omega
      · simp at e

/-- `extend` fails only for a counter before the channel's first. -/
theorem extend_none {t : Tracker} {h seq : Nat} (hh : t.highest = some h)
    (e : t.extend seq = none) :
    32768 ≤ (seq + 65536 - h % 65536) % 65536 := by
  simp only [extend, hh, distance] at e
  by_cases near : (seq + 65536 - h % 65536) % 65536 < 32768
  · simp only [near, ite_true] at e
    split at e
    · simp at e
    · omega
  · omega

/-- A counter from 32,768 behind the newest to 32,767 ahead is rebuilt exactly. -/
theorem extend_eq {t : Tracker} {h c : Nat} (hh : t.highest = some h)
    (behind : h ≤ c + 32768) (ahead : c < h + 32768) :
    t.extend (c % 65536) = some c := by
  simp only [extend, hh, distance]
  split <;> split <;> (try split) <;> first | (congr 1; omega) | omega

/-- The candidates reach every counter from 1 to 327,680 past the newest, apart
from the one already tried. -/
theorem mem_candidates {t : Tracker} {h c : Nat} (hh : t.highest = some h)
    (ahead : h < c) (reach : c ≤ h + 327680)
    (other : t.extend (c % 65536) ≠ some c) :
    c ∈ t.candidates (c % 65536) := by
  simp only [candidates, hh, List.mem_filter, List.mem_map, List.mem_range]
  refine ⟨⟨(c - h - 1) / 65536, by omega, ?_⟩, by simpa using other⟩
  split <;> omega

/-- Every candidate is newer than the newest counter accepted. -/
theorem lt_of_mem_candidates {t : Tracker} {h seq c : Nat} (hh : t.highest = some h)
    (mem : c ∈ t.candidates seq) : h < c := by
  simp only [candidates, hh, List.mem_filter, List.mem_map, List.mem_range] at mem
  obtain ⟨⟨k, _, e⟩, _⟩ := mem
  split at e <;> omega

end Tracker
end Lyte
