import Lyte.Counter

/-!
# The ordered stream

The receiving half of `ArqEndpoint` for group 0, in
`Wire/Sources/LyteWire/Arq/ArqEndpoint.swift`. The sender cuts its messages into
segments numbered 0, 1, 2, …; the wire carries only the low 16 bits. The network may
lose, repeat, and reorder them at will.

Two things are left to the caller. The sender refuses a message over the size limit,
so the receiver's poisoning is not modeled. And a segment must arrive within half the
16-bit space of the next one expected (`InReach`), or its number is ambiguous;
`Lyte/Reliable.lean` shows the transport's replay window guarantees that.
-/

namespace Lyte
open Tracker (distance)

/-- One segment's contents. `last` ends a message. -/
structure Frame where
  last : Bool
  body : List Nat
  deriving Repr, DecidableEq, Inhabited

/-- `RecvGroup`: the 16-bit number of the last in-order segment, the segments
waiting past a hole, and the message being put together. -/
structure Rx where
  cumulative : Nat
  waiting : Nat → Option Frame
  partly : List Nat

/-- One turn of the reassembly loop, for the next in-order segment. -/
def Rx.take (r : Rx) (f : Frame) : Rx × List (List Nat) :=
  let r := { r with cumulative := (r.cumulative + 1) % 65536 }
  if f.last then ({ r with partly := [] }, [r.partly ++ f.body])
  else ({ r with partly := r.partly ++ f.body }, [])

/-- The rest of the loop: keep taking while the next segment is waiting. Swift loops
until it is not; 256 turns are always enough (`drain_reaches`). -/
def Rx.drain : Nat → Rx → Rx × List (List Nat)
  | 0, r => (r, [])
  | fuel + 1, r =>
    let next := (r.cumulative + 1) % 65536
    match r.waiting next with
    | none => (r, [])
    | some f =>
      let (r, out) := { r with waiting := fun s => if s = next then none else r.waiting s }.take f
      let (r, more) := r.drain fuel
      (r, out ++ more)

inductive Arrival
  | duplicate | beyondWindow | accepted
  deriving Repr, DecidableEq

/-- `accept`: the new state, the messages completed, and the verdict. -/
def Rx.accept (r : Rx) (seq : Nat) (f : Frame) : Rx × List (List Nat) × Arrival :=
  let d := distance r.cumulative seq
  if d ≤ 0 then (r, [], .duplicate)
  else if 256 < d then (r, [], .beyondWindow)
  else if (r.waiting seq).isSome then (r, [], .duplicate)
  else if d = 1 then
    let (r, out) := r.take f
    let (r, more) := r.drain 256
    (r, out ++ more, .accepted)
  else ({ r with waiting := fun s => if s = seq then some f else r.waiting s }, [], .accepted)

/-! ## What should come out -/

/-- The messages the first `n` segments complete, and the piece left over. -/
def assemble (sent : Nat → Frame) : Nat → List (List Nat) × List Nat
  | 0 => ([], [])
  | n + 1 =>
    let (done, piece) := assemble sent n
    if (sent n).last then (done ++ [piece ++ (sent n).body], [])
    else (done, piece ++ (sent n).body)

/-- More segments only add messages at the end. -/
theorem assemble_prefix (sent : Nat → Frame) {n m : Nat} (le : n ≤ m) :
    (assemble sent n).1 <+: (assemble sent m).1 := by
  induction m with
  | zero => have : n = 0 := by omega
            subst this; exact List.prefix_rfl
  | succ m ih =>
    by_cases e : n = m + 1
    · subst e; exact List.prefix_rfl
    · refine (ih (by omega)).trans ?_
      simp only [assemble]
      split
      · exact List.prefix_append _ _
      · exact List.prefix_rfl

/-- The 16-bit number of segment `i`. -/
def wire (first i : Nat) : Nat := (first + i) % 65536

/-- The receiver has taken exactly the first `n` segments. What waits is genuine and
within the window; `edge` is 0 while the loop runs and 1 once it stops. -/
structure Holds (sent : Nat → Frame) (first edge n top : Nat) (r : Rx)
    (out : List (List Nat)) : Prop where
  cumulative : r.cumulative = (first + n + 65535) % 65536
  output : (out, r.partly) = assemble sent n
  waiting : ∀ s f, r.waiting s = some f →
    ∃ i, n + edge ≤ i ∧ i < top ∧ s = wire first i ∧ f = sent i
  top : top ≤ n + 256

variable {sent : Nat → Frame} {first n top : Nat} {r : Rx} {out : List (List Nat)}

theorem Holds.next (h : Holds sent first 0 n top r out) :
    (r.cumulative + 1) % 65536 = wire first n := by
  have := h.cumulative
  simp only [wire]
  omega

theorem take_output (h : Holds sent first 0 n top r out) :
    ((out ++ (r.take (sent n)).2), (r.take (sent n)).1.partly) = assemble sent (n + 1) := by
  have e := h.output
  simp only [assemble, ← e, Rx.take]
  split <;> simp

theorem take_waiting (f : Frame) : (r.take f).1.waiting = r.waiting := by
  simp only [Rx.take]; split <;> rfl

theorem take_cumulative (f : Frame) :
    (r.take f).1.cumulative = (r.cumulative + 1) % 65536 := by
  simp only [Rx.take]; split <;> rfl

/-- Taking segment `n` once nothing waits at its number. -/
theorem Holds.take (h : Holds sent first 0 n top r out)
    (gone : r.waiting (wire first n) = none) :
    Holds sent first 0 (n + 1) top (r.take (sent n)).1 (out ++ (r.take (sent n)).2) where
  cumulative := by
    rw [take_cumulative, h.next]
    simp only [wire]
    omega
  output := take_output h
  waiting := by
    intro s f w
    rw [take_waiting] at w
    obtain ⟨i, lo, hi, e, g⟩ := h.waiting s f w
    refine ⟨i, ?_, hi, e, g⟩
    by_cases same : i = n
    · subst same; rw [e, gone] at w; simp at w
    · omega
  top := by have := h.top; omega

/-- The loop takes a run of genuine segments and stops at the first one missing. -/
theorem drain_holds (fuel : Nat) (h : Holds sent first 0 n top r out)
    (enough : top ≤ n + fuel) (small : fuel ≤ 256) :
    ∃ n', n ≤ n' ∧ n' ≤ n + fuel ∧
      Holds sent first 1 n' top (r.drain fuel).1 (out ++ (r.drain fuel).2) ∧
      (∀ i, n' ≤ i → i < n' + 256 →
        (r.drain fuel).1.waiting (wire first i) = r.waiting (wire first i)) ∧
      ∀ i, n ≤ i → i < n' → r.waiting (wire first i) = some (sent i) := by
  induction fuel generalizing n r out with
  | zero =>
    refine ⟨n, Nat.le_refl _, by omega, ?_, fun _ _ _ => rfl, fun _ _ _ => by omega⟩
    simp only [Rx.drain, List.append_nil]
    refine ⟨h.cumulative, h.output, ?_, h.top⟩
    intro s f w
    obtain ⟨i, lo, hi, _⟩ := h.waiting s f w
    omega
  | succ fuel ih =>
    unfold Rx.drain
    simp only [h.next]
    split
    · rename_i none
      refine ⟨n, Nat.le_refl _, by omega, ?_, fun _ _ _ => rfl, fun _ _ _ => by omega⟩
      simp only [List.append_nil]
      refine ⟨h.cumulative, h.output, ?_, h.top⟩
      intro s f w
      obtain ⟨i, lo, hi, e, g⟩ := h.waiting s f w
      refine ⟨i, ?_, hi, e, g⟩
      by_cases same : i = n
      · subst same; rw [e, none] at w; simp at w
      · omega
    · rename_i f here
      have fromSent : f = sent n := by
        obtain ⟨i, lo, hi, e, g⟩ := h.waiting _ f here
        have := h.top
        have : i = n := by simp only [wire] at e; omega
        rw [g, this]
      subst fromSent
      let cleared : Rx :=
        { r with waiting := fun s => if s = wire first n then none else r.waiting s }
      have hc : Holds sent first 0 n top cleared out := by
        refine ⟨h.cumulative, h.output, ?_, h.top⟩
        intro s f w
        simp only [cleared] at w
        split at w
        · simp at w
        · exact h.waiting s f w
      have ht := hc.take (by simp [cleared])
      obtain ⟨n', le, far, done, kept, were⟩ := ih ht (by omega) (by omega)
      refine ⟨n', by omega, by omega, ?_, ?_, ?_⟩
      · simpa [cleared, List.append_assoc] using done
      · intro i lo hi
        have := kept i lo hi
        rw [take_waiting] at this
        have apart : wire first i ≠ wire first n := by simp only [wire]; omega
        simpa [cleared, apart] using this
      · intro i lo hi
        by_cases same : i = n
        · subst same; exact here
        · have := were i (by omega) hi
          rw [take_waiting] at this
          simp only [cleared] at this
          split at this
          · simp at this
          · exact this

/-! ## One arrival -/

/-- Segment `i` arrives close enough to the next one expected, `n`, for its 16-bit
number to name it: up to 32,768 behind or 32,766 ahead. -/
def InReach (n i : Nat) : Prop := n ≤ i + 32768 ∧ i ≤ n + 32766

/-- The receiver has segment `i`: taken in order, or waiting. -/
def Has (sent : Nat → Frame) (first n : Nat) (r : Rx) (i : Nat) : Prop :=
  i < n ∨ (i < n + 256 ∧ r.waiting (wire first i) = some (sent i))

theorem distance_wire {c i : Nat} (hc : c = (first + n + 65535) % 65536)
    (reach : InReach n i) : distance c (wire first i) = (i : Int) + 1 - n := by
  obtain ⟨_, _⟩ := reach
  have ahead : (wire first i + 65536 - c % 65536) % 65536 = (i + 65537 - n) % 65536 := by
    unfold wire
    omega
  unfold distance
  rw [ahead]
  dsimp only
  split <;> omega

theorem Holds.widen {edge : Nat} (h : Holds sent first edge n top r out) :
    Holds sent first edge n (n + 256) r out where
  cumulative := h.cumulative
  output := h.output
  waiting := fun s f w => by
    obtain ⟨i, lo, hi, e⟩ := h.waiting s f w
    exact ⟨i, lo, by have := h.top; omega, e⟩
  top := Nat.le_refl _

/-- A waiting segment, named by its place in the stream. -/
theorem Holds.waiting_at (h : Holds sent first 1 n (n + 256) r out) {j : Nat} {f : Frame}
    (w : r.waiting (wire first j) = some f) (lo : n ≤ j + 32768) (hi : j ≤ n + 32768) :
    n < j ∧ j < n + 256 ∧ f = sent j := by
  obtain ⟨k, _, _, e, g⟩ := h.waiting _ _ w
  have : k = j := by simp only [wire] at e; omega
  subst this
  exact ⟨by omega, by omega, g⟩

/-- Whatever genuine segment arrives, the receiver still holds exactly a prefix of
what was sent, keeps every segment it had, has the new one if it was within the
window, and gains nothing else. -/
theorem accept_holds {i : Nat} (h : Holds sent first 1 n (n + 256) r out)
    (reach : InReach n i) :
    ∃ n', n ≤ n' ∧
      Holds sent first 1 n' (n' + 256) (r.accept (wire first i) (sent i)).1
        (out ++ (r.accept (wire first i) (sent i)).2.1) ∧
      (∀ j, Has sent first n r j →
        Has sent first n' (r.accept (wire first i) (sent i)).1 j) ∧
      (i < n + 256 → Has sent first n' (r.accept (wire first i) (sent i)).1 i) ∧
      (∀ j, Has sent first n' (r.accept (wire first i) (sent i)).1 j →
        Has sent first n r j ∨ j = i) := by
  have d := distance_wire h.cumulative reach
  unfold Rx.accept
  simp only [d]
  split
  · exact ⟨n, Nat.le_refl _, by simpa using h, fun _ hj => hj, fun _ => .inl (by omega),
      fun _ hj => .inl hj⟩
  · split
    · exact ⟨n, Nat.le_refl _, by simpa using h, fun _ hj => hj, fun _ => by omega,
        fun _ hj => .inl hj⟩
    · split
      · rename_i some
        refine ⟨n, Nat.le_refl _, by simpa using h, fun _ hj => hj, fun near => ?_,
          fun _ hj => .inl hj⟩
        obtain ⟨f, w⟩ := Option.isSome_iff_exists.1 some
        obtain ⟨j, lo, hi, e, g⟩ := h.waiting _ f w
        have : j = i := by simp only [wire] at e; omega
        exact .inr ⟨near, by rw [w, g, this]⟩
      · rename_i _ _ free
        split
        · -- The next segment in order: take it and run the loop.
          have same : i = n := by omega
          subst same
          have gone : r.waiting (wire first i) = none := by simpa using free
          have loose : Holds sent first 0 i (i + 256) r out :=
            ⟨h.cumulative, h.output, fun s f w => by
              obtain ⟨j, lo, hi, e⟩ := h.waiting s f w
              exact ⟨j, by omega, hi, e⟩, h.top⟩
          obtain ⟨n', le, far, done, kept, were⟩ :=
            drain_holds 256 (loose.take gone) (by omega) (by omega)
          refine ⟨n', by omega, by simpa [List.append_assoc] using done.widen, ?_,
            fun _ => .inl (by omega), ?_⟩
          · intro j hj
            by_cases low : j < n'
            · exact .inl low
            · rcases hj with hj | ⟨near, w⟩
              · omega
              · exact .inr ⟨by omega, by
                  rw [kept j (by omega) (by omega), take_waiting]; exact w⟩
          · intro j hj
            by_cases low : j ≤ i
            · by_cases same : j = i
              · exact .inr same
              · exact .inl (.inl (by omega))
            · have w : r.waiting (wire first j) = some (sent j) := by
                by_cases took : j < n'
                · have := were j (by omega) took
                  rwa [take_waiting] at this
                · rcases hj with hj | ⟨near, w⟩
                  · omega
                  · dsimp only at w
                    rwa [kept j (by omega) (by omega), take_waiting] at w
              have far' : j ≤ i + 32768 := by
                rcases hj with hj | ⟨near, _⟩ <;> omega
              have := h.waiting_at w (by omega) far'
              exact .inl (.inr ⟨this.2.1, w⟩)
        · refine ⟨n, Nat.le_refl _, ?_, ?_, ?_, ?_⟩
          · refine ⟨h.cumulative, by simpa using h.output, ?_, h.top⟩
            intro s f w
            simp only at w
            split at w
            · rename_i e
              refine ⟨i, by omega, by omega, e, ?_⟩
              simpa using w.symm
            · exact h.waiting s f w
          · intro j hj
            by_cases low : j < n
            · exact .inl low
            rcases hj with hj | ⟨near, w⟩
            · exact .inl hj
            · refine .inr ⟨near, ?_⟩
              simp only
              split
              · rename_i e
                have : j = i := by
                  simp only [wire] at e
                  omega
                rw [this]
              · exact w
          · intro near
            exact .inr ⟨near, by simp⟩
          · intro j hj
            rcases hj with hj | ⟨near, w⟩
            · exact .inl (.inl hj)
            · by_cases same : j = i
              · exact .inr same
              · by_cases low : j < n
                · exact .inl (.inl low)
                · have apart : wire first j ≠ wire first i := by
                    simp only [wire]; omega
                  simp only [apart, ite_false] at w
                  exact .inl (.inr ⟨near, w⟩)

end Lyte
