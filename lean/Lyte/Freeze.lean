/-!
# Freezing and recovering

The model of `Wire/Sources/LyteWire/Session/SessionStateMachine.swift`, then of the
host's use of it: `SessionLifecycleLane` with `SessionPathProbe`, over a path that
stops and starts. Times are whole microseconds.
-/

namespace Lyte.Freeze

inductive Mode where
  | active | idle
  deriving DecidableEq, Repr

inductive State where
  | active | idle | frozen | recovery | closed
  deriving DecidableEq, Repr

def Mode.state : Mode → State
  | .active => .active
  | .idle => .idle

/-- `SessionCloseReason`; a teardown's own reason is a number. -/
inductive Why where
  | here (reason : Nat) | peer (reason : Nat) | liveness
  deriving DecidableEq, Repr

inductive Act where
  | sendMode (m : Mode)
  | sendTeardown (reason : Nat)
  | sendFinalFrame
  | armIdr
  | forceIdr
  | freeze
  | resume
  | closed (w : Why)
  deriving DecidableEq, Repr

inductive Input where
  | mediaEvidence
  | ctrlEvidence
  | mediaSent
  | window (clean : Bool)
  | preArm
  | damage
  | converged
  | finalAcked
  | mode (m : Mode)
  | teardownHeard (reason : Nat)
  | teardownAsked (reason : Nat)
  deriving DecidableEq, Repr

/-- `SessionMachineConfig` and the role. -/
structure Config where
  sender : Bool
  bar : Nat := 350000
  recoveryBar : Nat := 2000000
  liveness : Nat := 30000000
  windows : Nat := 2
  /-- `silenceCountsFromUnansweredSend`. -/
  fromSend : Bool := false

structure Machine where
  state : State := .active
  mode : Mode := .active
  preArmed : Bool := false
  awaiting : Bool := false
  clean : Nat := 0
  why : Option Why := none
  mediaAt : Nat
  peerAt : Nat
  /-- `unansweredSendAt`. -/
  owed : Option Nat := none
  deriving DecidableEq, Repr

def Machine.start (now : Nat) : Machine := { mediaAt := now, peerAt := now }

def Machine.wake (m : Machine) : Machine × List Act :=
  ({ m with state := .active, mode := .active }, [.sendMode .active, .armIdr])

def Machine.close (m : Machine) (w : Why) : Machine × List Act :=
  ({ m with state := .closed, why := some w }, [.closed w])

/-- `exitFrozenIfNeeded`. -/
def Machine.thaw (c : Config) (m : Machine) (now : Nat) : Machine × List Act :=
  if m.state = .frozen then
    if c.sender then
      ({ m with mediaAt := now, owed := none, state := .recovery, clean := 0,
                mode := .active, preArmed := false },
       [.resume] ++ (if m.mode = .idle then [.sendMode .active] else []) ++ [.forceIdr])
    else ({ m with mediaAt := now, owed := none, state := m.mode.state }, [])
  else (m, [])

def Machine.apply (c : Config) (m : Machine) (i : Input) (now : Nat) :
    Machine × List Act :=
  if m.state = .closed then (m, []) else
  match i with
  | .mediaEvidence =>
    Machine.thaw c { m with mediaAt := now, peerAt := now, owed := none } now
  | .ctrlEvidence => Machine.thaw c { m with peerAt := now } now
  | .mediaSent =>
    if c.sender ∧ c.fromSend ∧ m.owed = none then ({ m with owed := some now }, [])
    else (m, [])
  | .window clean =>
    if c.sender ∧ m.state = .recovery then
      if clean then
        if m.clean + 1 ≥ c.windows then ({ m with state := .active, clean := 0 }, [])
        else ({ m with clean := m.clean + 1 }, [])
      else ({ m with clean := 0 }, [])
    else (m, [])
  | .preArm =>
    if c.sender then
      if m.state = .idle then m.wake
      else if m.state = .frozen then ({ m with preArmed := true }, [])
      else (m, [])
    else (m, [])
  | .damage =>
    if c.sender then
      if m.state = .idle then m.wake
      else if m.state = .frozen then (m, [])
      else ({ m with awaiting := false }, [])
    else (m, [])
  | .converged =>
    if c.sender ∧ (m.state = .active ∨ m.state = .recovery) then
      ({ m with awaiting := true }, [.sendFinalFrame])
    else (m, [])
  | .finalAcked =>
    if c.sender ∧ m.awaiting ∧ (m.state = .active ∨ m.state = .recovery) then
      ({ m with awaiting := false, state := .idle, mode := .idle, clean := 0 },
       [.sendMode .idle])
    else (m, [])
  | .mode w =>
    if c.sender then (m, [])
    else ({ m with
      peerAt := now, mode := w, state := w.state
      mediaAt := if m.state = .frozen then now else m.mediaAt }, [])
  | .teardownHeard r => m.close (.peer r)
  | .teardownAsked r => ((m.close (.here r)).1, .sendTeardown r :: (m.close (.here r)).2)

/-- `silenceLimitMicroseconds`. -/
def Machine.limit (c : Config) (m : Machine) : Option Nat :=
  match m.state with
  | .active | .idle => some c.bar
  | .recovery => some c.recoveryBar
  | .frozen | .closed => none

/-- `silenceAnchor`. -/
def Machine.anchor (c : Config) (m : Machine) : Option Nat :=
  if c.fromSend ∧ c.sender then m.owed else some m.mediaAt

/-- When silence freezes the session, if nothing speaks. -/
def Machine.freezeAt (c : Config) (m : Machine) : Option Nat :=
  match m.limit c, m.anchor c with
  | some l, some a => some (a + l)
  | _, _ => none

def Machine.poll (c : Config) (m : Machine) (now : Nat) : Machine × List Act :=
  if m.state = .closed then (m, [])
  else if m.peerAt + c.liveness ≤ now then m.close .liveness
  else match m.freezeAt c with
    | some t =>
      if t ≤ now then
        ({ m with awaiting := false, state := .frozen }, if c.sender then [.freeze] else [])
      else (m, [])
    | none => (m, [])

/-- `timerDeadline`. -/
def Machine.deadline (c : Config) (m : Machine) : Option Nat :=
  if m.state = .closed then none
  else some (match m.freezeAt c with
    | some t => min (m.peerAt + c.liveness) t
    | none => m.peerAt + c.liveness)

/-! ## The machine alone -/

theorem closed_stays (c : Config) (m : Machine) (h : m.state = .closed) (i : Input)
    (now : Nat) : m.apply c i now = (m, []) ∧ m.poll c now = (m, []) := by
  simp [Machine.apply, Machine.poll, h]

/-- Before its deadline a poll does nothing, and at its deadline it always does
something: the shell neither spins nor sleeps through a timer. -/
theorem deadline_exact (c : Config) (m : Machine) (now : Nat) :
    (∀ d, m.deadline c = some d → now < d → m.poll c now = (m, [])) ∧
    (∀ d, m.deadline c = some d → d ≤ now → (m.poll c now).1.state ≠ m.state) := by
  constructor <;> intro d h lt <;> simp only [Machine.deadline] at h <;>
    by_cases cl : m.state = .closed <;> simp only [cl, ite_true, ite_false] at h <;>
    simp only [reduceCtorEq, Option.some.injEq] at h
  · unfold Machine.poll
    cases f : m.freezeAt c with
    | none =>
      simp only [f] at h
      rw [ite_eq_right cl, ite_eq_right (by omega)]
    | some t =>
      simp only [f] at h
      rw [ite_eq_right cl, ite_eq_right (by omega)]
      simp only
      rw [ite_eq_right (by omega)]
  · unfold Machine.poll
    rw [ite_eq_right cl]
    split
    · exact fun e => cl e.symm
    · cases f : m.freezeAt c with
      | none => simp only [f] at h; omega
      | some t =>
        simp only [f] at h
        simp only
        rw [ite_eq_left (by omega)]
        intro e
        simp only [Machine.freezeAt, Machine.limit, ← e] at f
        simp at f

/-- What a host's shell has been told about video, from the actions in order: nothing
else may stop or restart it, and each restart is followed at once by its keyframe. -/
inductive Video where
  | flowing | stopped | keyframeOwed | wrong
  deriving DecidableEq, Repr

def Video.hear : Video → Act → Video
  | .flowing, .freeze => .stopped
  | .stopped, .resume => .keyframeOwed
  | .keyframeOwed, .forceIdr => .flowing
  | _, .freeze | _, .resume | _, .forceIdr => .wrong
  | v, _ => v

inductive Step where
  | input (i : Input) (now : Nat)
  | poll (now : Nat)

def Machine.step (c : Config) (m : Machine) : Step → Machine × List Act
  | .input i now => m.apply c i now
  | .poll now => m.poll c now

/-- A whole session: the machine at the end and every action, in order. -/
def Machine.run (c : Config) (m : Machine) : List Step → Machine × List Act
  | [] => (m, [])
  | s :: l =>
    let r := Machine.run c (m.step c s).1 l
    (r.1, (m.step c s).2 ++ r.2)

/-- The wire mode the peer was last told. -/
def told (last : Mode) (l : List Act) : Mode :=
  l.foldl (fun last a => match a with | .sendMode m => m | _ => last) last

theorem step_video (c : Config) (host : c.sender = true) (m : Machine) (s : Step) (v : Video)
    (h : (m.state = .frozen → v = .stopped) ∧
      (m.state ≠ .frozen → m.state ≠ .closed → v = .flowing) ∧
      (m.state = .closed → v = .stopped ∨ v = .flowing)) :
    let r := m.step c s
    let v' := r.2.foldl Video.hear v
    (r.1.state = .frozen → v' = .stopped) ∧
      (r.1.state ≠ .frozen → r.1.state ≠ .closed → v' = .flowing) ∧
      (r.1.state = .closed → v' = .stopped ∨ v' = .flowing) := by
  obtain ⟨state, mode, armed, awaiting, clean, why, mediaAt, peerAt, owed⟩ := m
  cases s with
  | input i now =>
    cases state <;> cases i <;>
      simp_all [Machine.step, Machine.apply, Machine.thaw, Machine.wake, Machine.close] <;>
      (repeat' split) <;> simp_all [Video.hear] <;> (rcases h with rfl | rfl <;> simp [Video.hear])
  | poll now =>
    cases state <;>
      simp_all [Machine.step, Machine.poll, Machine.freezeAt, Machine.limit, Machine.close] <;>
      (repeat' split) <;> simp_all [Video.hear]

/-- A host's video stops only on entering a freeze, restarts only on leaving it, and
every restart brings exactly one keyframe, however long the session. -/
theorem one_keyframe_per_freeze (c : Config) (host : c.sender = true) (now : Nat)
    (l : List Step) :
    let r := (Machine.start now).run c l
    let v := r.2.foldl Video.hear .flowing
    v ≠ .wrong ∧ v ≠ .keyframeOwed ∧ (r.1.state = .frozen → v = .stopped) ∧
      (r.1.state ≠ .closed → v = .stopped → r.1.state = .frozen) := by
  suffices ∀ (m : Machine) (v : Video), ((m.state = .frozen → v = .stopped) ∧
      (m.state ≠ .frozen → m.state ≠ .closed → v = .flowing) ∧
      (m.state = .closed → v = .stopped ∨ v = .flowing)) →
      let r := m.run c l
      let v' := r.2.foldl Video.hear v
      ((r.1.state = .frozen → v' = .stopped) ∧
      (r.1.state ≠ .frozen → r.1.state ≠ .closed → v' = .flowing) ∧
      (r.1.state = .closed → v' = .stopped ∨ v' = .flowing)) by
    have key : ∀ (s : State) (v : Video), (s = .frozen → v = .stopped) →
        (s ≠ .frozen → s ≠ .closed → v = .flowing) →
        (s = .closed → v = .stopped ∨ v = .flowing) →
        v ≠ .wrong ∧ v ≠ .keyframeOwed ∧ (s = .frozen → v = .stopped) ∧
          (s ≠ .closed → v = .stopped → s = .frozen) := by
      intro s v; cases s <;> cases v <;> simp
    have h := this (Machine.start now) .flowing (by simp [Machine.start])
    exact key _ _ h.1 h.2.1 h.2.2
  induction l with
  | nil => intro m v h; exact h
  | cons s l ih =>
    intro m v h
    simp only [Machine.run, List.foldl_append]
    exact ih _ _ (step_video c host m s v h)

/-- The host's wire mode is always the last one it sent, so by `Lyte.in_order_once` a
client that has read everything holds the same one. -/
theorem mode_is_what_was_sent (c : Config) (host : c.sender = true) (now : Nat)
    (l : List Step) :
    let r := (Machine.start now).run c l
    r.1.mode = told .active r.2 := by
  suffices ∀ m : Machine, (m.run c l).1.mode = told m.mode (m.run c l).2 from
    this (Machine.start now)
  induction l with
  | nil => intro m; rfl
  | cons s l ih =>
    intro m
    have one : (m.step c s).1.mode = told m.mode (m.step c s).2 := by
      obtain ⟨state, mode, armed, awaiting, clean, why, mediaAt, peerAt, owed⟩ := m
      cases s with
      | input i now =>
        cases state <;> cases i <;> cases mode <;>
          simp_all [Machine.step, Machine.apply, Machine.thaw, Machine.wake, Machine.close] <;>
          (repeat' split) <;> simp_all [told]
      | poll now =>
        cases state <;>
          simp [Machine.step, Machine.poll, Machine.freezeAt, Machine.limit, Machine.close,
            host] <;>
          (repeat' split) <;> simp_all [told]
    simp only [Machine.run]
    rw [ih, one]
    simp [told, List.foldl_append]

/-! ## The host over a path that stops and starts

The host probes: once a send has gone `doubt` unanswered, and all through a freeze, a
beacon leaves every `gap`. The client answers every beacon it hears. -/

/-- `SessionPathProbe.doubtNanoseconds`. -/
def doubt : Nat := 100000

/-- `SessionPathProbe.intervalNanoseconds`. -/
def gap : Nat := 50000

/-- `SessionLifecycleLane.probeDeadlineNanoseconds`. -/
def probeAt (c : Config) (m : Machine) (last : Option Nat) : Option Nat :=
  let paced := match last with | some p => p + gap | none => 0
  match m.state with
  | .closed => none
  | .frozen => some paced
  | _ => (m.anchor c).map fun a => max (a + doubt) paced

structure Host where
  machine : Machine
  /-- When the last beacon left. -/
  last : Option Nat := none
  /-- When each beacon not yet answered or lost left. -/
  flight : List Nat := []
  now : Nat
  deriving DecidableEq, Repr

/-- What the shell and the path promise. -/
structure Promise where
  /-- The shell is at most this late to a probe. -/
  late : Nat
  /-- A beacon that gets through is answered within this. -/
  trip : Nat
  /-- From here on, every beacon gets through. Before it, anything may be lost. -/
  since : Nat

/-- Everything that can happen. Reports, other traffic, sends, and any of the machine's
other inputs come whenever they like, or never. Time passes only as far as the promises
let it. -/
inductive Reach (c : Config) (p : Promise) (t0 : Nat) : Host → Prop
  | start : Reach c p t0 { machine := .start t0, now := t0 }
  | input {h : Host} (i : Input) : Reach c p t0 h →
    Reach c p t0 { h with machine := (h.machine.apply c i h.now).1 }
  | poll {h : Host} : Reach c p t0 h →
    Reach c p t0 { h with machine := (h.machine.poll c h.now).1 }
  | beacon {h : Host} : Reach c p t0 h →
    Reach c p t0 { h with last := some h.now, flight := h.now :: h.flight }
  | answer {h : Host} {b : Nat} : Reach c p t0 h → b ∈ h.flight →
    Reach c p t0 { h with
      flight := h.flight.erase b
      machine := (h.machine.apply c .mediaEvidence h.now).1 }
  | lose {h : Host} {b : Nat} : Reach c p t0 h → b ∈ h.flight → b < p.since →
    Reach c p t0 { h with flight := h.flight.erase b }
  | wait {h : Host} {t : Nat} : Reach c p t0 h → h.now ≤ t →
    (∀ d, probeAt c h.machine h.last = some d → t ≤ d + p.late) →
    (∀ b ∈ h.flight, p.since ≤ b → t ≤ b + p.trip) →
    Reach c p t0 { h with now := t }

/-- A host that shipped: it counts silence from an unanswered send. -/
structure Config.Shipped (c : Config) (p : Promise) : Prop where
  sender : c.sender = true
  fromSend : c.fromSend = true
  recovery : c.bar ≤ c.recoveryBar
  /-- The answer to the first probe beats the bar. -/
  quick : doubt + p.late + p.trip < c.bar

/-- Something sent at or after `base` is about to end the silence. -/
def Covered (p : Promise) (h : Host) (base : Nat) : Prop :=
  (∃ b ∈ h.flight, base ≤ b ∧ b ≤ base + doubt + p.late) ∨
    (∀ q, h.last = some q → q ≤ base) ∧ h.now ≤ base + doubt + p.late

structure Inv (c : Config) (p : Promise) (t0 : Nat) (h : Host) : Prop where
  frozen : h.machine.state = .frozen →
    (∃ s, t0 ≤ s ∧ s < p.since ∧ s + c.bar ≤ h.now) ∧ Covered p h p.since
  owed : ∀ s, h.machine.owed = some s → t0 ≤ s ∧ s ≤ h.now ∧
    (h.machine.state ≠ .frozen → h.machine.state ≠ .closed →
      Covered p h (max p.since s))
  flight : ∀ b ∈ h.flight, b ≤ h.now ∧ (p.since ≤ b → h.now ≤ b + p.trip)
  last : ∀ q, h.last = some q → q ≤ h.now
  after : t0 ≤ h.now

theorem Covered.now_le {p : Promise} {h : Host} {base : Nat} (cov : Covered p h base)
    (since : p.since ≤ base)
    (flight : ∀ b ∈ h.flight, b ≤ h.now ∧ (p.since ≤ b → h.now ≤ b + p.trip)) :
    h.now ≤ base + doubt + p.late + p.trip := by
  rcases cov with ⟨b, m, lo, hi⟩ | ⟨-, le⟩
  · have := (flight b m).2 (by omega); omega
  · omega

/-- What an input can do to the parts the invariant reads. -/
theorem apply_effect (c : Config) (host : c.sender = true) (m : Machine) (i : Input)
    (now : Nat) :
    let m' := (m.apply c i now).1
    (m'.state = .frozen → m.state = .frozen) ∧
    (m'.owed = none ∨ m'.owed = m.owed ∧ (m.state = .frozen → m'.state = .frozen ∨ m'.state = .closed) ∨
      m'.owed = some now ∧ m'.state = m.state) ∧
    (m.state = .closed → m' = m) := by
  obtain ⟨state, mode, armed, awaiting, clean, why, mediaAt, peerAt, owed⟩ := m
  cases state <;> cases i <;>
    simp [Machine.apply, Machine.thaw, Machine.wake, Machine.close, host] <;>
    (repeat' split) <;> simp_all

theorem evidence_clears (c : Config) (host : c.sender = true) (m : Machine) (now : Nat)
    (live : m.state ≠ .closed) :
    let m' := (m.apply c .mediaEvidence now).1
    m'.owed = none ∧ m'.state ≠ .frozen := by
  obtain ⟨state, mode, armed, awaiting, clean, why, mediaAt, peerAt, owed⟩ := m
  cases state <;> simp_all [Machine.apply, Machine.thaw]

theorem inv_of_reach {c : Config} {p : Promise} {t0 : Nat} (ship : c.Shipped p) {h : Host}
    (r : Reach c p t0 h) : Inv c p t0 h := by
  have quick := ship.quick
  induction r with
  | start =>
    exact ⟨fun e => by simp [Machine.start] at e, fun s e => by simp [Machine.start] at e,
      fun b m => by simp at m, fun q e => by simp at e, Nat.le_refl _⟩
  | @input h i _ ih =>
    obtain ⟨fr, ow, clo⟩ := apply_effect c ship.sender h.machine i h.now
    refine ⟨fun e => ih.frozen (fr e), fun s e => ?_, ih.flight, ih.last, ih.after⟩
    rcases ow with none | ⟨same, still⟩ | ⟨new, st⟩
    · simp only [none] at e; simp at e
    · simp only [same] at e
      obtain ⟨a, b, cov⟩ := ih.owed s e
      refine ⟨a, b, fun nf nc => cov (fun f => ?_) (fun cl => nc ?_)⟩
      · rcases still f with x | x
        · exact nf x
        · exact nc x
      · show ((h.machine.apply c i h.now).1).state = .closed
        rw [clo cl]; exact cl
    · simp only [new, Option.some.injEq] at e
      subst e
      refine ⟨ih.after, Nat.le_refl _, fun _ _ => .inr ⟨fun q l => ?_, ?_⟩⟩
      · have := ih.last q l; omega
      · show h.now ≤ _; omega
  | @poll h _ ih =>
    show Inv c p t0 { h with machine := (h.machine.poll c h.now).1 }
    unfold Machine.poll
    split
    · exact ih
    · rename_i live
      split
      · refine ⟨fun e => by simp [Machine.close] at e, fun s e => ?_, ih.flight, ih.last, ih.after⟩
        obtain ⟨a, b, _⟩ := ih.owed s e
        exact ⟨a, b, fun _ nc => absurd rfl nc⟩
      · cases f : h.machine.freezeAt c with
        | none => exact ih
        | some t =>
          simp only
          split
          · rename_i due
            -- Silence reached the bar, so the silence began before the path was back.
            unfold Machine.freezeAt at f
            split at f
            · rename_i l a lim anc
              simp only [Machine.anchor, ship.sender, ship.fromSend, and_self, ite_true] at anc
              simp only [Option.some.injEq] at f
              have barred : c.bar ≤ l := by
                unfold Machine.limit at lim
                split at lim <;> simp only [Option.some.injEq, reduceCtorEq] at lim
                · omega
                · omega
                · have := ship.recovery; omega
              have unfrozen : h.machine.state ≠ .frozen := by
                intro e; simp [Machine.limit, e] at lim
              obtain ⟨lo, _, cov⟩ := ih.owed a anc
              have cov := cov unfrozen live
              have le := cov.now_le (Nat.le_max_left _ _) ih.flight
              have before : a < p.since := by omega
              rw [Nat.max_eq_left (by omega)] at cov
              refine ⟨fun _ => ⟨⟨a, lo, before, by simp only; omega⟩, cov⟩, fun s e => ?_,
                ih.flight, ih.last, ih.after⟩
              obtain ⟨x, y, _⟩ := ih.owed s e
              exact ⟨x, y, fun nf => absurd rfl nf⟩
            · simp at f
          · exact ih
  | @beacon h _ ih =>
    have cover : ∀ base, Covered p h base →
        Covered p { h with last := some h.now, flight := h.now :: h.flight } base := by
      intro base cov
      rcases cov with ⟨b, m, x⟩ | ⟨old, le⟩
      · exact .inl ⟨b, by simp [m], x⟩
      · by_cases lt : base ≤ h.now
        · exact .inl ⟨h.now, by simp, lt, le⟩
        · refine .inr ⟨fun q e => ?_, le⟩
          simp only [Option.some.injEq] at e; omega
    refine ⟨fun e => ⟨(ih.frozen e).1, cover _ (ih.frozen e).2⟩, fun s e => ?_, ?_, ?_, ih.after⟩
    · obtain ⟨a, b, cov⟩ := ih.owed s e
      exact ⟨a, b, fun nf nc => cover _ (cov nf nc)⟩
    · intro b m
      rcases List.mem_cons.1 m with rfl | m
      · exact ⟨Nat.le_refl _, fun _ => Nat.le_add_right _ _⟩
      · exact ih.flight b m
    · intro q e
      simp only [Option.some.injEq] at e; simp only; omega
  | @answer h b _ _ ih =>
    by_cases live : h.machine.state = .closed
    · have same := (closed_stays c h.machine live .mediaEvidence h.now).1
      simp only [same]
      refine ⟨fun e => by simp [live] at e, fun s e => ?_,
        fun b m => ih.flight b (List.mem_of_mem_erase m), ih.last, ih.after⟩
      obtain ⟨x, y, _⟩ := ih.owed s e
      exact ⟨x, y, fun _ nc => absurd live nc⟩
    · obtain ⟨none, thawed⟩ := evidence_clears c ship.sender h.machine h.now live
      exact ⟨fun e => absurd e thawed, fun s e => by simp only [none] at e; simp at e,
        fun b m => ih.flight b (List.mem_of_mem_erase m), ih.last, ih.after⟩
  | @lose h b _ _ early ih =>
    have cover : ∀ base, p.since ≤ base → Covered p h base →
        Covered p { h with flight := h.flight.erase b } base := by
      intro base le cov
      rcases cov with ⟨b', m, x⟩ | old
      · exact .inl ⟨b', (List.mem_erase_of_ne (by omega)).2 m, x⟩
      · exact .inr old
    refine ⟨fun e => ⟨(ih.frozen e).1, cover _ (Nat.le_refl _) (ih.frozen e).2⟩, fun s e => ?_,
      fun b m => ih.flight b (List.mem_of_mem_erase m), ih.last, ih.after⟩
    obtain ⟨x, y, cov⟩ := ih.owed s e
    exact ⟨x, y, fun nf nc => cover _ (Nat.le_max_left _ _) (cov nf nc)⟩
  | @wait h t _ le probe trip ih =>
    have paced : ∀ base, (∀ q, h.last = some q → q ≤ base) →
        (match h.last with | some q => q + gap | none => 0) ≤ base + doubt := by
      intro base old
      cases l : h.last with
      | none => simp
      | some q => have := old q l; simp only [gap, doubt]; omega
    refine ⟨fun e => ?_, fun s e => ?_, fun b m => ⟨?_, trip b m⟩, fun q e => ?_, ?_⟩
    · have e : h.machine.state = .frozen := e
      obtain ⟨⟨s, x, y, z⟩, cov⟩ := ih.frozen e
      refine ⟨⟨s, x, y, by simp only; omega⟩, ?_⟩
      rcases cov with fl | ⟨old, _⟩
      · exact .inl fl
      · refine .inr ⟨old, ?_⟩
        have := probe _ (by simp only [probeAt, e]; rfl)
        have := paced _ old
        simp only; omega
    · have e : h.machine.owed = some s := e
      obtain ⟨x, y, cov⟩ := ih.owed s e
      refine ⟨x, by simp only; omega, fun nf nc => ?_⟩
      rcases cov nf nc with fl | ⟨old, _⟩
      · exact .inl fl
      · refine .inr ⟨old, ?_⟩
        have due : probeAt c h.machine h.last = some (max (s + doubt)
            (match h.last with | some q => q + gap | none => 0)) := by
          have anc : h.machine.anchor c = some s := by
            simp [Machine.anchor, ship.sender, ship.fromSend, e]
          unfold probeAt
          rw [anc]
          simp only at nf nc
          cases st : h.machine.state <;> simp_all
        have := probe _ due
        have := paced _ old
        simp only; omega
    · have := (ih.flight b m).1; simp only; omega
    · have := ih.last q e; simp only; omega
    · have := ih.after; simp only; omega

/-- While every beacon gets through, the session never freezes, whatever else is lost and
however long the client has nothing to report. -/
theorem live_path_never_freezes {c : Config} {p : Promise} {t0 : Nat} (ship : c.Shipped p)
    (always : p.since ≤ t0) {h : Host} (r : Reach c p t0 h) : h.machine.state ≠ .frozen := by
  intro e
  obtain ⟨⟨s, a, b, _⟩, _⟩ := (inv_of_reach ship r).frozen e
  omega

/-- Once the path is back, a freeze is over within the doubt period, the shell's lateness,
and one round trip, even if nothing but the beacons is sent. -/
theorem freeze_ends_soon {c : Config} {p : Promise} {t0 : Nat} (ship : c.Shipped p)
    {h : Host} (r : Reach c p t0 h) (later : p.since + doubt + p.late + p.trip < h.now) :
    h.machine.state ≠ .frozen := by
  intro e
  have inv := inv_of_reach ship r
  have := (inv.frozen e).2.now_le (Nat.le_refl _) inv.flight
  omega

/-- A shell at most 10 ms late and answers within 200 ms meet the shipped 350 ms bar, so a
live session never freezes and a freeze ends within 310 ms of the path's return. -/
theorem shipped_figures : doubt + 10000 + 200000 = 310000 ∧ 310000 < 350000 := by
  simp [doubt]

/-- The promises never stop the clock, so the theorems above are not empty: from every
state the host can reach, time can still pass. -/
theorem time_passes {c : Config} {p : Promise} {t0 : Nat} (trip : 0 < p.trip) {h : Host}
    (r : Reach c p t0 h) : ∃ h', Reach c p t0 h' ∧ h'.now = h.now + 1 := by
  have drain : ∀ (n : Nat) (h : Host), h.flight.length = n → Reach c p t0 h →
      ∃ h', Reach c p t0 h' ∧ h'.now = h.now ∧ h'.flight = [] := by
    intro n
    induction n with
    | zero => intro h e r; exact ⟨h, r, rfl, List.eq_nil_of_length_eq_zero e⟩
    | succ n ih =>
      intro h e r
      cases f : h.flight with
      | nil => simp [f] at e
      | cons b l =>
        have m : b ∈ h.flight := by simp [f]
        have len : (h.flight.erase b).length = n := by
          rw [List.length_erase_of_mem m]; omega
        obtain ⟨h', r', same, empty⟩ := ih _ len (r.answer m)
        exact ⟨h', r', same, empty⟩
  obtain ⟨h1, r1, same, empty⟩ := drain _ h rfl r
  have r2 := r1.beacon
  refine ⟨_, r2.wait (t := h1.now + 1) (Nat.le_succ _) (fun d e => ?_) (fun b m _ => ?_),
    by simp only; omega⟩
  · have : h1.now + gap ≤ d := by
      simp only [probeAt] at e
      split at e
      · simp at e
      · simp only [Option.some.injEq] at e; omega
      · simp only [Option.map_eq_some_iff] at e
        obtain ⟨a, _, e⟩ := e; omega
    simp only [gap] at this; omega
  · simp only [empty, List.mem_singleton] at m; omega

/-- A path that is really dead does freeze it: one bar after the unanswered send. -/
theorem dead_path_freezes (c : Config) (host : c.sender = true) (rule : c.fromSend = true)
    (m : Machine) (streaming : m.state = .active ∨ m.state = .idle) (s now : Nat)
    (owed : m.owed = some s) (bar : s + c.bar ≤ now) (alive : now < m.peerAt + c.liveness) :
    (m.poll c now).1.state = .frozen ∧ Act.freeze ∈ (m.poll c now).2 := by
  have at_bar : m.freezeAt c = some (s + c.bar) := by
    rcases streaming with e | e <;>
      simp [Machine.freezeAt, Machine.limit, Machine.anchor, e, host, rule, owed]
  have open_ : m.state ≠ .closed := by rcases streaming with e | e <;> simp [e]
  unfold Machine.poll
  rw [ite_eq_right open_, ite_eq_right (by omega), at_bar]
  simp [bar, host]

end Lyte.Freeze
