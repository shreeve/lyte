import Lyte.Reliable

/-!
# One group

What `Lyte/OneShot.lean` needs to know about a single one-shot group, whose segments
are numbered from 0 and number at most 32,512 (`maxQueuedSegmentsPerGroup`). So few
never come around, and unlike the ordered stream a group needs no help from the
replay window to tell its own segments apart.
-/

namespace Lyte

/-- Segment `i` of a message cut into `pieces`. -/
def segment (pieces : List (List Nat)) (i : Nat) : Frame where
  last := i + 1 == pieces.length
  body := pieces.getD i []

theorem assemble_segment {pieces : List (List Nat)} {n : Nat} (le : n ≤ pieces.length) :
    assemble (segment pieces) n =
      if n = pieces.length ∧ 0 < n then ([pieces.flatten], [])
      else ([], (pieces.take n).flatten) := by
  induction n with
  | zero => simp [assemble]
  | succ n ih =>
    have before : ¬ (n = pieces.length ∧ 0 < n) := by omega
    have body : pieces.getD n [] = pieces[n] := by simp [List.getD, show n < pieces.length by omega]
    have grown : (pieces.take n).flatten ++ pieces[n] = (pieces.take (n + 1)).flatten := by
      rw [List.take_succ_eq_append_getElem (by omega), List.flatten_append,
        List.flatten_singleton]
    simp only [assemble, ih (by omega), before, ite_false, segment, body, grown]
    by_cases e : n + 1 = pieces.length
    · have : pieces ≠ [] := fun z => by simp [z] at e
      simp [e, this]
    · simp [e]

def Tx.fresh : Tx := { base := 0, next := 0, slots := fun _ => none }

def Rx.fresh : Rx := { cumulative := 65535, waiting := fun _ => none, partly := [] }

/-- One group at both ends. `cut`, `base`, and `n` count the segments cut, acknowledged
in a row, and received in a row. `rx` is what the receiver had when it closed the
group, if it has. -/
structure Peer where
  cut : Nat
  base : Nat
  n : Nat
  tx : Tx
  rx : Rx
  touched : Bool
  shut : Bool

def Peer.fresh : Peer :=
  { cut := 0, base := 0, n := 0, tx := .fresh, rx := .fresh, touched := false, shut := false }

structure Group (pieces : List (List Nat)) (g : Peer) : Prop where
  tx : TxHolds (segment pieces) 0 g.base g.cut g.tx
  front : TxHolds.Front 0 g.base g.cut g.tx
  rx : Holds (segment pieces) 0 1 g.n (g.n + 256) g.rx (assemble (segment pieces) g.n).1
  acked : ∀ i, Acked 0 g.base g.cut g.tx i → Has (segment pieces) 0 g.n g.rx i
  known : ∀ i, Has (segment pieces) 0 g.n g.rx i → i < g.cut
  cut_le : g.cut ≤ pieces.length
  whole : g.n = pieces.length → g.shut = true
  shut : g.shut = true → g.touched = true
  untouched : g.touched = false → g.rx = .fresh ∧ g.n = 0

variable {pieces : List (List Nat)} {g : Peer}

theorem Group.fresh (some : 0 < pieces.length) : Group pieces .fresh where
  tx := ⟨by simp [Peer.fresh, Tx.fresh, wire], by simp [Peer.fresh, Tx.fresh, wire],
    Nat.le_refl _, by simp [Peer.fresh], fun _ _ w => by simp [Peer.fresh, Tx.fresh] at w⟩
  front := fun lt => by simp [Peer.fresh] at lt
  rx := ⟨by simp [Peer.fresh, Rx.fresh], by simp [Peer.fresh, Rx.fresh, assemble],
    fun _ _ w => by simp [Peer.fresh, Rx.fresh] at w, Nat.le_refl _⟩
  acked := fun i a => by simp [Acked, Peer.fresh] at a
  known := fun i a => by simp [Has, Peer.fresh, Rx.fresh] at a
  cut_le := by simp [Peer.fresh]
  whole := fun e => by simp only [Peer.fresh] at e; omega
  shut := fun e => by simp [Peer.fresh] at e
  untouched := fun _ => ⟨rfl, rfl⟩

theorem Group.n_le (h : Group pieces g) : g.n ≤ g.cut := by
  by_cases z : g.n = 0
  · omega
  · have := h.known (g.n - 1) (.inl (by omega))
    omega

theorem Group.base_le (h : Group pieces g) : g.base ≤ g.n := by
  by_cases le : g.base ≤ g.n
  · exact le
  · exact absurd (h.acked g.n (.inl (by omega))) (not_has_next h.rx)

theorem Group.cutting (h : Group pieces g) (room : g.tx.span < 256)
    (more : g.cut < pieces.length) :
    Group pieces { g with cut := g.cut + 1, tx := g.tx.cut (segment pieces g.cut) } := by
  have le := h.tx.le
  have near := h.tx.room
  rw [h.tx.span] at room
  have slot : ∀ i, g.base ≤ i → i < g.cut → wire 0 i ≠ g.tx.next := by
    intro i lo hi
    rw [h.tx.next]
    simp only [wire]
    omega
  refine { h with
    tx := ⟨h.tx.base, ?_, by simp only; omega, by simp only; omega, ?_⟩
    front := ?_
    acked := ?_
    known := fun i a => by have := h.known i a; simp only; omega
    cut_le := more }
  · simp only [Tx.cut, h.tx.next, wire]; omega
  · intro s f w
    simp only [Tx.cut] at w
    split at w
    · rename_i e
      exact ⟨g.cut, le, by simp, by rw [e, h.tx.next], by simpa using w.symm⟩
    · obtain ⟨i, lo, hi, e⟩ := h.tx.slots _ _ w
      exact ⟨i, lo, by simp only; omega, e⟩
  · intro _
    simp only [Tx.cut]
    split
    · rfl
    · rename_i ne
      refine h.front ?_
      by_cases e : g.base = g.cut
      · exact absurd (by rw [h.tx.next, e]) ne
      · omega
  · rintro i (lt | ⟨lt, gone⟩)
    · exact h.acked i (.inl lt)
    · by_cases low : i < g.base
      · exact h.acked i (.inl low)
      · by_cases e : i = g.cut
        · subst e
          simp [Tx.cut, h.tx.next] at gone
        · simp only at lt
          refine h.acked i (.inr ⟨by omega, ?_⟩)
          simpa [Tx.cut, slot i (by omega) (by omega)] using gone

/-- A segment that was sent arrives at a group still open. The message comes out
exactly when the last one missing arrives. -/
theorem Group.arrive (h : Group pieces g) (few : pieces.length ≤ 32512)
    (stillOpen : g.shut = false) {i : Nat} (sent : i < g.cut) :
    ∃ n', Group pieces { g with
        n := n', rx := (g.rx.accept (wire 0 i) (segment pieces i)).1, touched := true,
        shut := decide (n' = pieces.length) } ∧
      (g.rx.accept (wire 0 i) (segment pieces i)).2.1 =
        (if n' = pieces.length then [pieces.flatten] else []) ∧
      g.n ≤ n' ∧
      (∀ j, Has (segment pieces) 0 g.n g.rx j →
        Has (segment pieces) 0 n' (g.rx.accept (wire 0 i) (segment pieces i)).1 j) ∧
      Has (segment pieces) 0 n' (g.rx.accept (wire 0 i) (segment pieces i)).1 i := by
  have cl := h.cut_le
  have nl := h.n_le
  have part : g.n ≠ pieces.length := fun e => by simp [h.whole e] at stillOpen
  have reach : InReach g.n i := ⟨by omega, by omega⟩
  obtain ⟨n', le, done, kept, gets, only⟩ := accept_holds h.rx reach
  have known : ∀ j, Has (segment pieces) 0 n'
      (g.rx.accept (wire 0 i) (segment pieces i)).1 j → j < g.cut := fun j x => by
    rcases only j x with y | y
    · exact h.known j y
    · omega
  have nl' : n' ≤ g.cut := by
    by_cases z : n' = 0
    · omega
    · have := known (n' - 1) (.inl (by omega))
      omega
  have before : (assemble (segment pieces) g.n).1 = [] := by
    rw [assemble_segment (by omega)]
    simp [part]
  have out := congrArg Prod.fst done.output
  rw [before, List.nil_append] at done
  simp only [before, List.nil_append] at out
  refine ⟨n', ?_, ?_, le, kept, gets ?_⟩
  · refine { h with
      rx := by simpa only [← out] using done
      acked := fun j a => kept j (h.acked j a)
      known := known
      whole := fun e => by simpa using e
      shut := fun _ => rfl
      untouched := fun e => by simp at e }
  · rw [out, assemble_segment (by omega)]
    by_cases e : n' = pieces.length
    · simp only [e, ite_true]
      rw [ite_eq_left ⟨trivial, by omega⟩]
    · simp [e]
  · have := h.base_le
    have := h.tx.room
    omega

theorem Group.giveUp (h : Group pieces g) (touched : g.touched = true) :
    Group pieces { g with shut := true } :=
  { h with whole := fun _ => rfl, shut := fun _ => touched }

/-- The ACK for a closed group: how far it got, and nothing past that. -/
theorem Group.last_word (h : Group pieces g) :
    Truthful (segment pieces) 0 g.n g.n g.rx { cumulative := g.rx.cumulative, bitmap := [] } :=
  ⟨h.rx.cumulative, Nat.le_refl _, fun _ m => by simp at m, fun i r => by
    rcases r with lt | ⟨_, m, _⟩
    · exact .inl lt
    · simp at m⟩

/-- An honest ACK is taken, and never retires a segment that did not arrive. -/
theorem Group.acknowledge (h : Group pieces g) (few : pieces.length ≤ 32512) {m : Nat}
    {a : Ack} (truth : Truthful (segment pieces) 0 m g.n g.rx a) :
    ∃ t b, g.tx.acknowledge a = some t ∧ Group pieces { g with tx := t, base := b } ∧
      ∀ i, i < g.cut → a.reports m i → Acked 0 b g.cut t i := by
  have cl := h.cut_le
  have bl := h.tx.le
  obtain ⟨t, b, e, _, holds, front, iff⟩ := acknowledge_holds h.tx truth h.known (by omega)
  refine ⟨t, b, e, { h with tx := holds, front := front, acked := fun i x => ?_ },
    fun i lt r => (iff i lt).2 (.inr r)⟩
  have lt : i < g.cut := by
    rcases x with lt | ⟨lt, _⟩
    · have := holds.le; simp only at lt; omega
    · exact lt
  rcases (iff i lt).1 x with y | y
  · exact h.acked i y
  · exact truth.has i y

/-- An honest ACK that reports the oldest unacknowledged segment moves the sender on. -/
theorem Group.moves (h : Group pieces g) (few : pieces.length ≤ 32512) (lt : g.base < g.cut)
    {m : Nat} {a : Ack} (truth : Truthful (segment pieces) 0 m g.n g.rx a)
    (rep : a.reports m g.base) :
    ∃ t, g.tx.acknowledge a = some t ∧ t.base ≠ g.tx.base ∧ t.slots g.tx.base = none := by
  obtain ⟨t, b, took, holds, acked⟩ := h.acknowledge few truth
  have near := h.tx.room
  have cl := h.cut_le
  have le := holds.tx.le
  simp only at le
  have past : g.base < b := by
    rcases acked _ lt rep with x | ⟨_, gone⟩
    · exact x
    · by_cases x : g.base < b
      · exact x
      · have back : b ≤ g.base := by omega
        have bl : g.base ≤ b := by
          have := holds.tx.room
          by_cases y : g.base ≤ b
          · exact y
          · have := acknowledge_holds h.tx truth h.known (by omega)
            obtain ⟨t', b', took', le', holds', _, _⟩ := this
            rw [took] at took'
            cases took'
            have e1 := holds.tx.base
            have e2 := holds'.base
            simp only [wire] at e1 e2
            have := holds'.le
            omega
        have same : b = g.base := by omega
        have := holds.front
        simp only [TxHolds.Front, same] at this
        have := this lt
        rw [gone] at this
        simp at this
  refine ⟨t, took, ?_, ?_⟩
  · rw [holds.tx.base, h.tx.base]
    simp only [wire]
    omega
  · cases w : t.slots g.tx.base with
    | none => rfl
    | some f =>
      obtain ⟨j, lo, hi, e, _⟩ := holds.tx.slots _ _ w
      rw [h.tx.base] at e
      simp only [wire] at e lo hi
      omega

/-- Every segment acknowledged means every segment received. -/
theorem Group.drained (h : Group pieces g) (empty : g.tx.base = g.tx.next)
    (all : g.cut = pieces.length) : g.n = pieces.length := by
  have same : g.base = g.cut := by
    rw [h.tx.base, h.tx.next] at empty
    have := h.tx.le
    have := h.tx.room
    simp only [wire] at empty
    omega
  have := h.base_le
  have := h.n_le
  omega

end Lyte
