import Lyte.Counter

/-!
# Receiving

`NoiseTransport.unseal` for one channel in one epoch (wire v1 never rekeys).

Authenticated encryption is assumed, not proved. A datagram opens under exactly
one counter, the one it was sealed at, and a forgery opens under none. The
attacker otherwise has full control: `Datagram.seq` may disagree with the counter
it was sealed at, and datagrams may arrive in any order, any number of times.
-/

namespace Lyte
open Tracker

structure Datagram where
  /-- The low 16 bits from the envelope, as received. -/
  seq : Nat
  /-- The counter the peer sealed it at; `none` is a forgery. -/
  sealedAt : Option Nat
  deriving Repr, DecidableEq

/-- `cipher.open` succeeds. -/
def Datagram.opens (d : Datagram) (c : Nat) : Bool := d.sealedAt == some c

/-- What the peer really sent: its `seq` is its counter's low 16 bits. -/
def genuine (c : Nat) : Datagram := { seq := c % 65536, sealedAt := some c }

inductive Result
  | accepted (counter : Nat)
  | replayed | stale | unauthentic
  deriving Repr, DecidableEq

/-- The `catch` arm of `unseal`: after eight refusals in a row, try the forward
candidates before giving up. -/
def resync (t : Tracker) (d : Datagram) (why : Result) : Result × Tracker :=
  if 8 ≤ t.failures then
    match (t.candidates d.seq).find? d.opens with
    | some c => (.accepted c, t.accept c)
    | none => (why, t.noteFailure)
  else (why, t.noteFailure)

/-- `unseal`. -/
def receive (t : Tracker) (d : Datagram) : Result × Tracker :=
  match t.extend d.seq with
  | none => resync t d .stale
  | some c =>
    match t.verdict c with
    | .replayed => (.replayed, t)
    | .stale => resync t d .stale
    | .fresh | .insideWindow =>
      if d.opens c then (.accepted c, t.accept c) else resync t d .unauthentic

/-- The counters accepted from a run of datagrams, newest first, and the tracker
left behind. -/
def receiveAll : List Datagram → List Nat × Tracker → List Nat × Tracker
  | [], s => s
  | d :: rest, (seen, t) =>
    match receive t d with
    | (.accepted c, t') => receiveAll rest (c :: seen, t')
    | (_, t') => receiveAll rest (seen, t')

theorem opens_iff {d : Datagram} {c : Nat} : d.opens c = true ↔ d.sealedAt = some c := by
  simp [Datagram.opens]

/-! ## One datagram -/

/-- What one datagram can do: be accepted at its own counter, which was never
accepted before, or leave the replay state as it was. -/
theorem receive_cases {t : Tracker} {seen : List Nat} (d : Datagram)
    (r : t.Remembers seen) :
    (∃ c, receive t d = (.accepted c, t.accept c) ∧ d.sealedAt = some c ∧ c ∉ seen ∧
      ∀ h, t.highest = some h → h < c + 64) ∨
    ((∀ c, (receive t d).1 ≠ .accepted c) ∧
      (receive t d).2.highest = t.highest ∧ (receive t d).2.window = t.window) := by
  have viaResync : ∀ why : Result, (∀ c, why ≠ .accepted c) →
      (∃ c, resync t d why = (.accepted c, t.accept c) ∧ d.sealedAt = some c ∧ c ∉ seen ∧
        ∀ h, t.highest = some h → h < c + 64) ∨
      ((∀ c, (resync t d why).1 ≠ .accepted c) ∧
        (resync t d why).2.highest = t.highest ∧
        (resync t d why).2.window = t.window) := by
    intro why no
    unfold resync
    split
    · split
      · rename_i c found
        left
        refine ⟨c, rfl, opens_iff.1 (List.find?_some found), ?_, ?_⟩
        · have mem := List.mem_of_find?_eq_some found
          unfold Remembers at r
          split at r
          · simp [r]
          · rename_i h hh
            intro m
            have := lt_of_mem_candidates hh mem
            have := r.2.1 c m
            omega
        · intro h hh
          have := lt_of_mem_candidates hh (List.mem_of_find?_eq_some found)
          omega
      · exact .inr ⟨no, rfl, rfl⟩
    · exact .inr ⟨no, rfl, rfl⟩
  unfold receive
  split
  · exact viaResync _ (by simp)
  · rename_i c _
    have near : (t.verdict c = .fresh ∨ t.verdict c = .insideWindow) →
        ∀ h, t.highest = some h → h < c + 64 := by
      intro v h hh
      simp only [verdict, hh] at v
      split at v
      · omega
      · split at v
        · simp at v
        · omega
    split
    · exact .inr ⟨by simp, rfl, rfl⟩
    · exact viaResync _ (by simp)
    · rename_i v
      split
      · rename_i o
        exact .inl ⟨c, rfl, opens_iff.1 o, not_seen_of_verdict r (.inl v), near (.inl v)⟩
      · exact viaResync _ (by simp)
    · rename_i v
      split
      · rename_i o
        exact .inl ⟨c, rfl, opens_iff.1 o, not_seen_of_verdict r (.inr v), near (.inr v)⟩
      · exact viaResync _ (by simp)

/-- A datagram is accepted only at the counter the peer sealed it at. -/
theorem accepted_is_authentic {t : Tracker} {seen : List Nat} {d : Datagram} {c : Nat}
    (r : t.Remembers seen) (a : (receive t d).1 = .accepted c) : d.sealedAt = some c := by
  rcases receive_cases d r with ⟨c', e, s, _⟩ | ⟨no, _⟩
  · rw [e] at a
    cases a
    exact s
  · exact absurd a (no c)

/-- A forgery is refused and never moves the window. -/
theorem forgery_changes_nothing {t : Tracker} {seen : List Nat} (seq : Nat)
    (r : t.Remembers seen) :
    let out := receive t { seq, sealedAt := none }
    (∀ c, out.1 ≠ .accepted c) ∧ out.2.highest = t.highest ∧ out.2.window = t.window := by
  rcases receive_cases { seq, sealedAt := none } r with ⟨_, _, s, _⟩ | h
  · simp at s
  · exact h

/-! ## Any run of datagrams -/

theorem receiveAll_invariant (ds : List Datagram) {seen : List Nat} {t : Tracker}
    (r : t.Remembers seen) (nodup : seen.Nodup) :
    (receiveAll ds (seen, t)).2.Remembers (receiveAll ds (seen, t)).1 ∧
      (receiveAll ds (seen, t)).1.Nodup := by
  induction ds generalizing seen t with
  | nil => exact ⟨r, nodup⟩
  | cons d rest ih =>
    unfold receiveAll
    rcases receive_cases d r with ⟨c, e, _, new, near⟩ | ⟨no, high, window⟩
    · rw [e]
      exact ih (accept_remembers r near) (List.nodup_cons.2 ⟨new, nodup⟩)
    · have r' : (receive t d).2.Remembers seen := by
        unfold Remembers at r ⊢
        rw [high, window]
        exact r
      split
      · rename_i c _ e
        exact absurd (by rw [e]) (no c)
      · rename_i e
        rw [e] at r'
        exact ih r' nodup

/-- **No replay.** Whatever arrives, in whatever order and however often, no
counter is accepted twice on a channel. -/
theorem no_replay (ds : List Datagram) : (receiveAll ds ([], {})).1.Nodup :=
  (receiveAll_invariant ds remembers_empty List.nodup_nil).2

/-! ## Real datagrams get through -/

/-- A datagram the peer sent is accepted the first time it arrives, if it is no
more than 63 behind the newest accepted and no more than 32,767 ahead. -/
theorem genuine_accepted {t : Tracker} {seen : List Nat} {h c : Nat}
    (r : t.Remembers seen) (hh : t.highest = some h) (new : c ∉ seen)
    (behind : h ≤ c + 63) (ahead : c ≤ h + 32767) :
    receive t (genuine c) = (.accepted c, t.accept c) := by
  have e : t.extend (genuine c).seq = some c := extend_eq hh (by omega) (by omega)
  have v := verdict_of_not_seen r new fun h' hh' => by
    rw [hh] at hh'; cases hh'; omega
  have o : (genuine c).opens c = true := opens_iff.2 rfl
  unfold receive
  rw [e]
  rcases v with v | v <;> simp [v, o]

/-- The first datagram to arrive is accepted if it is one of the channel's first
65,536. -/
theorem first_accepted {c : Nat} (small : c < 65536) :
    receive {} (genuine c) = (.accepted c, Tracker.accept {} c) := by
  have : c % 65536 = c := by omega
  simp [receive, genuine, extend, verdict, Datagram.opens, this]

/-- **Recovery.** After eight refusals in a row, a datagram the peer sent is
accepted from up to 327,680 ahead of the newest, unless it lands in the last 64
places of a wrap (`clear`). `recovery_gap` shows that exception is real. -/
theorem recovers {t : Tracker} {seen : List Nat} {h c : Nat}
    (r : t.Remembers seen) (hh : t.highest = some h) (tired : 8 ≤ t.failures)
    (ahead : h < c) (reach : c ≤ h + 327680)
    (clear : 0 < (c - h) % 65536 ∧ (c - h) % 65536 ≤ 65472) :
    receive t (genuine c) = (.accepted c, t.accept c) := by
  have new : c ∉ seen := by
    unfold Remembers at r
    rw [hh] at r
    intro m
    have := r.2.1 c m
    omega
  have o : (genuine c).opens c = true := opens_iff.2 rfl
  by_cases e : t.extend (c % 65536) = some c
  · have v : t.verdict c = .fresh := by simp [verdict, hh, ahead]
    have e' : t.extend (genuine c).seq = some c := e
    simp [receive, e', v, o]
  · have found : (t.candidates (genuine c).seq).find? (genuine c).opens = some c := by
      have mem : c ∈ t.candidates (genuine c).seq := mem_candidates hh ahead reach e
      cases f : (t.candidates (genuine c).seq).find? (genuine c).opens with
      | none => exact absurd o (by simpa using List.find?_eq_none.1 f c mem)
      | some x =>
        have := opens_iff.1 (List.find?_some f)
        simp only [genuine, Option.some.injEq] at this
        rw [this]
    have re : ∀ why, resync t (genuine c) why = (.accepted c, t.accept c) := by
      intro why
      simp [resync, tired, found]
    have wrong : ∀ x, t.extend (genuine c).seq = some x → (genuine c).opens x = false := by
      intro x hx
      cases b : (genuine c).opens x with
      | false => rfl
      | true =>
        have := opens_iff.1 b
        simp only [genuine, Option.some.injEq] at this
        subst this
        exact absurd hx e
    unfold receive
    split
    · exact re _
    · rename_i x hx
      split
      · rename_i v
        have near := extend_some hh hx
        simp only [genuine] at near
        simp only [verdict, hh] at v
        split at v
        · simp at v
        · split at v
          · simp at v
          · omega
      · exact re _
      · simp [wrong x hx, re]
      · simp [wrong x hx, re]

/-- **The gap in recovery.** A real datagram exactly one wrap past the newest is
refused as a replay however many refusals came before it, because its low 16 bits
name the newest counter. The refusal is not counted, so it does not bring recovery
closer either. The 63 places before it behave the same way wherever the matching
counter was accepted. -/
theorem recovery_gap {t : Tracker} {seen : List Nat} {h : Nat}
    (r : t.Remembers seen) (hh : t.highest = some h) :
    receive t (genuine (h + 65536)) = (.replayed, t) := by
  have e : t.extend (genuine (h + 65536)).seq = some h := by
    have := extend_eq (c := h) hh (by omega) (by omega)
    simpa [genuine] using this
  have v : t.verdict h = .replayed := by
    unfold Remembers at r
    rw [hh] at r
    have := (r.2.2 0 (by omega)).2 ⟨by omega, r.1⟩
    simp [verdict, hh, this]
  simp [receive, e, v]

end Lyte
