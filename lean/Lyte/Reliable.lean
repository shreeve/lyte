import Lyte.Receive
import Lyte.Stream

/-!
# Reliable delivery

Both halves of the ordered stream joined by a network that may lose, repeat, and
reorder datagrams, each acting on nothing but 16-bit numbers. The sender's half is
`SendGroup` and `applyAck` in `Wire/Sources/LyteWire/Arq/ArqEndpoint.swift`.

When to send is left open: the sender may cut a segment whenever the window allows,
and resend any unacknowledged ones at any moment. So the results hold for every
timer, probe, and fast-retransmit rule, whatever its settings.

The network's one limit is the transport's replay window: a datagram 64 or more
behind the newest accepted on its channel is refused (`accepted_in_reach`). Other
traffic on the channel only makes that stricter.
-/

namespace Lyte
open Tracker (distance)

/-- The transport's promise that the network model below relies on. -/
theorem accepted_in_reach {t : Tracker} {seen : List Nat} {d : Datagram} {c h : Nat}
    (r : t.Remembers seen) (a : (receive t d).1 = .accepted c)
    (hh : t.highest = some h) : h < c + 64 := by
  rcases receive_cases d r with ⟨c', e, _, _, near⟩ | ⟨no, _⟩
  · rw [e] at a
    cases a
    exact near h hh
  · exact absurd a (no c)

/-- An ACK block: the last in-order segment, and which offsets past the one after it
are waiting. -/
structure Ack where
  cumulative : Nat
  bitmap : List Nat
  deriving Repr, DecidableEq, Inhabited

/-- `highestReported`, as a distance past `cumulative`. -/
def Ack.reach (a : Ack) : Nat := a.bitmap.foldl (fun top bit => max top (bit + 1)) 0

/-- `appendAckFrames` and `ackBitmap`. -/
def Rx.ack (r : Rx) : Ack where
  cumulative := r.cumulative
  bitmap := (List.range 256).filter fun bit =>
    (r.waiting ((r.cumulative + 1 + bit) % 65536)).isSome

/-- `SendGroup`: the lowest unacknowledged number, the next to use, and the segments
sent and not acknowledged. -/
structure Tx where
  base : Nat
  next : Nat
  slots : Nat → Option Frame

/-- `span`. -/
def Tx.span (t : Tx) : Nat := (t.next + 65536 - t.base) % 65536

/-- Live segments in the ring. -/
def Tx.inFlight (t : Tx) : Nat :=
  ((List.range t.span).filter fun o => (t.slots ((t.base + o) % 65536)).isSome).length

/-- `emitSegments` cuts new segments while this holds. The proofs use only the second
half; the first keeps the pace down. -/
def Tx.mayCut (t : Tx) : Bool := t.inFlight < 128 && t.span < 256

/-- `cutSegment`: gives a new segment the next number. -/
def Tx.cut (t : Tx) (f : Frame) : Tx :=
  { t with
    next := (t.next + 1) % 65536
    slots := fun s => if s = t.next then some f else t.slots s }

/-- `compactFront`. The ring is never longer than 256. -/
def Tx.compact : Nat → Tx → Tx
  | 0, t => t
  | fuel + 1, t =>
    if t.base = t.next ∨ (t.slots t.base).isSome then t
    else Tx.compact fuel { t with base := (t.base + 1) % 65536 }

/-- The ACK reports the segment at ring offset `o`; `ahead` is how far its
cumulative is past the base. -/
def Ack.covers (a : Ack) (ahead : Int) (o : Nat) : Bool :=
  decide ((o : Int) ≤ ahead) || a.bitmap.any fun bit => decide ((o : Int) = ahead + 1 + bit)

/-- `applyAck`; `none` is a refusal, for claiming segments never sent. -/
def Tx.acknowledge (t : Tx) (a : Ack) : Option Tx :=
  let ahead := distance t.base a.cumulative
  if ahead + a.reach < t.span then
    some (Tx.compact 256 { t with
      slots := fun s =>
        if a.covers ahead ((s + 65536 - t.base) % 65536) then none else t.slots s })
  else none

/-! ## The whole system -/

/-- Both ends, everything either has put on the network, and the newest datagram
each has accepted (as a count, 0 for none). -/
structure Sys where
  /-- Segments cut so far. -/
  count : Nat := 0
  tx : Tx
  rx : Rx
  out : List (List Nat) := []
  data : List (List (Nat × Frame)) := []
  acks : List Ack := []
  dataSeen : Nat := 0
  acksSeen : Nat := 0

def Sys.start (first : Nat) : Sys where
  tx := { base := first % 65536, next := first % 65536, slots := fun _ => none }
  rx := { cumulative := (first + 65535) % 65536, waiting := fun _ => none, partly := [] }

/-- What can happen next. `sent` is everything the application will ever send, cut
into segments. A datagram's segments are handed over one at a time, so any subset in
any order is covered. -/
inductive Step (sent : Nat → Frame) (s : Sys) : Sys → Prop
  | cut (room : s.tx.span < 256) :
    Step sent s { s with count := s.count + 1, tx := s.tx.cut (sent s.count) }
  | transmit (segments : List (Nat × Frame))
    (live : ∀ p ∈ segments, s.tx.slots p.1 = some p.2) :
    Step sent s { s with data := s.data ++ [segments] }
  | deliver (c : Nat) (segments : List (Nat × Frame)) (p : Nat × Frame)
    (there : s.data[c]? = some segments) (mem : p ∈ segments)
    (inReach : s.dataSeen ≤ c + 64) :
    Step sent s { s with
      rx := (s.rx.accept p.1 p.2).1
      out := s.out ++ (s.rx.accept p.1 p.2).2.1
      dataSeen := max s.dataSeen (c + 1) }
  | acknowledge : Step sent s { s with acks := s.acks ++ [s.rx.ack] }
  | deliverAck (c : Nat) (a : Ack) (there : s.acks[c]? = some a)
    (inReach : s.acksSeen ≤ c + 64) :
    Step sent s { s with
      tx := (s.tx.acknowledge a).getD s.tx
      acksSeen := max s.acksSeen (c + 1) }

inductive Reachable (sent : Nat → Frame) (first : Nat) : Sys → Prop
  | start : Reachable sent first (Sys.start first)
  | step {s s' : Sys} : Reachable sent first s → Step sent s s' → Reachable sent first s'

/-! ## The sender -/

/-- The sender's ring holds genuine segments from `b` up to `count`; `front` says the
oldest is still unacknowledged. -/
structure TxHolds (sent : Nat → Frame) (first b count : Nat) (t : Tx) : Prop where
  base : t.base = wire first b
  next : t.next = wire first count
  le : b ≤ count
  room : count ≤ b + 256
  slots : ∀ s f, t.slots s = some f → ∃ i, b ≤ i ∧ i < count ∧ s = wire first i ∧ f = sent i

def TxHolds.Front (first b count : Nat) (t : Tx) : Prop :=
  b < count → (t.slots (wire first b)).isSome

/-- Segment `i` was sent and has been acknowledged. -/
def Acked (first b count : Nat) (t : Tx) (i : Nat) : Prop :=
  i < b ∨ (i < count ∧ t.slots (wire first i) = none)

variable {sent : Nat → Frame} {first b n count : Nat} {t : Tx} {r : Rx}
  {out : List (List Nat)}

theorem TxHolds.span (h : TxHolds sent first b count t) : t.span = count - b := by
  have := h.le
  have := h.room
  simp only [Tx.span, h.base, h.next, wire]
  omega

theorem compact_holds (fuel : Nat) (h : TxHolds sent first b count t)
    (enough : count ≤ b + fuel) :
    ∃ b', b ≤ b' ∧ TxHolds sent first b' count (t.compact fuel) ∧
      TxHolds.Front first b' count (t.compact fuel) ∧
      (t.compact fuel).slots = t.slots ∧
      ∀ i, b ≤ i → i < b' → t.slots (wire first i) = none := by
  have := h.le
  have := h.room
  induction fuel generalizing b t with
  | zero =>
    exact ⟨b, Nat.le_refl _, h, fun _ => by omega, rfl, fun _ _ _ => by omega⟩
  | succ fuel ih =>
    unfold Tx.compact
    split
    · rename_i stop
      refine ⟨b, Nat.le_refl _, h, fun lt => ?_, rfl, fun _ _ _ => by omega⟩
      rcases stop with e | live
      · rw [h.base, h.next] at e
        simp only [wire] at e
        omega
      · rwa [h.base] at live
    · rename_i go
      have go := not_or.1 go
      have ne : b ≠ count := fun e => go.1 (by rw [h.base, h.next, e])
      have gone : t.slots (wire first b) = none := by
        have := go.2
        rw [h.base] at this
        simpa using this
      have h' : TxHolds sent first (b + 1) count
          { t with base := (t.base + 1) % 65536 } := by
        refine ⟨?_, h.next, by omega, by omega, fun s f w => ?_⟩
        · simp only [h.base, wire]; omega
        · obtain ⟨i, lo, hi, e, g⟩ := h.slots s f w
          refine ⟨i, ?_, hi, e, g⟩
          by_cases same : i = b
          · subst same; subst e; rw [gone] at w; simp at w
          · omega
      obtain ⟨b', le, done, front, same, clear⟩ :=
        ih h' (by omega) (by omega) (by omega)
      refine ⟨b', by omega, done, front, same, fun i lo hi => ?_⟩
      by_cases e : i = b
      · rw [e]; exact gone
      · exact clear i (by omega) hi

theorem le_foldl (l : List Nat) (z : Nat) :
    z ≤ l.foldl (fun top bit => max top (bit + 1)) z ∧
      ∀ x ∈ l, x < l.foldl (fun top bit => max top (bit + 1)) z := by
  induction l generalizing z with
  | nil => simp
  | cons a l ih =>
    have := ih (max z (a + 1))
    simp only [List.foldl_cons, List.mem_cons]
    refine ⟨by omega, ?_⟩
    rintro x (rfl | m)
    · omega
    · exact this.2 x m

theorem foldl_le (l : List Nat) (z top : Nat) (hz : z ≤ top) (h : ∀ x ∈ l, x < top) :
    l.foldl (fun top bit => max top (bit + 1)) z ≤ top := by
  induction l generalizing z with
  | nil => simpa
  | cons a l ih =>
    simp only [List.foldl_cons]
    have := h a (by simp)
    exact ih _ (by omega) fun x m => h x (by simp [m])

/-! ## ACKs tell the truth -/

/-- An ACK written when the receiver had taken `m` segments reports segment `i`. -/
def Ack.reports (a : Ack) (m i : Nat) : Prop := i < m ∨ ∃ bit ∈ a.bitmap, i = m + bit

/-- An ACK written when the receiver had taken `m` segments. It never reports
segment `m` itself, and `Has` is what the receiver has now. -/
structure Truthful (sent : Nat → Frame) (first m n : Nat) (r : Rx) (a : Ack) : Prop where
  cumulative : a.cumulative = (first + m + 65535) % 65536
  le : m ≤ n
  bits : ∀ bit ∈ a.bitmap, 0 < bit ∧ bit < 256
  has : ∀ i, a.reports m i → Has sent first n r i

theorem ack_truthful (h : Holds sent first 1 n (n + 256) r out) :
    Truthful sent first n n r r.ack ∧
      ∀ i, r.ack.reports n i → i ≠ n := by
  have key : ∀ bit ∈ r.ack.bitmap, bit < 256 ∧ 0 < bit ∧
      r.waiting (wire first (n + bit)) = some (sent (n + bit)) := by
    intro bit m
    simp only [Rx.ack, List.mem_filter, List.mem_range] at m
    obtain ⟨small, some⟩ := m
    obtain ⟨f, w⟩ := Option.isSome_iff_exists.1 some
    have e : (r.cumulative + 1 + bit) % 65536 = wire first (n + bit) := by
      have := h.cumulative
      simp only [wire]
      omega
    rw [e] at w
    have := h.waiting_at w (by omega) (by omega)
    exact ⟨small, by omega, by rw [w, this.2.2]⟩
  refine ⟨⟨h.cumulative, Nat.le_refl _, fun bit m => ⟨(key bit m).2.1, (key bit m).1⟩, ?_⟩, ?_⟩
  · rintro i (lt | ⟨bit, m, rfl⟩)
    · exact .inl lt
    · have := key bit m
      exact .inr ⟨by omega, this.2.2⟩
  · rintro i (lt | ⟨bit, m, rfl⟩)
    · omega
    · have := key bit m
      omega

/-- An ACK leaves out nothing the receiver has. -/
theorem ack_complete (h : Holds sent first 1 n (n + 256) r out) {i : Nat}
    (has : Has sent first n r i) : r.ack.reports n i := by
  rcases has with lt | ⟨near, w⟩
  · exact .inl lt
  · by_cases lt : i < n
    · exact .inl lt
    · refine .inr ⟨i - n, ?_, by omega⟩
      have e : (r.cumulative + 1 + (i - n)) % 65536 = wire first i := by
        have := h.cumulative
        simp only [wire]
        omega
      simp only [Rx.ack, List.mem_filter, List.mem_range, e, w, Option.isSome_some, and_true]
      omega

/-- A truthful ACK is never refused, and retires exactly what it reports. -/
theorem acknowledge_holds {m : Nat} {a : Ack} (h : TxHolds sent first b count t)
    (ht : Truthful sent first m n r a) (known : ∀ i, Has sent first n r i → i < count)
    (behind : b ≤ m + 32000) :
    ∃ t' b', t.acknowledge a = some t' ∧ b ≤ b' ∧ TxHolds sent first b' count t' ∧
      TxHolds.Front first b' count t' ∧
      ∀ i, i < count → (Acked first b' count t' i ↔ Acked first b count t i ∨ a.reports m i) := by
  have hle := h.le
  have hroom := h.room
  have mle : m ≤ count := by
    by_cases z : m = 0
    · omega
    · have := known (m - 1) (ht.has _ (.inl (by omega)))
      omega
  have far : distance t.base a.cumulative = (m : Int) - 1 - b := by
    have ahead : (a.cumulative + 65536 - t.base % 65536) % 65536
        = (m + 65535 + 65536 - b) % 65536 := by
      rw [ht.cumulative, h.base]
      simp only [wire]
      omega
    unfold distance
    rw [ahead]
    dsimp only
    split <;> omega
  have reach : a.reach ≤ count - m := by
    refine foldl_le _ _ _ (by omega) fun bit mem => ?_
    have := known (m + bit) (ht.has _ (.inr ⟨bit, mem, rfl⟩))
    omega
  have within : distance t.base a.cumulative + (a.reach : Int) < (t.span : Int) := by
    rw [far, h.span]
    omega
  have covers : ∀ i, b ≤ i → i < count →
      (a.covers ((m : Int) - 1 - b) ((wire first i + 65536 - t.base) % 65536) = true ↔
        a.reports m i) := by
    intro i lo hi
    have o : (wire first i + 65536 - t.base) % 65536 = i - b := by
      rw [h.base]
      simp only [wire]
      omega
    rw [o]
    simp only [Ack.covers, Ack.reports, Bool.or_eq_true, decide_eq_true_eq, List.any_eq_true]
    constructor
    · rintro (l | ⟨bit, mem, e⟩)
      · exact .inl (by omega)
      · exact .inr ⟨bit, mem, by omega⟩
    · rintro (l | ⟨bit, mem, e⟩)
      · exact .inl (by omega)
      · exact .inr ⟨bit, mem, by omega⟩
  unfold Tx.acknowledge
  simp only [within, ite_true]
  rw [far]
  let cleared : Tx := { t with
    slots := fun s =>
      if a.covers ((m : Int) - 1 - b) ((s + 65536 - t.base) % 65536) then none
      else t.slots s }
  have hc : TxHolds sent first b count cleared := by
    refine ⟨h.base, h.next, hle, hroom, fun s f w => ?_⟩
    simp only [cleared] at w
    split at w
    · simp at w
    · exact h.slots s f w
  obtain ⟨b', le, done, front, same, clear⟩ := compact_holds 256 hc hroom
  refine ⟨_, b', rfl, le, done, front, fun i hi => ?_⟩
  have slot : b ≤ i → (cleared.slots (wire first i) = none ↔
      t.slots (wire first i) = none ∨ a.reports m i) := by
    intro lo
    have := covers i lo hi
    simp only [cleared]
    split
    · rename_i c
      simp [this.1 c]
    · rename_i c
      have : ¬ a.reports m i := fun x => c (this.2 x)
      simp [this]
  simp only [Acked]
  rw [same]
  by_cases lo : b ≤ i
  · constructor
    · rintro (l | ⟨_, e⟩)
      · rcases (slot lo).1 (clear i lo l) with x | x
        · exact .inl (.inr ⟨hi, x⟩)
        · exact .inr x
      · rcases (slot lo).1 e with x | x
        · exact .inl (.inr ⟨hi, x⟩)
        · exact .inr x
    · rintro ((l | ⟨_, x⟩) | x)
      · omega
      · exact .inr ⟨hi, (slot lo).2 (.inl x)⟩
      · exact .inr ⟨hi, (slot lo).2 (.inr x)⟩
  · constructor
    · intro _; exact .inl (.inl (by omega))
    · intro _; exact .inl (by omega)

/-! ## The network's history -/

/-- `mark k` is how far a stream had got when datagram `k` of `len` was sent. It
never falls, and grows by at most a window from one datagram to the next. -/
def Paced (mark : Nat → Nat) (len : Nat) : Prop :=
  ∀ j k, j ≤ k → k < len → mark j ≤ mark k ∧ mark k ≤ mark j + 256 * (k - j)

/-- The mark of the newest datagram accepted. -/
def newest (mark : Nat → Nat) (seen : Nat) : Nat := if seen = 0 then 0 else mark (seen - 1)

/-- `mark`, with `v` for the datagram about to be sent. -/
def noting (mark : Nat → Nat) (len v : Nat) : Nat → Nat := fun k => if k = len then v else mark k

theorem Paced.push {mark : Nat → Nat} {len seen v : Nat} (h : Paced mark len)
    (seenLe : seen ≤ len) (above : ∀ k, k < len → mark k ≤ v)
    (near : v ≤ newest mark seen + 256) : Paced (noting mark len v) (len + 1) := by
  intro j k le lt
  simp only [noting]
  by_cases hk : k = len
  · by_cases hj : j = len
    · simp [hk, hj]
    · have hj' : j < len := by omega
      simp only [hk, hj, ite_true, ite_false]
      refine ⟨above j hj', ?_⟩
      unfold newest at near
      split at near
      · omega
      · by_cases o : j ≤ seen - 1
        · have := (h j (seen - 1) o (by omega)).2
          omega
        · have := (h (seen - 1) j (by omega) hj').1
          omega
  · have hj : j ≠ len := by omega
    simp only [hk, hj, ite_false]
    exact h j k le (by omega)

/-- What the replay window buys: an accepted datagram is at most 63 windows behind
the newest. -/
theorem Paced.reach {mark : Nat → Nat} {len seen c : Nat} (h : Paced mark len)
    (seenLe : seen ≤ len) (lt : c < len) (inReach : seen ≤ c + 64) :
    newest mark seen ≤ mark c + 16128 := by
  unfold newest
  split
  · omega
  · by_cases o : c ≤ seen - 1
    · have := (h c (seen - 1) o (by omega)).2
      omega
    · have := (h (seen - 1) c (by omega) lt).1
      omega

theorem Paced.newest_mono {mark : Nat → Nat} {len seen c : Nat} (h : Paced mark len)
    (seenLe : seen ≤ len) (lt : c < len) :
    newest mark seen ≤ newest mark (max seen (c + 1)) ∧
      mark c ≤ newest mark (max seen (c + 1)) := by
  have top : max seen (c + 1) ≠ 0 := by omega
  simp only [newest, top, ite_false]
  constructor
  · split
    · omega
    · exact (h _ _ (by omega) (by omega)).1
  · exact (h _ _ (by omega) (by omega)).1

theorem newest_noting {mark : Nat → Nat} {len seen v : Nat} (le : seen ≤ len) :
    newest (noting mark len v) seen = newest mark seen := by
  unfold newest noting
  split
  · rfl
  · have : seen - 1 ≠ len := by omega
    simp [this]

/-! ## The invariant -/

/-- `b` is the sender's oldest unacknowledged segment and `n` the receiver's next one.
`dm` and `am` mark the datagrams: segments cut, and segments taken in order. -/
structure Inv (sent : Nat → Frame) (first b n : Nat) (dm am : Nat → Nat) (s : Sys) :
    Prop where
  tx : TxHolds sent first b s.count s.tx
  front : TxHolds.Front first b s.count s.tx
  rx : Holds sent first 1 n (n + 256) s.rx s.out
  acked : ∀ i, Acked first b s.count s.tx i → Has sent first n s.rx i
  had : ∀ i, Has sent first n s.rx i → i < newest dm s.dataSeen
  dataSeen : s.dataSeen ≤ s.data.length
  dataPaced : Paced dm s.data.length
  dataSent : ∀ k, k < s.data.length → dm k ≤ s.count
  genuine : ∀ c segments, s.data[c]? = some segments → ∀ p ∈ segments,
    ∃ i, i < dm c ∧ dm c ≤ i + 256 ∧ i < n + 256 ∧ p = (wire first i, sent i)
  acksSeen : s.acksSeen ≤ s.acks.length
  acksPaced : Paced am s.acks.length
  truthful : ∀ c a, s.acks[c]? = some a → Truthful sent first (am c) n s.rx a
  skips : ∀ j k a, j ≤ k → k < s.acks.length → s.acks[j]? = some a →
    ¬ a.reports (am j) (am k)
  reported : ∀ i, Acked first b s.count s.tx i →
    ∃ j a, j < s.acksSeen ∧ s.acks[j]? = some a ∧ a.reports (am j) i

variable {dm am : Nat → Nat} {s s' : Sys}

theorem Inv.sent_le (h : Inv sent first b n dm am s) : newest dm s.dataSeen ≤ s.count := by
  unfold newest
  split
  · omega
  · exact h.dataSent _ (by have := h.dataSeen; omega)

theorem Inv.known (h : Inv sent first b n dm am s) :
    ∀ i, Has sent first n s.rx i → i < s.count := fun i hi => by
  have := h.had i hi
  have := h.sent_le
  omega

theorem Inv.taken_le (h : Inv sent first b n dm am s) : n ≤ newest dm s.dataSeen := by
  by_cases z : n = 0
  · omega
  · have := h.had (n - 1) (.inl (by omega))
    omega

/-- The receiver never has the segment it is waiting for. -/
theorem not_has_next (h : Holds sent first 1 n (n + 256) r out) : ¬ Has sent first n r n := by
  rintro (lt | ⟨_, w⟩)
  · omega
  · have := h.waiting_at w (by omega) (by omega)
    omega

theorem Inv.base_le (h : Inv sent first b n dm am s) : b ≤ n := by
  by_cases le : b ≤ n
  · exact le
  · exact absurd (h.acked n (.inl (by omega))) (not_has_next h.rx)

theorem Inv.base_near (h : Inv sent first b n dm am s) : b ≤ newest am s.acksSeen := by
  by_cases le : b ≤ newest am s.acksSeen
  · exact le
  · obtain ⟨j, a, lt, there, rep⟩ := h.reported (newest am s.acksSeen) (.inl (by omega))
    have z : s.acksSeen ≠ 0 := by omega
    have := h.acksSeen
    simp only [newest, z, ite_false] at rep
    exact absurd rep (h.skips j (s.acksSeen - 1) a (by omega) (by omega) there)

theorem getElem?_lt {α : Type} {l : List α} {k : Nat} {x : α} (h : l[k]? = some x) :
    k < l.length := (List.getElem?_eq_some_iff.1 h).1

theorem getElem?_push {α : Type} {l : List α} {k : Nat} {x y : α}
    (h : (l ++ [y])[k]? = some x) : l[k]? = some x ∧ k ≠ l.length ∨ k = l.length ∧ x = y := by
  have lt := getElem?_lt h
  simp only [List.length_append, List.length_singleton] at lt
  by_cases e : k = l.length
  · subst e
    simp only [List.getElem?_concat_length, Option.some.injEq] at h
    exact .inr ⟨rfl, h.symm⟩
  · rw [List.getElem?_append_left (by omega)] at h
    exact .inl ⟨h, e⟩

theorem inv_start (sent : Nat → Frame) (first : Nat) :
    Inv sent first 0 0 (fun _ => 0) (fun _ => 0) (Sys.start first) where
  tx := ⟨by simp [Sys.start, wire], by simp [Sys.start, wire], Nat.le_refl _, by simp [Sys.start],
    fun _ _ w => by simp [Sys.start] at w⟩
  front := fun lt => by simp [Sys.start] at lt
  rx := ⟨by simp [Sys.start], by simp [Sys.start, assemble], fun _ _ w => by simp [Sys.start] at w,
    Nat.le_refl _⟩
  acked := fun i a => by simp [Acked, Sys.start] at a
  had := fun i a => by simp [Has, Sys.start] at a
  dataSeen := by simp [Sys.start]
  dataPaced := fun _ _ _ lt => by simp [Sys.start] at lt
  dataSent := fun _ lt => by simp [Sys.start] at lt
  genuine := fun _ _ there => by simp [Sys.start] at there
  acksSeen := by simp [Sys.start]
  acksPaced := fun _ _ _ lt => by simp [Sys.start] at lt
  truthful := fun _ _ there => by simp [Sys.start] at there
  skips := fun _ _ _ _ lt => by simp [Sys.start] at lt
  reported := fun i a => by simp [Acked, Sys.start] at a

/-- A segment from an accepted datagram is within reach of the one expected. -/
theorem Inv.in_reach (h : Inv sent first b n dm am s) {c : Nat}
    {segments : List (Nat × Frame)} {p : Nat × Frame} (there : s.data[c]? = some segments)
    (mem : p ∈ segments) (inReach : s.dataSeen ≤ c + 64) :
    ∃ i, p = (wire first i, sent i) ∧ InReach n i ∧ i < n + 256 ∧ i < dm c := by
  obtain ⟨i, lt, near, ahead, e⟩ := h.genuine c segments there p mem
  have := h.dataPaced.reach h.dataSeen (getElem?_lt there) inReach
  have := h.taken_le
  exact ⟨i, e, ⟨by omega, by omega⟩, ahead, lt⟩

theorem Truthful.mono {n' m : Nat} {r' : Rx} {a : Ack} (h : Truthful sent first m n r a)
    (le : n ≤ n') (keep : ∀ i, Has sent first n r i → Has sent first n' r' i) :
    Truthful sent first m n' r' a :=
  ⟨h.cumulative, by have := h.le; omega, h.bits, fun i x => keep i (h.has i x)⟩

theorem step_inv (h : Inv sent first b n dm am s) (st : Step sent s s') :
    ∃ b' n' dm' am', Inv sent first b' n' dm' am' s' := by
  have hle := h.tx.le
  have hroom := h.tx.room
  have hbn := h.base_le
  cases st with
  | cut room =>
    rw [h.tx.span] at room
    have slot : ∀ i, b ≤ i → i < s.count → wire first i ≠ s.tx.next := by
      intro i lo hi
      rw [h.tx.next]
      simp only [wire]
      omega
    have acked : ∀ i, Acked first b (s.count + 1) (s.tx.cut (sent s.count)) i →
        Acked first b s.count s.tx i := by
      rintro i (lt | ⟨lt, gone⟩)
      · exact .inl lt
      · by_cases low : i < b
        · exact .inl low
        · by_cases e : i = s.count
          · subst e
            simp [Tx.cut, h.tx.next] at gone
          · refine .inr ⟨by omega, ?_⟩
            simpa [Tx.cut, slot i (by omega) (by omega)] using gone
    refine ⟨b, n, dm, am, ?_⟩
    refine { h with
      tx := ⟨h.tx.base, ?_, Nat.le_succ_of_le hle, by simp only; omega, ?_⟩
      front := ?_
      acked := fun i a => h.acked i (acked i a)
      dataSent := fun k lt => by have := h.dataSent k lt; simp only; omega
      reported := fun i a => h.reported i (acked i a) }
    · simp only [Tx.cut, h.tx.next, wire]; omega
    · intro s' f w
      simp only [Tx.cut] at w
      split at w
      · rename_i e
        exact ⟨s.count, hle, by simp, by rw [e, h.tx.next], by simpa using w.symm⟩
      · obtain ⟨i, lo, hi, e⟩ := h.tx.slots _ _ w
        exact ⟨i, lo, by simp only; omega, e⟩
    · intro _
      simp only [Tx.cut]
      split
      · rfl
      · rename_i ne
        refine h.front ?_
        by_cases e : b = s.count
        · exact absurd (by rw [h.tx.next, e]) ne
        · omega
  | transmit segments live =>
    refine ⟨b, n, noting dm s.data.length s.count, am, ?_⟩
    have near := h.taken_le
    refine { h with
      had := fun i a => by rw [newest_noting h.dataSeen]; exact h.had i a
      dataSeen := by have := h.dataSeen; simp only [List.length_append]; omega
      dataPaced := by
        simp only [List.length_append, List.length_singleton]
        exact h.dataPaced.push h.dataSeen h.dataSent (by omega)
      dataSent := fun k lt => by
        simp only [List.length_append, List.length_singleton] at lt
        simp only [noting]
        split
        · exact Nat.le_refl _
        · exact h.dataSent k (by omega)
      genuine := fun c segs there p mem => ?_ }
    rcases getElem?_push there with ⟨there, ne⟩ | ⟨e, same⟩
    · simp only [noting, ne, ite_false]
      exact h.genuine c segs there p mem
    · subst same
      obtain ⟨i, lo, hi, e1, e2⟩ := h.tx.slots _ _ (live p mem)
      refine ⟨i, ?_, ?_, by omega, by rw [← e1, ← e2]⟩ <;> simp only [noting, e, ite_true] <;> omega
  | deliver c segments p there mem inReach =>
    obtain ⟨i, e, reach, near, lt⟩ := h.in_reach there mem inReach
    subst e
    obtain ⟨n', le, done, kept, _, only⟩ := accept_holds h.rx reach
    have mono := h.dataPaced.newest_mono h.dataSeen (getElem?_lt there)
    refine ⟨b, n', dm, am, ?_⟩
    exact { h with
      rx := done
      acked := fun j a => kept j (h.acked j a)
      had := fun j a => by
        rcases only j a with x | x
        · have := h.had j x
          simp only; omega
        · simp only; omega
      dataSeen := by have := h.dataSeen; have := getElem?_lt there; simp only; omega
      genuine := fun c' segs there' q mem' => by
        obtain ⟨j, x, y, z, w⟩ := h.genuine c' segs there' q mem'
        exact ⟨j, x, y, by omega, w⟩
      truthful := fun c' a there' => (h.truthful c' a there').mono le kept }
  | acknowledge =>
    refine ⟨b, n, dm, noting am s.acks.length n, ?_⟩
    obtain ⟨truth, skip⟩ := ack_truthful h.rx
    have below : ∀ k, k < s.acks.length → am k ≤ n := fun k lt =>
      (h.truthful k _ (List.getElem?_eq_getElem lt)).le
    have near := h.base_near
    have sent_le : n ≤ s.count := by
      have := h.taken_le
      have := h.sent_le
      omega
    refine { h with
      acksSeen := by have := h.acksSeen; simp only [List.length_append]; omega
      acksPaced := by
        simp only [List.length_append, List.length_singleton]
        exact h.acksPaced.push h.acksSeen below (by omega)
      truthful := fun c a there => ?_
      skips := fun j k a le lt there => ?_
      reported := fun i x => ?_ }
    · rcases getElem?_push there with ⟨there, ne⟩ | ⟨e, same⟩
      · simp only [noting, ne, ite_false]
        exact h.truthful c a there
      · simp only [noting, e, ite_true]
        rw [same]
        exact truth
    · simp only [List.length_append, List.length_singleton] at lt
      rcases getElem?_push there with ⟨there, ne⟩ | ⟨e, same⟩
      · simp only [noting, ne, ite_false]
        split
        · intro rep
          exact not_has_next h.rx ((h.truthful j a there).has n rep)
        · exact h.skips j k a le (by omega) there
      · have ek : k = s.acks.length := by omega
        simp only [noting, e, ek, ite_true]
        rw [same]
        exact fun rep => skip n rep rfl
    · obtain ⟨j, a, lt, there, rep⟩ := h.reported i x
      have jl := getElem?_lt there
      refine ⟨j, a, lt, ?_, ?_⟩
      · simp only
        rw [List.getElem?_append_left jl]
        exact there
      · have : j ≠ s.acks.length := by omega
        simpa only [noting, this, ite_false] using rep
  | deliverAck c a there inReach =>
    have truth := h.truthful c a there
    have far := h.acksPaced.reach h.acksSeen (getElem?_lt there) inReach
    have near := h.base_near
    obtain ⟨t', b', e, le, done, front, iff⟩ :=
      acknowledge_holds h.tx truth h.known (by omega)
    have acked : ∀ i, Acked first b' s.count t' i →
        Acked first b s.count s.tx i ∨ a.reports (am c) i := fun i x => by
      refine (iff i ?_).1 x
      rcases x with lt | ⟨lt, _⟩
      · have := done.le; omega
      · exact lt
    refine ⟨b', n, dm, am, ?_⟩
    simp only [e, Option.getD_some]
    exact { h with
      tx := done
      front := front
      acked := fun i x => by
        rcases acked i x with y | y
        · exact h.acked i y
        · exact truth.has i y
      acksSeen := by have := h.acksSeen; have := getElem?_lt there; simp only; omega
      reported := fun i x => by
        rcases acked i x with y | y
        · obtain ⟨j, a', lt, w⟩ := h.reported i y
          exact ⟨j, a', by simp only; omega, w⟩
        · exact ⟨c, a, by simp only; omega, there, y⟩ }

theorem reachable_inv {first : Nat} (h : Reachable sent first s) :
    ∃ b n dm am, Inv sent first b n dm am s := by
  induction h with
  | start => exact ⟨_, _, _, _, inv_start sent first⟩
  | step _ st ih =>
    obtain ⟨b, n, dm, am, i⟩ := ih
    exact step_inv i st

/-! ## What follows -/

/-- **Every message once, in order.** Whatever the network does, and whenever either
end sends, what the receiver has delivered is exactly the first messages sent. -/
theorem in_order_once (h : Reachable sent first s) :
    s.out <+: (assemble sent s.count).1 := by
  obtain ⟨b, n, dm, am, i⟩ := reachable_inv h
  have e : s.out = (assemble sent n).1 := congrArg Prod.fst i.rx.output
  rw [e]
  have := i.taken_le
  have := i.sent_le
  exact assemble_prefix sent (by omega)

/-- **Nothing is lost quietly.** Once the sender has nothing unacknowledged, every
message it sent has been delivered. -/
theorem drained_means_delivered (h : Reachable sent first s)
    (drained : s.tx.base = s.tx.next) : s.out = (assemble sent s.count).1 := by
  obtain ⟨b, n, dm, am, i⟩ := reachable_inv h
  have e : s.out = (assemble sent n).1 := congrArg Prod.fst i.rx.output
  have all : b = s.count := by
    rw [i.tx.base, i.tx.next] at drained
    have := i.tx.le
    have := i.tx.room
    simp only [wire] at drained
    omega
  have := i.base_le
  have := i.taken_le
  have := i.sent_le
  have same : n = s.count := by omega
  rw [e, same]

/-- An honest sender never overruns the receiver. -/
theorem never_beyond_window (h : Reachable sent first s) {c : Nat}
    {segments : List (Nat × Frame)} {p : Nat × Frame} (there : s.data[c]? = some segments)
    (mem : p ∈ segments) (inReach : s.dataSeen ≤ c + 64) :
    (s.rx.accept p.1 p.2).2.2 ≠ .beyondWindow := by
  obtain ⟨b, n, dm, am, inv⟩ := reachable_inv h
  obtain ⟨i, e, reach, near, _⟩ := inv.in_reach there mem inReach
  subst e
  have d := distance_wire inv.rx.cumulative reach
  unfold Rx.accept
  simp only [d]
  split
  · simp
  · split
    · omega
    · split
      · simp
      · split <;> simp

/-- An honest ACK is never taken for a forgery. -/
theorem ack_never_refused (h : Reachable sent first s) {c : Nat} {a : Ack}
    (there : s.acks[c]? = some a) (inReach : s.acksSeen ≤ c + 64) :
    (s.tx.acknowledge a).isSome := by
  obtain ⟨b, n, dm, am, inv⟩ := reachable_inv h
  have far := inv.acksPaced.reach inv.acksSeen (getElem?_lt there) inReach
  have near := inv.base_near
  obtain ⟨t', _, e, _⟩ :=
    acknowledge_holds inv.tx (inv.truthful c a there) inv.known (by omega)
  simp [e]

/-- **Never stuck.** From any reachable state with something unacknowledged, one round
trip that gets through is enough to acknowledge the oldest segment: resend it, deliver
it, ACK it, deliver the ACK. -/
theorem round_trip_progress (h : Reachable sent first s) (more : s.tx.base ≠ s.tx.next) :
    ∃ f, s.tx.slots s.tx.base = some f ∧
      ∃ t, s.tx.acknowledge (s.rx.accept s.tx.base f).1.ack = some t ∧
        t.base ≠ s.tx.base ∧ t.slots s.tx.base = none := by
  obtain ⟨b, n, dm, am, inv⟩ := reachable_inv h
  have le := inv.tx.le
  have room := inv.tx.room
  have bn := inv.base_le
  have lt : b < s.count := by
    by_cases e : b = s.count
    · exact absurd (by rw [inv.tx.base, inv.tx.next, e]) more
    · omega
  obtain ⟨f, w⟩ := Option.isSome_iff_exists.1 (inv.front lt)
  obtain ⟨i, lo, hi, e, g⟩ := inv.tx.slots _ _ w
  have : i = b := by simp only [wire] at e; omega
  subst this
  subst g
  have reach : InReach n i := by
    have := inv.base_near
    have := inv.taken_le
    have := inv.sent_le
    exact ⟨by omega, by omega⟩
  obtain ⟨n', le', done, _, gets, only⟩ := accept_holds inv.rx reach
  have truth := (ack_truthful done).1
  have known : ∀ j, Has sent first n' (s.rx.accept (wire first i) (sent i)).1 j →
      j < s.count := fun j x => by
    rcases only j x with y | y
    · exact inv.known j y
    · omega
  obtain ⟨t, b', et, _, dt, front, iff⟩ :=
    acknowledge_holds inv.tx truth known (by omega)
  rw [inv.tx.base]
  refine ⟨_, w, t, et, ?_⟩
  have past : i < b' := by
    rcases (iff i lt).2 (.inr (ack_complete done (gets (by omega)))) with x | ⟨_, gone⟩
    · exact x
    · by_cases x : i < b'
      · exact x
      · have same : b' = i := by omega
        subst same
        have := front lt
        rw [gone] at this
        simp at this
  have := dt.le
  constructor
  · rw [dt.base]
    simp only [wire]
    omega
  · cases w' : t.slots (wire first i) with
    | none => rfl
    | some f =>
      obtain ⟨j, _, _, e', _⟩ := dt.slots _ _ w'
      simp only [wire] at e'
      omega

end Lyte
