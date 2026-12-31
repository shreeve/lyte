import Lyte.Counter

/-!
# Sending

`NoiseTransport.seal` for one key: it rebuilds the counter from the `seq` it is
given and seals only if that counter is newer than every one before it. Sealing
two datagrams under one nonce would break ChaCha20-Poly1305, so the result that
matters is that no nonce is used twice.
-/

namespace Lyte
open Tracker

/-- `seal`: the counter it seals at and the tracker after, or `none` for
`sendSequenceNotMonotonic`. -/
def send (t : Tracker) (seq : Nat) : Option (Nat × Tracker) :=
  match t.extend seq with
  | none => none
  | some c => if t.verdict c = .fresh then some (c, t.accept c) else none

theorem accept_highest_of_fresh {t : Tracker} {c : Nat} (v : t.verdict c = .fresh) :
    (t.accept c).highest = some c := by
  unfold verdict at v
  unfold accept
  split at v
  · simp
  · split at v
    · rename_i lt; simp [lt]
    · split at v
      · simp at v
      · split at v <;> simp at v

/-- A send moves `highest` strictly forward to the counter it used. -/
theorem send_advances {t t' : Tracker} {seq c : Nat} (s : send t seq = some (c, t')) :
    t'.highest = some c ∧ ∀ h, t.highest = some h → h < c := by
  unfold send at s
  split at s
  · simp at s
  · split at s
    · rename_i v
      simp only [Option.some.injEq, Prod.mk.injEq] at s
      obtain ⟨rfl, rfl⟩ := s
      refine ⟨accept_highest_of_fresh v, fun h hh => ?_⟩
      simp only [verdict, hh] at v
      split at v
      · assumption
      · split at v
        · simp at v
        · split at v <;> simp at v
    · simp at s

/-- **The limit on a jump.** After the first datagram, `seal` works exactly when
`seq` is 1 to 32,767 ahead, counting through the wrap. A bigger jump forward looks
like a step back and is refused. -/
theorem send_iff {t : Tracker} {h : Nat} (hh : t.highest = some h) (seq : Nat) :
    (send t seq).isSome ↔
      0 < (seq + 65536 - h % 65536) % 65536 ∧ (seq + 65536 - h % 65536) % 65536 ≤ 32767 := by
  have fresh : ∀ c, t.verdict c = .fresh ↔ h < c := by
    intro c
    simp only [verdict, hh]
    split
    · simp_all
    · split
      · simp; omega
      · split <;> simp <;> omega
  unfold send
  cases e : t.extend seq with
  | none =>
    have := extend_none hh e
    simp
    omega
  | some c =>
    have := extend_some hh e
    simp only [fresh]
    split
    · simp; omega
    · simp; omega

/-! ## Every channel under one key -/

/-- The counters in use, one tracker for each channel. -/
abbrev Channels := Nat → Tracker

/-- Seals a run of `(channel, seq)` requests; the result lists the
`(channel, counter)` pairs used, newest first. -/
def sendAll : List (Nat × Nat) → List (Nat × Nat) × Channels → List (Nat × Nat) × Channels
  | [], s => s
  | (chan, seq) :: rest, (used, ts) =>
    match send (ts chan) seq with
    | none => sendAll rest (used, ts)
    | some (c, t') =>
      sendAll rest ((chan, c) :: used, fun x => if x = chan then t' else ts x)

/-- Every pair used is at or behind its channel's `highest`. -/
def Behind (used : List (Nat × Nat)) (ts : Channels) : Prop :=
  ∀ p ∈ used, ∃ h, (ts p.1).highest = some h ∧ p.2 ≤ h

theorem sendAll_nodup (reqs : List (Nat × Nat)) {used : List (Nat × Nat)} {ts : Channels}
    (b : Behind used ts) (nodup : used.Nodup) :
    (sendAll reqs (used, ts)).1.Nodup := by
  induction reqs generalizing used ts with
  | nil => exact nodup
  | cons r rest ih =>
    obtain ⟨chan, seq⟩ := r
    unfold sendAll
    split
    · exact ih b nodup
    · rename_i c t' s
      obtain ⟨high, forward⟩ := send_advances s
      apply ih
      · intro p hp
        rcases List.mem_cons.1 hp with rfl | hp
        · exact ⟨c, by simp [high], Nat.le_refl _⟩
        · obtain ⟨h, hh, le⟩ := b p hp
          by_cases same : p.1 = chan
          · refine ⟨c, by simp [same, high], ?_⟩
            rw [same] at hh
            have := forward h hh
            omega
          · exact ⟨h, by simp [same, hh], le⟩
      · refine List.nodup_cons.2 ⟨fun m => ?_, nodup⟩
        obtain ⟨h, hh, le⟩ := b _ m
        have := forward h hh
        simp only at le
        omega

/-- `TransportDirection.nonce`: the channel, three bytes of epoch and eight of
counter, low byte first. -/
def nonce (chan epoch c : Nat) : List Nat :=
  [chan, epoch % 256, epoch / 256 % 256, epoch / 65536 % 256,
   c % 256, c / 256 % 256, c / 65536 % 256, c / 16777216 % 256,
   c / 4294967296 % 256, c / 1099511627776 % 256,
   c / 281474976710656 % 256, c / 72057594037927936 % 256]

/-- Different channels or counters give different nonces. -/
theorem nonce_injective {chan chan' epoch epoch' c c' : Nat}
    (small : c < 2 ^ 64) (small' : c' < 2 ^ 64)
    (same : nonce chan epoch c = nonce chan' epoch' c') : chan = chan' ∧ c = c' := by
  simp only [nonce, List.cons.injEq, and_true] at same
  omega

/-- **No nonce reuse.** Whatever `(channel, seq)` requests the callers make, the
nonces sealed under one key are all different. -/
theorem no_nonce_reuse (reqs : List (Nat × Nat)) (epoch : Nat)
    (small : ∀ p ∈ (sendAll reqs ([], fun _ => {})).1, p.2 < 2 ^ 64) :
    ((sendAll reqs ([], fun _ => {})).1.map fun p => nonce p.1 epoch p.2).Nodup := by
  have nodup := sendAll_nodup reqs (used := []) (ts := fun _ => {})
    (by intro p hp; simp at hp) List.nodup_nil
  refine List.pairwise_map.2 (List.Pairwise.imp_of_mem ?_ nodup)
  intro a b ha hb ne same
  obtain ⟨x, y⟩ := nonce_injective (small a ha) (small b hb) same
  exact ne (Prod.ext x y)

end Lyte
