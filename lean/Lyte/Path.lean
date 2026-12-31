/-!
# Moving to a new network path

The model of `PathValidator` in `Host/Sources/HostSession/SessionPath.swift`. A path
(a 4-tuple) is a number, and so is a token. A datagram's place in its channel is its
true index; the Swift compares 16-bit sequence numbers, which agree with the indices
while the two are fewer than 32,768 apart.
-/

namespace Lyte.Path

structure Config where
  timeout : Nat := 1000000000
  retry : Nat := 200000000
  retention : Nat := 3000000000
  factor : Nat := 3
  cost : Nat := 61

/-- The newest index each channel delivered from one path. -/
abbrev Order := List (Nat × Nat)

def Order.newest (o : Order) (channel : Nat) : Option Nat :=
  (o.find? (·.1 == channel)).map (·.2)

/-- `SendOrder.note`. -/
def Order.note (o : Order) : Option (Nat × Nat) → Order
  | none => o
  | some (ch, i) =>
    match o.newest ch with
    | some n => if i ≤ n then o else (ch, i) :: o.filter (·.1 != ch)
    | none => (ch, i) :: o

/-- `SendOrder.isOvertaken`. -/
def Order.overtaken (o : Order) : Option (Nat × Nat) → Bool
  | none => false
  | some (ch, i) => match o.newest ch with
    | some n => n < i
    | none => false

structure Probe where
  path : Nat
  token : Nat
  deadline : Nat
  received : Nat
  sent : Nat := 0
  challengeAt : Nat
  order : Order := []
  deriving DecidableEq, Repr

inductive Event where
  | challenge (path token : Nat)
  | promoted (primary fallback : Nat)
  | keyframe
  | abandoned (path : Nat)
  | expired (path : Nat)
  deriving DecidableEq, Repr

structure Validator where
  primary : Nat
  fallback : Option Nat := none
  probe : Option Probe := none
  primaryOrder : Order := []
  fallbackOrder : Order := []
  fallbackUntil : Nat := 0
  deriving DecidableEq, Repr

def Probe.affords (c : Config) (p : Probe) : Bool :=
  p.sent + c.cost ≤ p.received * c.factor

/-- `dueChallenge`. -/
def Probe.due (c : Config) (p : Probe) (now : Nat) : Probe × List Event :=
  if p.challengeAt ≤ now ∧ p.affords c then
    ({ p with sent := p.sent + c.cost, challengeAt := now + c.retry },
     [.challenge p.path p.token])
  else (p, [])

/-- `expire`. -/
def Validator.expire (v : Validator) (now : Nat) : Validator × List Event :=
  let (probe, gone) := match v.probe with
    | some p => if p.deadline ≤ now then (none, [Event.abandoned p.path]) else (some p, [])
    | none => (none, [])
  let (fallback, old) := match v.fallback with
    | some f => if v.fallbackUntil ≤ now then (none, [Event.expired f]) else (some f, [])
    | none => (none, [])
  ({ v with probe, fallback }, gone ++ old)

/-- `datagramReceived` for an authenticated datagram; `ours` is whether it carried this
session's connection id, `token` the next random token. -/
def Validator.datagram (c : Config) (v : Validator) (path : Nat) (ours : Bool)
    (place : Option (Nat × Nat)) (bytes token now : Nat) : Validator × List Event :=
  let (v, events) := v.expire now
  if path = v.primary then
    ({ v with primaryOrder := v.primaryOrder.note place }, events)
  else if !ours then (v, events)
  else if v.fallback = some path then
    let heard := v.fallbackOrder.note place
    if v.primaryOrder.overtaken place then
      ({ v with primary := path, fallback := some v.primary,
                primaryOrder := heard, fallbackOrder := v.primaryOrder },
       events ++ [.promoted path v.primary, .keyframe])
    else ({ v with fallbackOrder := heard }, events)
  else match v.probe with
    | some p =>
      if p.path = path then
        let (p, out) := Probe.due c
          { p with order := p.order.note place, received := p.received + bytes } now
        ({ v with probe := some p }, events ++ out)
      else (v, events)
    | none =>
      let (p, out) := Probe.due c
        { path, token, deadline := now + c.timeout, received := bytes, challengeAt := now,
          order := Order.note [] place } now
      ({ v with probe := some p }, events ++ out)

/-- `pathResponseReceived`. -/
def Validator.response (c : Config) (v : Validator) (path token now : Nat) :
    Validator × List Event :=
  let (v, events) := v.expire now
  match v.probe with
  | some p =>
    if p.path = path ∧ p.token = token then
      ({ v with
          probe := none, primary := path, fallback := some v.primary
          fallbackOrder := v.primaryOrder, primaryOrder := p.order
          fallbackUntil := now + c.retention },
       events ++ [.promoted path v.primary, .keyframe])
    else (v, events)
  | none => (v, events)

/-- `advance`. -/
def Validator.advance (c : Config) (v : Validator) (now : Nat) : Validator × List Event :=
  let (v, events) := v.expire now
  match v.probe with
  | some p => ({ v with probe := some (p.due c now).1 }, events ++ (p.due c now).2)
  | none => (v, events)

/-- `nextDeadline`. -/
def Validator.next (c : Config) (v : Validator) : Option Nat :=
  let probe := v.probe.map fun p =>
    if p.affords c then min p.deadline p.challengeAt else p.deadline
  match v.fallback with
  | some _ => some (min (probe.getD v.fallbackUntil) v.fallbackUntil)
  | none => probe

/-! ## What may happen, and what has been shown -/

inductive Step where
  | datagram (path : Nat) (ours : Bool) (place : Option (Nat × Nat)) (bytes token now : Nat)
  | response (path token now : Nat)
  | advance (now : Nat)

def Validator.step (c : Config) (v : Validator) : Step → Validator × List Event
  | .datagram path ours place bytes token now => v.datagram c path ours place bytes token now
  | .response path token now => v.response c path token now
  | .advance now => v.advance c now

/-- Everything so far, newest first: what came in and what it caused. -/
abbrev Past := List (Step × List Event)

inductive Reach (c : Config) (first : Nat) : Validator → Past → Prop
  | start : Reach c first { primary := first } []
  | step {v : Validator} {past : Past} (s : Step) : Reach c first v past →
    Reach c first (v.step c s).1 ((s, (v.step c s).2) :: past)

/-- `path` sent back the very token minted for it. That nobody guesses 64 random bits is
assumed. -/
def Proven (past : Past) (path : Nat) : Prop :=
  ∃ token, (∃ place bytes t, ∃ e ∈ past, e.1 = .datagram path true place bytes token t) ∧
    ∃ t, ∃ e ∈ past, e.1 = .response path token t

/-- Bytes received from a path. -/
def heard (past : Past) (path : Nat) : Nat :=
  (past.map fun e => match e.1 with
    | .datagram q _ _ bytes _ _ => if q = path then bytes else 0
    | _ => 0).sum

def challenges (path : Nat) (l : List Event) : Nat :=
  l.countP fun e => match e with | .challenge q _ => q = path | _ => false

/-- Challenges sent to a path. -/
def asked (past : Past) (path : Nat) : Nat :=
  (past.map fun e => challenges path e.2).sum

theorem challenges_append (q : Nat) (a b : List Event) :
    challenges q (a ++ b) = challenges q a + challenges q b := List.countP_append

theorem expire_events (v : Validator) (now q : Nat) : challenges q (v.expire now).2 = 0 := by
  unfold Validator.expire
  cases v.probe <;> cases v.fallback <;> simp <;> (repeat' split) <;> simp [challenges]

theorem Proven.mono {past : Past} {path : Nat} (h : Proven past path) (e : Step × List Event) :
    Proven (e :: past) path := by
  obtain ⟨token, ⟨a, b, t, x, m, y⟩, t', x', m', y'⟩ := h
  exact ⟨token, ⟨a, b, t, x, by simp [m], y⟩, t', x', by simp [m'], y'⟩

/-- What holds of a validator whatever has come in. `asked` and `heard` are read off
as numbers so that a step can move them. -/
structure Inv (c : Config) (first : Nat) (v : Validator) (past : Past) : Prop where
  primary : v.primary = first ∨ Proven past v.primary
  fallback : ∀ f, v.fallback = some f → f = first ∨ Proven past f
  minted : ∀ p, v.probe = some p → ∃ place bytes t, ∃ e ∈ past,
    e.1 = .datagram p.path true place bytes p.token t
  room : ∀ p, v.probe = some p →
    asked past p.path * c.cost + p.received * c.factor ≤
      heard past p.path * c.factor + p.sent
  budget : ∀ q, asked past q * c.cost ≤ heard past q * c.factor

theorem Inv.expire {c : Config} {first : Nat} {v : Validator} {past : Past}
    (h : Inv c first v past) (now : Nat) : Inv c first (v.expire now).1 past := by
  have probe : ∀ p, (v.expire now).1.probe = some p → v.probe = some p := by
    intro p; unfold Validator.expire
    cases v.probe <;> simp; split <;> simp_all
  have fall : ∀ f, (v.expire now).1.fallback = some f → v.fallback = some f := by
    intro p; unfold Validator.expire
    cases v.fallback <;> simp; split <;> simp_all
  have prim : (v.expire now).1.primary = v.primary := rfl
  exact ⟨by rw [prim]; exact h.primary, fun f e => h.fallback f (fall f e),
    fun p e => h.minted p (probe p e), fun p e => h.room p (probe p e), h.budget⟩

theorem asked_cons (e : Step × List Event) (past : Past) (q : Nat) :
    asked (e :: past) q = challenges q e.2 + asked past q := by simp [asked]

theorem heard_cons (e : Step × List Event) (past : Past) (q : Nat) :
    heard (e :: past) q = (match e.1 with
      | .datagram q' _ _ bytes _ _ => if q' = q then bytes else 0
      | _ => 0) + heard past q := by simp [heard]

/-- One challenge at most, to the probe's own path, and only when it is paid for. -/
theorem due_spec (c : Config) (p : Probe) (now : Nat) :
    let r := p.due c now
    r.1.path = p.path ∧ r.1.token = p.token ∧ r.1.received = p.received ∧
      ∀ q, (challenges q r.2 = 0 ∧ (q = p.path → r.1.sent = p.sent)) ∨
        (q = p.path ∧ challenges q r.2 = 1 ∧ r.1.sent = p.sent + c.cost ∧
          p.sent + c.cost ≤ p.received * c.factor) := by
  unfold Probe.due Probe.affords
  split
  · rename_i h
    simp only [decide_eq_true_eq] at h
    refine ⟨rfl, rfl, rfl, fun q => ?_⟩
    by_cases e : p.path = q
    · exact .inr ⟨e.symm, by simp [challenges, e], rfl, h.2⟩
    · exact .inl ⟨by simp [challenges, e], fun x => absurd x.symm e⟩
  · exact ⟨rfl, rfl, rfl, fun q => .inl ⟨rfl, fun _ => rfl⟩⟩

/-- A step that asks nothing of anyone keeps the accounts. -/
theorem Inv.quiet {c : Config} {first : Nat} {v v' : Validator} {past : Past}
    (h : Inv c first v past) (s : Step) (l : List Event)
    (none : ∀ q, challenges q l = 0)
    (primary : v'.primary = first ∨ Proven ((s, l) :: past) v'.primary)
    (fallback : ∀ f, v'.fallback = some f → f = first ∨ Proven ((s, l) :: past) f)
    (probe : ∀ p, v'.probe = some p → v.probe = some p) :
    Inv c first v' ((s, l) :: past) := by
  refine ⟨primary, fallback, fun p e => ?_, fun p e => ?_, fun q => ?_⟩
  · obtain ⟨a, b, t, x, m, y⟩ := h.minted p (probe p e)
    exact ⟨a, b, t, x, by simp [m], y⟩
  · have := h.room p (probe p e)
    rw [asked_cons, heard_cons, none, Nat.zero_add, Nat.add_mul]
    omega
  · have := h.budget q
    rw [asked_cons, heard_cons, none, Nat.zero_add, Nat.add_mul]
    omega

/-- A step that leaves probe `p`, after `Probe.due`, over a state that was sound. -/
theorem Inv.probing {c : Config} {first : Nat} {v : Validator} {past : Past}
    (h : Inv c first v past) (s : Step) (before : List Event) (p : Probe) (now : Nat)
    (none : ∀ q, challenges q before = 0)
    (minted : ∃ place bytes t, ∃ e ∈ (s, before ++ (p.due c now).2) :: past,
      e.1 = .datagram p.path true place bytes p.token t)
    (room : asked past p.path * c.cost + p.received * c.factor ≤
      heard ((s, before ++ (p.due c now).2) :: past) p.path * c.factor + p.sent) :
    Inv c first { v with probe := some (p.due c now).1 }
      ((s, before ++ (p.due c now).2) :: past) := by
  obtain ⟨path, token, received, count⟩ := due_spec c p now
  refine ⟨h.primary.imp id (·.mono _), fun f e => (h.fallback f e).imp id (·.mono _),
    fun p' e => ?_, fun p' e => ?_, fun q => ?_⟩
  · simp only [Option.some.injEq] at e; subst e
    rw [path, token]; exact minted
  · simp only [Option.some.injEq] at e; subst e
    rw [path, received, asked_cons, challenges_append, none, Nat.zero_add]
    rcases count p.path with ⟨z, same⟩ | ⟨_, one, more, _⟩
    · rw [z, same rfl, Nat.zero_add]; exact room
    · rw [one, more, Nat.add_mul, Nat.one_mul]; omega
  · rw [asked_cons, challenges_append, none, Nat.zero_add]
    rcases count q with ⟨z, _⟩ | ⟨rfl, one, _, paid⟩
    · have := h.budget q
      rw [z, heard_cons, Nat.zero_add, Nat.add_mul]; omega
    · rw [one, Nat.add_mul, Nat.one_mul]; omega

theorem inv_of_reach {c : Config} {first : Nat} {v : Validator} {past : Past}
    (r : Reach c first v past) : Inv c first v past := by
  induction r with
  | start =>
    exact ⟨.inl rfl, fun f e => by simp at e, fun p e => by simp at e,
      fun p e => by simp at e, fun q => by simp [asked]⟩
  | @step v past s _ ih =>
    cases s with
    | advance now =>
      have h := ih.expire now
      simp only [Validator.step, Validator.advance]
      cases pr : (v.expire now).1.probe with
      | none =>
        exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
          (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
      | some p =>
        obtain ⟨a, b, t, x, m, y⟩ := h.minted p pr
        refine h.probing _ _ p now (expire_events v now) ⟨a, b, t, x, by simp [m], y⟩ ?_
        rw [heard_cons]; simpa using h.room p pr
    | response path token now =>
      have h := ih.expire now
      simp only [Validator.step, Validator.response]
      cases pr : (v.expire now).1.probe with
      | none =>
        exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
          (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
      | some p =>
        simp only
        split
        · rename_i match_
          obtain ⟨a, b, t, x, m, y⟩ := h.minted p pr
          refine h.quiet _ _ (fun q => by
            rw [challenges_append, expire_events]; simp [challenges]) (.inr ?_)
            (fun f e => ?_) (fun p e => by simp at e)
          · exact ⟨token, ⟨a, b, t, x, List.mem_cons_of_mem _ m, by rw [y, match_.1, match_.2]⟩,
              now, _, List.mem_cons_self, rfl⟩
          · simp only [Option.some.injEq] at e; subst e
            exact h.primary.imp id (·.mono _)
        · exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
            (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
    | datagram path ours place bytes token now =>
      have h := ih.expire now
      simp only [Validator.step, Validator.datagram]
      split
      · exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
          (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
      · split
        · exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
            (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
        · rename_i mine
          have mine : ours = true := by simpa using mine
          subst mine
          split
          · rename_i known
            split
            · refine h.quiet _ _ (fun q => by
                rw [challenges_append, expire_events]; simp [challenges])
                ((h.fallback path known).imp id (·.mono _)) (fun f e => ?_) (fun p e => e)
              simp only [Option.some.injEq] at e; subst e
              exact h.primary.imp id (·.mono _)
            · exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
                (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)
          · cases pr : (v.expire now).1.probe with
            | none =>
              refine h.probing _ _ _ now (expire_events v now)
                ⟨place, bytes, now, _, List.mem_cons_self, rfl⟩ ?_
              have := h.budget path
              rw [heard_cons]; simp only [ite_true, Nat.add_mul]; omega
            | some p =>
              simp only
              split
              · rename_i same
                obtain ⟨a, b, t, x, m, y⟩ := h.minted p pr
                refine h.probing _ _ _ now (expire_events v now)
                  ⟨a, b, t, x, List.mem_cons_of_mem _ m, y⟩ ?_
                have := h.room p pr
                rw [heard_cons]; simp only [same, ite_true, Nat.add_mul] at this ⊢; omega
              · exact h.quiet _ _ (expire_events v now) (h.primary.imp id (·.mono _))
                  (fun f e => (h.fallback f e).imp id (·.mono _)) (fun p e => e)

/-- Video only ever goes to the first path or to one that returned the token minted for
it, whoever copies the session's id and however datagrams are reordered. -/
theorem only_proven_paths {c : Config} {first : Nat} {v : Validator} {past : Past}
    (r : Reach c first v past) : v.primary = first ∨ Proven past v.primary :=
  (inv_of_reach r).primary

/-- The host never sends a path it is checking more than `factor` times what that path
sent it, resent challenges included, over the whole session. -/
theorem never_amplifies {c : Config} {first : Nat} {v : Validator} {past : Past}
    (r : Reach c first v past) (path : Nat) :
    asked past path * c.cost ≤ heard past path * c.factor :=
  (inv_of_reach r).budget path

theorem due_no_keyframe (c : Config) (p : Probe) (now : Nat) :
    Event.keyframe ∉ (p.due c now).2 := by
  unfold Probe.due; split <;> simp

/-- Whenever video changes path, that step asks for a keyframe and keeps the old path as
the fallback. -/
theorem every_move_brings_a_keyframe (c : Config) (v : Validator) (s : Step)
    (moved : (v.step c s).1.primary ≠ v.primary) :
    Event.keyframe ∈ (v.step c s).2 ∧ (v.step c s).1.fallback = some v.primary := by
  have same : ∀ now, (v.expire now).1.primary = v.primary := fun _ => rfl
  cases s with
  | advance now =>
    simp only [Validator.step, Validator.advance] at moved
    split at moved <;> exact absurd rfl moved
  | response path token now =>
    simp only [Validator.step, Validator.response] at moved ⊢
    cases pr : (v.expire now).1.probe with
    | none => simp only [pr] at moved; exact absurd rfl moved
    | some p =>
      simp only [pr] at moved ⊢
      split
      · simp [same]
      · rename_i no; simp only [no, ite_false] at moved; exact absurd rfl moved
  | datagram path ours place bytes token now =>
    simp only [Validator.step, Validator.datagram] at moved ⊢
    split at moved
    · exact absurd rfl moved
    · split at moved
      · exact absurd rfl moved
      · split at moved
        · split at moved
          · simp_all
          · exact absurd rfl moved
        · split at moved
          · split at moved <;> exact absurd rfl moved
          · exact absurd rfl moved

/-- A datagram moves video back to the old path only if the client sent it after the
newest thing the present path delivered on that channel. A straggler cannot. -/
theorem straggler_cannot_flip (c : Config) (v : Validator) (path bytes token now : Nat)
    (ours : Bool) (place : Option (Nat × Nat))
    (moved : (v.datagram c path ours place bytes token now).1.primary ≠ v.primary) :
    ∃ ch i n, place = some (ch, i) ∧ v.primaryOrder.newest ch = some n ∧ n < i := by
  simp only [Validator.datagram] at moved
  split at moved
  · exact absurd rfl moved
  · split at moved
    · exact absurd rfl moved
    · split at moved
      · split at moved
        · rename_i over
          have over : v.primaryOrder.overtaken place = true := over
          unfold Order.overtaken at over
          split at over
          · simp at over
          · rename_i ch i _
            split at over
            · rename_i n e; exact ⟨ch, i, n, rfl, e, by simpa using over⟩
            · simp at over
        · exact absurd rfl moved
      · split at moved
        · split at moved <;> exact absurd rfl moved
        · exact absurd rfl moved

/-- The right answer from the right path moves video there, any time before the check
times out. -/
theorem answer_moves_video (c : Config) (v : Validator) (p : Probe) (now : Nat)
    (probing : v.probe = some p) (intime : now < p.deadline) :
    (v.response c p.path p.token now).1.primary = p.path := by
  have kept : (v.expire now).1.probe = some p := by
    unfold Validator.expire; simp [probing, Nat.not_le.2 intime]
  simp [Validator.response, kept]

theorem expire_leaves_time (v : Validator) (now : Nat) :
    (∀ p, (v.expire now).1.probe = some p → now < p.deadline) ∧
    (∀ f, (v.expire now).1.fallback = some f → now < (v.expire now).1.fallbackUntil) := by
  unfold Validator.expire
  constructor
  · intro p
    cases v.probe with
    | none => simp
    | some q =>
      simp only
      split
      · simp
      · rename_i no; simp only [Option.some.injEq]; intro e; subst e; omega
  · intro f
    cases v.fallback with
    | none => simp
    | some q =>
      simp only
      split
      · simp
      · rename_i no; intro _; omega

/-- When a probe next wants the shell. -/
def Probe.next (c : Config) (p : Probe) : Nat :=
  if p.affords c then min p.deadline p.challengeAt else p.deadline

theorem next_some {c : Config} {v : Validator} {d : Nat} (h : v.next c = some d) (now : Nat) :
    now < d ↔ (∀ p, v.probe = some p → now < p.next c) ∧
      (∀ f, v.fallback = some f → now < v.fallbackUntil) := by
  obtain ⟨primary, fallback, probe, po, fo, til⟩ := v
  cases probe <;> cases fallback <;> simp only [Validator.next, Option.map_none,
      Option.map_some, Option.getD_none, Option.getD_some, Option.some.injEq,
      reduceCtorEq] at h <;>
    simp only [Probe.next, Option.some.injEq, reduceCtorEq, false_implies, implies_true,
      forall_eq', true_and, and_true] <;> omega

/-- After a timer wake there is no work left at that instant, so the host never spins. -/
theorem no_spin (c : Config) (retry : 0 < c.retry) (v : Validator) (now d : Nat)
    (h : (v.advance c now).1.next c = some d) : now < d := by
  rw [next_some h]
  obtain ⟨probe, fall⟩ := expire_leaves_time v now
  simp only [Validator.advance]
  cases pr : (v.expire now).1.probe with
  | none => exact ⟨fun p e => by simp [pr] at e, fall⟩
  | some p =>
    refine ⟨fun q e => ?_, fall⟩
    simp only [Option.some.injEq] at e
    have := probe p pr
    subst e
    unfold Probe.due
    split
    · unfold Probe.next; split <;> simp only <;> omega
    · rename_i no
      unfold Probe.next
      split
      · rename_i pays; simp only [pays, and_true] at no; simp only; omega
      · exact this

/-- Until its next deadline a validator has nothing to do. -/
theorem nothing_before_next (c : Config) (v : Validator) (now d : Nat)
    (h : v.next c = some d) (early : now < d) : v.advance c now = (v, []) := by
  obtain ⟨probe, fall⟩ := (next_some h now).1 early
  have timely : ∀ p, v.probe = some p → now < p.deadline ∧ p.due c now = (p, []) := by
    intro p e
    have := probe p e
    unfold Probe.next at this
    unfold Probe.due
    split at this
    · exact ⟨by omega, ite_eq_right (by omega)⟩
    · rename_i no; exact ⟨this, ite_eq_right (by simp [no])⟩
  have still : v.expire now = (v, []) := by
    obtain ⟨primary, fallback, pr, po, fo, til⟩ := v
    simp only at fall timely
    cases pr <;> cases fallback <;>
      simp only [Validator.expire, Option.some.injEq, forall_eq'] at fall timely ⊢
    · rfl
    · rw [ite_eq_right (by omega)]; rfl
    · rw [ite_eq_right (by have := timely.1; omega)]; rfl
    · rw [ite_eq_right (by have := timely.1; omega),
        ite_eq_right (by omega)]; rfl
  unfold Validator.advance
  rw [still]
  simp only
  split
  · rename_i p pr
    rw [(timely p pr).2, ← pr]; rfl
  · rfl

end Lyte.Path
