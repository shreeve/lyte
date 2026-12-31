/-!
# Recovering the picture after a lost frame

The client from the moment a frame leaves the assembler until the renderer has it:
`ClientIdrRecovery` in `Client/Sources/LyteClientSession/ClientIdrRecovery.swift`, its
callers in `LyteUdpSessionCore.swift` and `LyteVideoPipeline.swift`,
`BoundedRendererHandoff` in `Common/Sources/LyteCore/RendererHandoffPolicy.swift`, and
the steps of `VideoRendererHandoff.swift` that drive it.

An inter frame decodes only on the frame just before it; a keyframe needs nothing. The
stream hands over every frame number once and in order, as a frame or as lost, which
`Lyte.Assembly` proves of the assembler.

The handoff runs on a queue of its own, so what the session tells it arrives later, in
the order sent. Everything else interleaves freely, and the renderer may fail, refuse, or
stall at any moment. Leaving out that no sample is taken during a flush only adds runs.
-/

namespace Lyte.Keyframe

structure Pic where
  number : Nat
  key : Bool
  deriving Repr, DecidableEq, Inhabited

/-! ## The session's gate -/

/-- An open `ClientIdrRecovery` episode. -/
structure Episode where
  irapAdmitted : Bool := false
  refused : Option Nat := none
  deriving Repr, DecidableEq, Inhabited

/-- `none` when no episode is open: nobody is asking for a keyframe. -/
abbrev Gate := Option Episode

/-- `recordDemand`. -/
def Gate.demand (g : Gate) : Gate :=
  some { irapAdmitted := false, refused := g.bind (·.refused) }

/-- `admits`. -/
def Gate.admits (g : Gate) (key : Bool) : Bool :=
  key || match g with
    | none => true
    | some e => e.irapAdmitted

/-- `admit`; `admits` is its answer. -/
def Gate.admit (g : Gate) (f : Pic) : Gate :=
  g.map fun e =>
    if f.key then { irapAdmitted := true, refused := none }
    else if e.irapAdmitted then e
    else { e with refused := some f.number }

/-- `noteUsableIrapAccepted`: the gate after it, and the refused frame it returns. -/
def Gate.accept (g : Gate) : Gate × Option Nat :=
  match g with
  | none => (none, none)
  | some e =>
    match e.refused with
    | none => (none, none)
    | some n => (some { irapAdmitted := false, refused := some n }, some n)

/-! ## The handoff -/

/-- `BoundedRendererHandoff`. -/
structure Handoff where
  awaiting : Bool := false
  pending : Bool := false
  entries : List Pic := []
  deriving Repr, DecidableEq, Inhabited

/-- `failEpisode`, and whether it asks for a recovery. -/
def Handoff.fail (h : Handoff) : Handoff × Bool :=
  ({ awaiting := true, pending := false, entries := [] }, !h.awaiting || h.pending)

/-- `offer`: the handoff after it, whether it took the frame, and whether it asks for a
recovery. `expired` says the oldest entry is past its deadline. -/
def Handoff.offer (h : Handoff) (capacity : Nat) (expired : Bool) (f : Pic) :
    Handoff × Bool × Bool :=
  if h.awaiting && !h.pending then
    if f.key then ({ h with pending := true, entries := h.entries ++ [f] }, true, false)
    else (h, false, false)
  else if capacity ≤ h.entries.length || (expired && !h.entries.isEmpty) then
    if f.key then ({ h with entries := [f] }, true, false)
    else (h.fail.1, false, h.fail.2)
  else ({ h with entries := h.entries ++ [f] }, true, false)

/-- `noteRandomAccessEnqueued`. -/
def Handoff.enqueued (h : Handoff) : Handoff :=
  if h.awaiting && h.pending then { h with awaiting := false, pending := false } else h

/-! ## The whole client -/

/-- What the session sends to the handoff's queue. -/
inductive Msg
  | frame (f : Pic)
  | damage
  deriving Repr, DecidableEq, Inhabited

structure Sys where
  gate : Gate := none
  /-- The number of the next frame in the stream. -/
  next : Nat := 0
  /-- A keyframe has been seen: until then nothing can be built for the renderer. -/
  primed : Bool := false
  /-- A lost frame's demand is recorded and its message is not yet sent. -/
  owed : Bool := false
  /-- The same for demands from other threads. -/
  floating : Nat := 0
  inbox : List Msg := []
  hand : Handoff := {}
  /-- The last frame the renderer was given since its last flush. -/
  shown : Option Nat := none
  /-- An inter frame was given to the renderer without the frame before it. -/
  torn : Bool := false
  deriving Repr, DecidableEq, Inhabited

/-- `process` for a recovery the handoff itself asks for: it flushes the renderer and
tells the session. -/
def Sys.request (s : Sys) (asks : Bool) : Sys :=
  if asks then { s with shown := none, gate := s.gate.demand } else s

/-- A frame lost for good, or one that cannot be built: `beginVideoRecovery` up to its
message. -/
def Sys.lose (s : Sys) : Sys :=
  { s with gate := s.gate.demand, owed := true, next := s.next + 1 }

/-- The next frame of the stream arrives whole. -/
def Sys.arrive (s : Sys) (key : Bool) : Sys :=
  let f : Pic := { number := s.next, key }
  if !key && !s.primed then s.lose
  else { s with
    gate := s.gate.admit f
    next := s.next + 1
    primed := true
    inbox := if s.gate.admits key then s.inbox ++ [.frame f] else s.inbox }

/-- `accept` for the head of the queue. `trip` says the renderer had failed or the frame
is far too late, which voids the episode first. -/
def Sys.takeFrame (s : Sys) (capacity : Nat) (trip expired : Bool) (f : Pic)
    (rest : List Msg) : Sys :=
  let s := { s with inbox := rest }
  let s := if trip then
      let asks := s.hand.fail.2
      { s with
        hand := s.hand.fail.1
        shown := if asks then none else s.shown
        gate := if asks && !f.key then s.gate.demand else s.gate }
    else s
  let r := s.hand.offer capacity expired f
  { s with hand := r.1 }.request r.2.2

/-- `beginRecovery` on the handoff's queue, with `ensureVideoRecoveryOpen`. -/
def Sys.takeDamage (s : Sys) (rest : List Msg) : Sys :=
  let asks := s.hand.fail.2
  { s with
    inbox := rest
    hand := s.hand.fail.1
    shown := if asks then none else s.shown
    gate := if asks && s.gate.isNone then s.gate.demand else s.gate }

/-- `drainReady` hands the oldest entry to the renderer. -/
def Sys.give (s : Sys) (f : Pic) (rest : List Pic) : Sys :=
  let closes := s.hand.awaiting && s.hand.pending && f.key
  let hand := { s.hand with entries := rest }
  { s with
    hand := if f.key then hand.enqueued else hand
    shown := some f.number
    torn := s.torn || (!f.key && s.shown != some (f.number - 1)) || (!f.key && f.number == 0)
    gate := if closes then s.gate.accept.1 else s.gate
    floating := if closes && s.gate.accept.2.isSome then s.floating + 1 else s.floating }

/-- The renderer failed, a frame failed to decode, or an entry outstayed its deadline. -/
def Sys.breakDown (s : Sys) : Sys :=
  { s with hand := s.hand.fail.1 }.request s.hand.fail.2

inductive Step (s : Sys) : Sys → Prop
  | arrive (key : Bool) (h : s.owed = false) : Step s (s.arrive key)
  | lose (h : s.owed = false) : Step s s.lose
  | tell (h : s.owed = true) :
    Step s { s with owed := false, inbox := s.inbox ++ [.damage] }
  | demand : Step s { s with gate := s.gate.demand, floating := s.floating + 1 }
  | tellLate (n : Nat) (h : s.floating = n + 1) :
    Step s { s with floating := n, inbox := s.inbox ++ [.damage] }
  | takeFrame (capacity : Nat) (trip expired : Bool) (f : Pic) (rest : List Msg)
    (h : s.inbox = .frame f :: rest) : Step s (s.takeFrame capacity trip expired f rest)
  | takeDamage (rest : List Msg) (h : s.inbox = .damage :: rest) : Step s (s.takeDamage rest)
  | give (f : Pic) (rest : List Pic) (h : s.hand.entries = f :: rest) : Step s (s.give f rest)
  | breakDown : Step s s.breakDown

inductive Reachable : Sys → Prop
  | start : Reachable {}
  | step {s s' : Sys} : Reachable s → Step s s' → Reachable s'

/-! ## What the handoff's queue will make of the renderer -/

/-- The end of the chain: nothing yet, shut until a keyframe, or at a frame. -/
inductive Tip
  | blank
  | shut
  | at (n : Nat)
  deriving DecidableEq

/-- The tip after one more message; `none` if it tears the chain. -/
def Tip.after : Tip → Msg → Option Tip
  | _, .damage => some .shut
  | t, .frame f =>
    if f.key then some (.at f.number)
    else match t with
      | .blank => none
      | .shut => some .shut
      | .at m => if f.number = m + 1 then some (.at f.number) else none

def Tip.walk : Tip → List Msg → Option Tip
  | t, [] => some t
  | t, m :: rest => (t.after m).bind (·.walk rest)

/-- Where the renderer and the gate stand, before the entries. -/
def Sys.base (s : Sys) : Tip :=
  if s.hand.awaiting then .shut
  else match s.shown with
    | none => .blank
    | some n => .at n

def Sys.waiting (s : Sys) : List Msg := s.hand.entries.map .frame ++ s.inbox

theorem Tip.walk_append (t : Tip) (a b : List Msg) :
    t.walk (a ++ b) = (t.walk a).bind (·.walk b) := by
  induction a generalizing t with
  | nil => simp [Tip.walk]
  | cons m a ih =>
    simp only [List.cons_append, Tip.walk]
    cases t.after m with
    | none => rfl
    | some u => simp [ih]

/-- Voiding the episode never tears the chain: the rest either ends the same or shut. -/
theorem Tip.walk_shut (t u : Tip) (l : List Msg) (h : t.walk l = some u) :
    Tip.shut.walk l = some u ∨ Tip.shut.walk l = some .shut := by
  induction l generalizing t with
  | nil => exact .inr rfl
  | cons m l ih =>
    simp only [Tip.walk] at h ⊢
    cases m with
    | damage => simp only [Tip.after, Option.bind_some] at h ⊢; exact .inl h
    | frame f =>
      by_cases k : f.key = true
      · simp only [Tip.after, k, ite_true, Option.bind_some] at h ⊢; exact .inl h
      · simp only [Tip.after, k] at h ⊢
        cases t with
        | blank => simp at h
        | shut => simpa using ih _ (by simpa using h)
        | «at» n =>
          by_cases e : f.number = n + 1
          · simpa using ih _ (by simpa [e] using h)
          · simp [e] at h

/-! ## The invariant -/

/-- With no frame refused behind it, the chain ends at the newest frame, or is shut, or a
message that shuts it is on its way. -/
def Current (s : Sys) (t : Tip) : Prop :=
  t = .shut ∨ s.owed = true ∨ ∃ n, t = .at n ∧ n + 1 = s.next

structure Inv (s : Sys) : Prop where
  whole : s.torn = false
  /-- While awaiting, the entries are a pending keyframe and what follows it. -/
  head : s.hand.awaiting = true →
    (s.hand.pending = true ∧ ∃ f rest, s.hand.entries = f :: rest ∧ f.key = true) ∨
    (s.hand.pending = false ∧ s.hand.entries = [])
  calm : s.hand.awaiting = false → s.hand.pending = false
  walks : ∃ t, s.base.walk s.waiting = some t ∧
    (s.primed = true → (∀ e, s.gate = some e → e.refused = none) → Current s t)
  passed : ∀ e, s.gate = some e → e.irapAdmitted = true → e.refused = none
  /-- Before the first keyframe nothing was sent but damage, and the loss was noticed. -/
  early : s.primed = false → s.shown = none ∧ s.hand.entries = [] ∧
    (∀ m ∈ s.inbox, m = .damage) ∧ (s.next = 0 ∨ s.gate ≠ none)
  /-- A handoff waiting for a keyframe it does not hold has the session asking. -/
  asked : s.hand.awaiting = true → s.hand.pending = false → s.gate ≠ none
  /-- An open episode has the handoff waiting, or about to: the keyframe that ends the
  wait ends the episode. -/
  told : s.gate ≠ none → s.hand.awaiting = true ∨ 0 < s.floating ∨ s.owed = true ∨
    .damage ∈ s.inbox

theorem Gate.demand_ne (g : Gate) : g.demand ≠ none := by simp [Gate.demand]

theorem Gate.demand_refused {g : Gate} (h : ∀ e, g.demand = some e → e.refused = none) :
    ∀ e, g = some e → e.refused = none := by
  intro e he
  subst he
  simpa [Gate.demand] using h

theorem Gate.demand_passed (g : Gate) :
    ∀ e, g.demand = some e → e.irapAdmitted = true → e.refused = none := by
  intro e he
  simp only [Gate.demand, Option.some.injEq] at he
  subst he
  simp

theorem Gate.admit_ne {g : Gate} {f : Pic} : g.admit f ≠ none ↔ g ≠ none := by
  cases g <;> simp [Gate.admit]

theorem walk_damage {t u : Tip} {l : List Msg} (h : t.walk l = some u) :
    t.walk (l ++ [.damage]) = some .shut := by
  rw [Tip.walk_append, h]; rfl

/-- Voiding the episode in front of `rest` leaves a chain as good as before. -/
theorem void {s : Sys} {t u : Tip} {rest : List Msg} (w : Tip.walk t rest = some u)
    (c : s.primed = true → (∀ e, s.gate = some e → e.refused = none) → Current s u) :
    ∃ t, Tip.walk .shut rest = some t ∧
      (s.primed = true → (∀ e, s.gate = some e → e.refused = none) → Current s t) := by
  rcases Tip.walk_shut t u rest w with e | e
  · exact ⟨u, e, c⟩
  · exact ⟨.shut, e, fun _ _ => .inl rfl⟩

/-- `walks`, cut where the entries end. -/
theorem Inv.split {s : Sys} (h : Inv s) : ∃ v t, s.base.walk (s.hand.entries.map .frame) = some v ∧
    v.walk s.inbox = some t ∧
    (s.primed = true → (∀ e, s.gate = some e → e.refused = none) → Current s t) := by
  obtain ⟨t, w, c⟩ := h.walks
  rw [Sys.waiting, Tip.walk_append] at w
  cases e : s.base.walk (s.hand.entries.map .frame) with
  | none => simp [e] at w
  | some v => exact ⟨v, t, rfl, by simpa [e] using w, c⟩

/-- A handoff that does not ask was already waiting with nothing in hand. -/
theorem Inv.idle {s : Sys} (h : Inv s) (q : s.hand.fail.2 = false) :
    s.hand.awaiting = true ∧ s.hand.pending = false ∧ s.hand.entries = [] ∧
      s.hand.fail.1 = s.hand := by
  simp only [Handoff.fail, Bool.or_eq_false_iff, Bool.not_eq_false'] at q
  rcases h.head q.1 with ⟨p, _⟩ | ⟨p, e⟩
  · rw [q.2] at p; cases p
  · refine ⟨q.1, p, e, ?_⟩
    cases hh : s.hand with
    | mk a b c => rw [hh] at q p e; simp_all [Handoff.fail]

theorem Handoff.fails {h : Handoff} (q : h.fail.2 = true) :
    h.awaiting = false ∨ h.pending = true := by simpa [Handoff.fail] using q

/-- The state after the handoff has voided everything and the session was told. -/
def Sys.voided (s : Sys) (inbox : List Msg) (gate : Gate) : Sys :=
  { s with
    inbox, gate
    hand := { awaiting := true, pending := false, entries := [] }
    shown := none }

theorem Inv.voided {s : Sys} (h : Inv s) {rest : List Msg} {g : Gate}
    (sub : ∀ m ∈ rest, m ∈ s.inbox) (ne : g ≠ none)
    (passed : ∀ e, g = some e → e.irapAdmitted = true → e.refused = none)
    (w : ∃ t, Tip.walk .shut rest = some t ∧
      (s.primed = true → (∀ e, g = some e → e.refused = none) → Current s t)) :
    Inv (s.voided rest g) where
  whole := h.whole
  head := fun _ => .inr ⟨rfl, rfl⟩
  calm := fun a => by simp [Sys.voided] at a
  walks := by
    obtain ⟨t, w, c⟩ := w
    exact ⟨t, by simpa [Sys.voided, Sys.base, Sys.waiting] using w, c⟩
  passed := passed
  early := fun p => ⟨rfl, rfl, fun m hm => (h.early p).2.2.1 m (sub m hm), .inr ne⟩
  asked := fun _ _ => ne
  told := fun _ => .inl rfl

theorem inv_start : Inv {} where
  whole := rfl
  head := fun a => by simp at a
  calm := fun _ => rfl
  walks := ⟨.blank, rfl, fun p => by simp at p⟩
  passed := fun e he => by simp at he
  early := fun _ => ⟨rfl, rfl, by simp, .inl rfl⟩
  asked := fun a => by simp at a
  told := fun a => by simp at a

theorem inv_breakDown {s : Sys} (h : Inv s) : Inv s.breakDown := by
  cases q : s.hand.fail.2 with
  | false =>
    have := (h.idle q).2.2.2
    simpa [Sys.breakDown, Sys.request, q, this] using h
  | true =>
    obtain ⟨v, t, _, w, c⟩ := h.split
    have := h.voided (rest := s.inbox) (g := s.gate.demand) (fun _ m => m)
      (Gate.demand_ne _) (Gate.demand_passed _) (by
        obtain ⟨t, w, c⟩ := void w c
        exact ⟨t, w, fun p r => c p (Gate.demand_refused r)⟩)
    simpa [Sys.breakDown, Sys.request, Handoff.fails q, Sys.voided, Handoff.fail] using this

theorem inv_takeDamage {s : Sys} {rest : List Msg} (h : Inv s)
    (eq : s.inbox = .damage :: rest) : Inv (s.takeDamage rest) := by
  obtain ⟨v, t, _, w, c⟩ := h.split
  have w : Tip.walk .shut rest = some t := by simpa [eq, Tip.walk, Tip.after] using w
  cases q : s.hand.fail.2 with
  | true =>
    cases g : s.gate with
    | none =>
      have := h.voided (rest := rest) (g := s.gate.demand) (by simp [eq]; intro m a; exact .inr a)
        (Gate.demand_ne _) (Gate.demand_passed _)
        ⟨t, w, fun p r => c p (Gate.demand_refused r)⟩
      simpa [Sys.takeDamage, Handoff.fails q, Sys.voided, Handoff.fail, g] using this
    | some e =>
      have := h.voided (rest := rest) (g := s.gate) (by simp [eq]; intro m a; exact .inr a)
        (by simp [g]) h.passed ⟨t, w, c⟩
      simpa [Sys.takeDamage, Handoff.fails q, Sys.voided, Handoff.fail, g] using this
  | false =>
    obtain ⟨a, b, e, same⟩ := h.idle q
    have ne := h.asked a b
    simp only [Sys.takeDamage, q, same]
    refine ⟨h.whole, h.head, h.calm, ⟨t, ?_, c⟩, h.passed, fun p => ?_, h.asked, fun _ => .inl a⟩
    · simpa [Sys.base, Sys.waiting, a, e] using w
    · have := h.early p
      exact ⟨this.1, this.2.1, fun m hm => this.2.2.1 m (by simp [eq, hm]), this.2.2.2⟩

/-- Past a keyframe the chain does not depend on what came before. -/
theorem walk_key {t u : Tip} {f : Pic} {rest : List Msg} (k : f.key = true) :
    Tip.walk t (.frame f :: rest) = Tip.walk u (.frame f :: rest) := by
  simp [Tip.walk, Tip.after, k]

theorem walk_tail {t u : Tip} {m : Msg} {rest : List Msg}
    (w : Tip.walk t (m :: rest) = some u) : ∃ v, Tip.walk v rest = some u := by
  simp only [Tip.walk] at w
  cases e : t.after m with
  | none => simp [e] at w
  | some v => exact ⟨v, by simpa [e] using w⟩

/-- The handoff takes a keyframe with nothing else in hand. -/
theorem Inv.fresh {s : Sys} {f : Pic} {rest : List Msg} (h : Inv s)
    (eq : s.inbox = .frame f :: rest) (k : f.key = true) (awaiting : Bool)
    (shown : Option Nat) (still : s.hand.awaiting = true → awaiting = true) :
    Inv { s with
      inbox := rest, shown
      hand := { awaiting, pending := awaiting, entries := [f] } } := by
  have primed : s.primed = true := by
    cases p : s.primed with
    | true => rfl
    | false => have := (h.early p).2.2.1 (.frame f) (by simp [eq]); simp at this
  obtain ⟨v, t, _, w, c⟩ := h.split
  refine ⟨h.whole, fun a => ?_, fun a => a, ⟨t, ?_, c⟩, h.passed, fun p => ?_,
    fun a b => ?_, fun g => ?_⟩
  · exact .inl ⟨a, f, [], rfl, k⟩
  · rw [eq] at w
    simpa [Sys.waiting] using (walk_key k).trans w
  · simp [primed] at p
  · simp only at a b; rw [a] at b; cases b
  · rcases h.told g with a | a | a | a
    · exact .inl (still a)
    · exact .inr (.inl a)
    · exact .inr (.inr (.inl a))
    · exact .inr (.inr (.inr (by simpa [eq] using a)))

theorem inv_takeFrame {s : Sys} {capacity : Nat} {trip expired : Bool} {f : Pic}
    {rest : List Msg} (h : Inv s) (eq : s.inbox = .frame f :: rest) :
    Inv (s.takeFrame capacity trip expired f rest) := by
  obtain ⟨v, t, wv, w, c⟩ := h.split
  have sub : ∀ m ∈ rest, m ∈ s.inbox := by simp [eq]; intro m a; exact .inr a
  -- The frame is dropped by a handoff that voids its episode and says so.
  have dropped : Inv (s.voided rest s.gate.demand) := by
    obtain ⟨u, w⟩ := walk_tail (eq ▸ w)
    exact h.voided sub (Gate.demand_ne _) (Gate.demand_passed _) (by
      obtain ⟨t, w, c⟩ := void w c
      exact ⟨t, w, fun p r => c p (Gate.demand_refused r)⟩)
  -- The frame is dropped by a handoff already waiting for a keyframe.
  have ignored : s.hand.awaiting = true → s.hand.pending = false → f.key = false →
      Inv { s with inbox := rest } := by
    intro a b k
    rcases h.head a with ⟨p, _⟩ | ⟨_, e⟩
    · rw [b] at p; cases p
    refine ⟨h.whole, h.head, h.calm, ⟨t, ?_, c⟩, h.passed, fun p => ?_, h.asked, fun _ => .inl a⟩
    · have : v = .shut := by simpa [e, Tip.walk, Sys.base, a] using wv.symm
      rw [this, eq] at w
      simpa [Sys.base, Sys.waiting, a, e, Tip.walk, Tip.after, k] using w
    · have := h.early p
      exact ⟨this.1, this.2.1, fun m hm => this.2.2.1 m (sub m hm), this.2.2.2⟩
  cases trip with
  | true =>
    cases k : f.key with
    | true =>
      have := h.fresh eq k true (if s.hand.fail.2 then none else s.shown) (fun _ => rfl)
      simpa [Sys.takeFrame, Handoff.offer, Handoff.fail, Sys.request, k] using this
    | false =>
      cases q : s.hand.fail.2 with
      | true =>
        simpa [Sys.takeFrame, Handoff.offer, Sys.request, k, Handoff.fails q, Sys.voided, Handoff.fail]
          using dropped
      | false =>
        obtain ⟨a, b, e, same⟩ := h.idle q
        simpa [Sys.takeFrame, Handoff.offer, Sys.request, k, q, same, a, b]
          using ignored a b k
  | false =>
    by_cases wait : s.hand.awaiting = true ∧ s.hand.pending = false
    · obtain ⟨a, b⟩ := wait
      rcases h.head a with ⟨p, _⟩ | ⟨_, e⟩
      · rw [b] at p; cases p
      cases k : f.key with
      | true =>
        have := h.fresh eq k true s.shown (fun _ => rfl)
        simpa [Sys.takeFrame, Handoff.offer, Sys.request, k, a, b, e] using this
      | false =>
        simpa [Sys.takeFrame, Handoff.offer, Sys.request, k, a, b] using ignored a b k
    · have asks : s.hand.fail.2 = true := by
        simp only [Handoff.fail]
        cases a : s.hand.awaiting <;> cases b : s.hand.pending <;> simp_all
      have go : (s.hand.awaiting && !s.hand.pending) = false := by
        cases a : s.hand.awaiting <;> cases b : s.hand.pending <;> simp_all
      have same : s.hand.pending = s.hand.awaiting := by
        cases a : s.hand.awaiting with
        | false => exact h.calm a
        | true => cases b : s.hand.pending <;> simp_all
      by_cases full : (capacity ≤ s.hand.entries.length ∨
          (expired = true ∧ s.hand.entries ≠ []))
      · cases k : f.key with
        | true =>
          have := h.fresh eq k s.hand.awaiting s.shown id
          simpa [Sys.takeFrame, Handoff.offer, Sys.request, k, go, full, same] using this
        | false =>
          have full' : (decide (capacity ≤ s.hand.entries.length) ||
              (expired && !s.hand.entries.isEmpty)) = true := by simpa using full
          simp only [Sys.takeFrame, Handoff.offer, Bool.false_eq_true, ↓reduceIte, go, full', k]
          simpa [Sys.request, Sys.voided, Handoff.fail, Handoff.fails asks] using dropped
      · have primed : s.primed = true := by
          cases p : s.primed with
          | true => rfl
          | false => have := (h.early p).2.2.1 (.frame f) (by simp [eq]); simp at this
        have : Inv { s with
            inbox := rest, hand := { s.hand with entries := s.hand.entries ++ [f] } } := by
          refine ⟨h.whole, fun a => ?_, h.calm, ?_, h.passed, fun p => ?_, h.asked, fun g => ?_⟩
          · rcases h.head a with ⟨p, g, r, e, k⟩ | ⟨p, _⟩
            · exact .inl ⟨p, g, r ++ [f], by simp [e], k⟩
            · exact absurd ⟨a, p⟩ wait
          · obtain ⟨t, w, c⟩ := h.walks
            exact ⟨t, by simpa [Sys.waiting, Sys.base, eq] using w, c⟩
          · simp [primed] at p
          · rcases h.told g with a | a | a | a
            · exact .inl a
            · exact .inr (.inl a)
            · exact .inr (.inr (.inl a))
            · exact .inr (.inr (.inr (by simpa [eq] using a)))
        have full' : (decide (capacity ≤ s.hand.entries.length) ||
            (expired && !s.hand.entries.isEmpty)) = false := by
          rw [Bool.eq_false_iff]; simpa using full
        simp only [Sys.takeFrame, Handoff.offer, Bool.false_eq_true, ↓reduceIte, go, full']
        simpa [Sys.request] using this

theorem inv_give {s : Sys} {f : Pic} {rest : List Pic} (h : Inv s)
    (eq : s.hand.entries = f :: rest) : Inv (s.give f rest) := by
  have primed : s.primed = true := by
    cases p : s.primed with
    | true => rfl
    | false => have := (h.early p).2.1; simp [eq] at this
  obtain ⟨t, w, c⟩ := h.walks
  simp only [Sys.waiting, eq, List.map_cons, List.cons_append] at w
  cases k : f.key with
  | true =>
    have w' : (Tip.at f.number).walk (rest.map .frame ++ s.inbox) = some t := by
      simpa [Tip.walk, Tip.after, k] using w
    cases a : s.hand.awaiting with
    | false =>
      have b := h.calm a
      simp only [Sys.give, k, a, b, Handoff.enqueued]
      refine ⟨by simp [h.whole], fun x => ?_, fun _ => rfl, ⟨t, ?_, c⟩, h.passed, fun p => ?_,
        fun x => ?_, fun g => ?_⟩
      · simp at x
      · simpa [Sys.base, Sys.waiting] using w'
      · simp [primed] at p
      · simp at x
      · have := h.told g; simp [a] at this ⊢; exact this
    | true =>
      have b : s.hand.pending = true := by
        rcases h.head a with ⟨p, _⟩ | ⟨_, e⟩
        · exact p
        · simp [eq] at e
      simp only [Sys.give, k, a, b, Handoff.enqueued]
      cases g : s.gate with
      | none =>
        refine ⟨by simp [h.whole], fun x => ?_, fun _ => rfl, ⟨t, ?_, fun p _ => c p (by simp [g])⟩,
          fun e x => ?_, fun p => ?_, fun x => ?_, fun x => ?_⟩
        · simp at x
        · simpa [Sys.base, Sys.waiting] using w'
        · simp [Gate.accept] at x
        · simp [primed] at p
        · simp at x
        · simp [Gate.accept] at x
      | some e =>
        cases r : e.refused with
        | none =>
          refine ⟨by simp [h.whole], fun x => ?_, fun _ => rfl,
            ⟨t, ?_, fun p _ => c p (by simp [g, r])⟩,
            fun e x => ?_, fun p => ?_, fun x => ?_, fun x => ?_⟩
          · simp at x
          · simpa [Sys.base, Sys.waiting] using w'
          · simp [Gate.accept, r] at x
          · simp [primed] at p
          · simp at x
          · simp [Gate.accept, r] at x
        | some n =>
          refine ⟨by simp [h.whole], fun x => ?_, fun _ => rfl,
            ⟨t, ?_, fun _ q => ?_⟩, fun e x y => ?_, fun p => ?_, fun x => ?_, fun _ => ?_⟩
          · simp at x
          · simpa [Sys.base, Sys.waiting] using w'
          · have := q { irapAdmitted := false, refused := some n } (by simp [Gate.accept, r])
            simp at this
          · simp only [Gate.accept, r, ite_true, Bool.and_self, Option.some.injEq] at x
            subst x; simp at y
          · simp [primed] at p
          · simp at x
          · simp [Gate.accept, r]
  | false =>
    have a : s.hand.awaiting = false := by
      cases a : s.hand.awaiting with
      | false => rfl
      | true =>
        rcases h.head a with ⟨_, g, r, e, k'⟩ | ⟨_, e⟩
        · rw [eq] at e; cases e; rw [k] at k'; cases k'
        · simp [eq] at e
    have b := h.calm a
    -- The renderer holds the frame just before this one.
    have follows : ∃ m, s.shown = some m ∧ f.number = m + 1 := by
      cases sh : s.shown with
      | none => simp [Sys.base, a, sh, Tip.walk, Tip.after, k] at w
      | some m =>
        refine ⟨m, rfl, ?_⟩
        by_cases e : f.number = m + 1
        · exact e
        · simp [Sys.base, a, sh, Tip.walk, Tip.after, k, e] at w
    obtain ⟨m, sh, e⟩ := follows
    simp only [Sys.give, k, a, b]
    refine ⟨by simp [h.whole, sh, e], fun x => ?_, fun _ => ?_, ⟨t, ?_, c⟩, h.passed,
      fun p => ?_, fun x => ?_, fun g => ?_⟩
    · simp at x
    · simp
    · simpa [Sys.base, Sys.waiting, a, sh, Tip.walk, Tip.after, k, e] using w
    · simp [primed] at p
    · simp at x
    · have := h.told g; simp [a] at this ⊢; exact this

theorem inv_lose {s : Sys} (h : Inv s) : Inv s.lose := by
  obtain ⟨t, w, _⟩ := h.walks
  exact ⟨h.whole, h.head, h.calm, ⟨t, w, fun _ _ => .inr (.inl rfl)⟩, Gate.demand_passed _,
    fun p => ⟨(h.early p).1, (h.early p).2.1, (h.early p).2.2.1, .inr (Gate.demand_ne _)⟩,
    fun _ _ => Gate.demand_ne _, fun _ => .inr (.inr (.inl rfl))⟩

theorem inv_arrive {s : Sys} {key : Bool} (h : Inv s) (own : s.owed = false) :
    Inv (s.arrive key) := by
  unfold Sys.arrive
  by_cases blind : (!key && !s.primed) = true
  · simpa [blind] using inv_lose h
  simp only [blind, Bool.false_eq_true, ite_false]
  obtain ⟨t, w, c⟩ := h.walks
  have told : s.gate ≠ none → ∀ l, s.hand.awaiting = true ∨ 0 < s.floating ∨ s.owed = true ∨
      Msg.damage ∈ s.inbox ++ l := fun g l => by
    rcases h.told g with a | a | a | a
    · exact .inl a
    · exact .inr (.inl a)
    · exact .inr (.inr (.inl a))
    · exact .inr (.inr (.inr (by simp [a])))
  cases key with
  | true =>
    refine ⟨h.whole, h.head, h.calm, ⟨.at s.next, ?_, fun _ _ => .inr (.inr ⟨_, rfl, rfl⟩)⟩,
      fun e x _ => ?_, fun p => ?_, fun a b => Gate.admit_ne.2 (h.asked a b),
      fun g => by simpa [Gate.admits] using told (Gate.admit_ne.1 g) []⟩
    · have : s.base.walk (s.waiting ++ [.frame ⟨s.next, true⟩]) = some (.at s.next) := by
        rw [Tip.walk_append, w]; simp [Tip.walk, Tip.after]
      simpa [Sys.waiting, Sys.base, Gate.admits] using this
    · simp only [Gate.admit, ite_true, Option.map_eq_some_iff] at x
      obtain ⟨_, _, rfl⟩ := x; rfl
    · simp at p
  | false =>
    have primed : s.primed = true := by simpa using blind
    by_cases ok : s.gate.admits false = true
    · have clean : ∀ e, s.gate = some e → e.refused = none := fun e x =>
        h.passed e x (by simpa [Gate.admits, x] using ok)
      have keeps : s.gate.admit ⟨s.next, false⟩ = s.gate := by
        cases g : s.gate with
        | none => rfl
        | some e =>
          have : e.irapAdmitted = true := by simpa [Gate.admits, g] using ok
          simp [Gate.admit, this]
      simp only [ok, ite_true, keeps]
      refine ⟨h.whole, h.head, h.calm, ?_, h.passed, fun p => by simp at p, h.asked,
        fun g => told g _⟩
      rcases c primed clean with e | e | ⟨n, e, next⟩
      · refine ⟨.shut, ?_, fun _ _ => .inl rfl⟩
        have : s.base.walk (s.waiting ++ [.frame ⟨s.next, false⟩]) = some .shut := by
          rw [Tip.walk_append, w]; simp [Tip.walk, Tip.after, e]
        simpa [Sys.waiting, Sys.base] using this
      · rw [own] at e; cases e
      · refine ⟨.at s.next, ?_, fun _ _ => .inr (.inr ⟨_, rfl, rfl⟩)⟩
        have : s.base.walk (s.waiting ++ [.frame ⟨s.next, false⟩]) = some (.at s.next) := by
          rw [Tip.walk_append, w]; simp [Tip.walk, Tip.after, e, ← next]
        simpa [Sys.waiting, Sys.base] using this
    · cases g : s.gate with
      | none => simp [Gate.admits, g] at ok
      | some e =>
        have shut : e.irapAdmitted = false := by simpa [Gate.admits, g] using ok
        rw [g] at ok
        simp only [ok, Bool.false_eq_true, ite_false]
        refine ⟨h.whole, h.head, h.calm, ⟨t, w, fun _ q => ?_⟩, fun e' x y => ?_,
          fun p => by simp at p, fun _ _ => by simp [Gate.admit],
          fun _ => by simpa using told (by simp [g]) []⟩
        · have := q { e with refused := some s.next } (by simp [Gate.admit, shut])
          simp at this
        · simp only [Gate.admit, Option.map_some, shut, Option.some.injEq] at x
          subst x; simp at y

theorem inv_tell {s : Sys} (h : Inv s) (n : Nat) (owed : Bool) :
    Inv { s with owed, floating := n, inbox := s.inbox ++ [.damage] } := by
  obtain ⟨t, w, _⟩ := h.walks
  refine ⟨h.whole, h.head, h.calm, ⟨.shut, ?_, fun _ _ => .inl rfl⟩, h.passed, fun p => ?_,
    h.asked, fun _ => .inr (.inr (.inr (by simp)))⟩
  · simpa [Sys.waiting, Sys.base] using walk_damage w
  · refine ⟨(h.early p).1, (h.early p).2.1, fun m hm => ?_, (h.early p).2.2.2⟩
    rcases List.mem_append.1 hm with a | a
    · exact (h.early p).2.2.1 m a
    · simpa using a

theorem inv_demand {s : Sys} (h : Inv s) :
    Inv { s with gate := s.gate.demand, floating := s.floating + 1 } := by
  obtain ⟨t, w, c⟩ := h.walks
  exact ⟨h.whole, h.head, h.calm, ⟨t, w, fun p r => c p (Gate.demand_refused r)⟩,
    Gate.demand_passed _,
    fun p => ⟨(h.early p).1, (h.early p).2.1, (h.early p).2.2.1, .inr (Gate.demand_ne _)⟩,
    fun _ _ => Gate.demand_ne _, fun _ => .inr (.inl (Nat.succ_pos _))⟩

theorem inv_of_reachable {s : Sys} (r : Reachable s) : Inv s := by
  induction r with
  | start => exact inv_start
  | step _ t h =>
    cases t with
    | arrive key o => exact inv_arrive h o
    | lose _ => exact inv_lose h
    | tell _ => exact inv_tell h _ false
    | demand => exact inv_demand h
    | tellLate n _ => exact inv_tell h n _
    | takeFrame c t e f rest eq => exact inv_takeFrame h eq
    | takeDamage rest eq => exact inv_takeDamage h eq
    | give f rest eq => exact inv_give h eq
    | breakDown => exact inv_breakDown h

/-! ## What it comes to -/

/-- The renderer is never given an inter frame without the frame before it. -/
theorem never_torn {s : Sys} (r : Reachable s) : s.torn = false := (inv_of_reachable r).whole

/-- Nothing is on its way to the renderer, and no thread is partway through a report. -/
def Sys.Settled (s : Sys) : Prop :=
  s.inbox = [] ∧ s.hand.entries = [] ∧ s.owed = false ∧ s.floating = 0

/-- The picture never stays behind in silence: once everything on its way has landed,
either the client is asking for a keyframe or the renderer has the newest frame. -/
theorem behind_means_asking {s : Sys} (r : Reachable s) (q : s.Settled) :
    s.gate ≠ none ∨ s.next = 0 ∨ ∃ n, s.shown = some n ∧ n + 1 = s.next := by
  have h := inv_of_reachable r
  obtain ⟨inbox, entries, owed, _⟩ := q
  cases g : s.gate with
  | some e => simp
  | none =>
    right
    have a : s.hand.awaiting = false := by
      cases a : s.hand.awaiting with
      | false => rfl
      | true =>
        rcases h.head a with ⟨_, _, _, e, _⟩ | ⟨p, _⟩
        · simp [entries] at e
        · exact absurd g (h.asked a p)
    cases p : s.primed with
    | false =>
      rcases (h.early p).2.2.2 with e | e
      · exact .inl e
      · exact absurd g e
    | true =>
      obtain ⟨t, w, c⟩ := h.walks
      have w : s.base = t := by simpa [Sys.waiting, entries, inbox, Tip.walk] using w
      rcases c p (by simp [g]) with e | e | ⟨n, e, next⟩
      · rw [e] at w; simp only [Sys.base, a] at w
        cases sh : s.shown <;> simp [sh] at w
      · rw [owed] at e; cases e
      · rw [e] at w; simp only [Sys.base, a] at w
        cases sh : s.shown with
        | none => simp [sh] at w
        | some m => simp [sh] at w; exact .inr ⟨m, rfl, by omega⟩

/-- The asking stops: from any settled state, one keyframe that gets through is on the
screen and ends the episode. -/
theorem one_keyframe_heals {s : Sys} (r : Reachable s) (q : s.Settled) (capacity : Nat)
    (room : 0 < capacity) :
    let f : Pic := { number := s.next, key := true }
    let healed := ((s.arrive true).takeFrame capacity false false f []).give f []
    Reachable healed ∧ healed.Settled ∧ healed.gate = none ∧
      healed.shown = some s.next ∧ healed.next = s.next + 1 := by
  have h := inv_of_reachable r
  obtain ⟨inbox, entries, owed, floating⟩ := q
  intro f healed
  have state : s.hand.pending = false ∧
      (s.hand.awaiting = false ∧ s.gate = none ∨
        s.hand.awaiting = true ∧ ∃ e, s.gate = some e) := by
    cases a : s.hand.awaiting with
    | false =>
      refine ⟨h.calm a, .inl ⟨rfl, ?_⟩⟩
      cases g : s.gate with
      | none => rfl
      | some e => have := h.told (by simp [g]); simp [a, floating, owed, inbox] at this
    | true =>
      have b : s.hand.pending = false := by
        rcases h.head a with ⟨_, _, _, e, _⟩ | ⟨p, _⟩
        · simp [entries] at e
        · exact p
      exact ⟨b, .inr ⟨rfl, Option.ne_none_iff_exists'.1 (h.asked a b)⟩⟩
  have fits : ¬ capacity ≤ 0 := by omega
  have one : (s.arrive true).inbox = [.frame f] := by simp [Sys.arrive, Gate.admits, inbox, f]
  have two : ((s.arrive true).takeFrame capacity false false f []).hand.entries = [f] := by
    rcases state with ⟨b, ⟨a, _⟩ | ⟨a, _⟩⟩ <;>
      simp [Sys.takeFrame, Sys.arrive, Handoff.offer, Sys.request, f, a, b, entries, fits]
  refine ⟨((r.step (.arrive true owed)).step (.takeFrame capacity false false f [] one)).step
    (.give f [] two), ?_⟩
  rcases state with ⟨b, ⟨a, g⟩ | ⟨a, e, g⟩⟩ <;>
    simp [healed, Sys.Settled, Sys.give, Sys.takeFrame, Sys.arrive, Handoff.offer, Sys.request,
      Handoff.enqueued, f, a, b, g, entries, fits, owed, floating, Gate.admit, Gate.accept]

end Lyte.Keyframe
