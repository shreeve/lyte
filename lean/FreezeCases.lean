import Lyte

/-!
Writes traces for `LeanFreezeTests` in `Host/Tests/HostSessionTests`, which replays them
through `SessionStateMachine` and `SessionLifecycleLane`. The expected results come from
the definitions the theorems are about. Times are microseconds.

    machine SENDER FROMSEND BAR RECOVERY LIVENESS WINDOWS NOW
    apply INPUT NOW ACTIONS SNAP
    poll NOW ACTIONS SNAP
    lane NOW                           a host's lane with the shipped figures
    drive INPUT NOW ACTIONS LANE       INPUT is `none` for a bare timer pass
    sent NOW LANE
    beacon NOW LANE                    a cadence beacon leaves
    probe NOW TAKEN LANE               whether a probe leaves

SNAP is STATE MODE PREARMED AWAITING CLEAN WHY DEADLINE ANCHOR and LANE is
STATE MODE DEADLINE PROBE. Lists are joined by commas; `-` is empty or none.
-/

open Lyte.Freeze

def words (l : List String) : String := if l.isEmpty then "-" else ",".intercalate l
def bit (b : Bool) : String := if b then "1" else "0"
def orNone (t : Option Nat) : String := (t.map toString).getD "-"

def modeWord : Mode → String
  | .active => "active"
  | .idle => "idle"

def stateWord : State → String
  | .active => "active"
  | .idle => "idle"
  | .frozen => "frozen"
  | .recovery => "recovery"
  | .closed => "closed"

def whyWord : Why → String
  | .here r => s!"here:{r}"
  | .peer r => s!"peer:{r}"
  | .liveness => "liveness"

def actWord : Act → String
  | .sendMode m => s!"mode:{modeWord m}"
  | .sendTeardown r => s!"teardown:{r}"
  | .sendFinalFrame => "final"
  | .armIdr => "arm"
  | .forceIdr => "force"
  | .freeze => "freeze"
  | .resume => "resume"
  | .closed w => s!"closed:{whyWord w}"

def inputWord : Input → String
  | .mediaEvidence => "media"
  | .ctrlEvidence => "ctrl"
  | .mediaSent => "sent"
  | .window clean => s!"window:{bit clean}"
  | .preArm => "prearm"
  | .damage => "damage"
  | .converged => "converged"
  | .finalAcked => "acked"
  | .mode m => s!"mode:{modeWord m}"
  | .teardownHeard r => s!"heard:{r}"
  | .teardownAsked r => s!"asked:{r}"

abbrev Rand := StateT Nat IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Rand Nat := do
  let next := ((← get) * 25214903917 + 11) % 2 ^ 48
  set next
  return next / 65536 % bound

/-- Now, at `due`, either side of it, or some time on. -/
def later (now : Nat) (due : Option Nat) : Rand Nat := do
  let at_ := max now (due.getD now)
  match ← draw 10 with
  | 0 | 1 => return now
  | 2 | 3 | 4 => return at_
  | 5 => return max now (at_ - 1)
  | 6 => return at_ + 1
  | 7 | 8 => return now + (← draw 60000)
  | _ => return now + (← draw 900000)

/-- Any input, with a teardown once in `rare`. -/
def anyInput (rare : Nat) : Rand Input := do
  if (← draw rare) = 0 then
    let reason := (← draw 2) + 1
    return if (← draw 2) = 0 then .teardownHeard reason else .teardownAsked reason
  match ← draw 14 with
  | 0 => return .mediaEvidence
  | 1 => return .ctrlEvidence
  | 2 | 3 | 4 => return .mediaSent
  | 5 | 6 => return .window true
  | 7 => return .window false
  | 8 => return .preArm
  | 9 => return .damage
  | 10 => return .converged
  | 11 | 12 => return .finalAcked
  | _ => return .mode (if (← draw 2) = 0 then .active else .idle)

def snap (c : Config) (m : Machine) : String :=
  s!"{stateWord m.state} {modeWord m.mode} {bit m.preArmed} {bit m.awaiting} {m.clean} \
    {(m.why.map whyWord).getD "-"} {orNone (m.deadline c)} {orNone (m.anchor c)}"

def machine (c : Config) (steps : Nat) : Rand Unit := do
  let mut now := 1000000 + (← draw 1000000)
  let mut m := Machine.start now
  IO.println s!"machine {bit c.sender} {bit c.fromSend} {c.bar} {c.recoveryBar} \
    {c.liveness} {c.windows} {now}"
  for _ in [:steps] do
    now ← later now (m.deadline c)
    if (← draw 3) = 0 then
      let r := m.poll c now
      m := r.1
      IO.println s!"poll {now} {words (r.2.map actWord)} {snap c m}"
    else
      let i ← anyInput 60
      let r := m.apply c i now
      m := r.1
      IO.println s!"apply {inputWord i} {now} {words (r.2.map actWord)} {snap c m}"

def shipped : Config := { sender := true, fromSend := true }

def laneWord (m : Machine) (last : Option Nat) : String :=
  s!"{stateWord m.state} {modeWord m.mode} {orNone (m.deadline shipped)} \
    {orNone (probeAt shipped m last)}"

def lane (steps : Nat) : Rand Unit := do
  let mut now := 1000000 + (← draw 1000000)
  let mut m := Machine.start now
  let mut last : Option Nat := none
  IO.println s!"lane {now}"
  -- The first pass projects the timer.
  IO.println s!"drive none {now} - {laneWord m last}"
  for _ in [:steps] do
    let due ← if (← draw 2) = 0 then pure (m.deadline shipped)
      else pure (probeAt shipped m last)
    now ← later now due
    match ← draw 8 with
    | 0 | 1 =>
      m := (m.apply shipped .mediaSent now).1
      IO.println s!"sent {now} {laneWord m last}"
    | 2 =>
      last := some now
      IO.println s!"beacon {now} {laneWord m last}"
    | 3 | 4 =>
      let taken := match probeAt shipped m last with
        | some t => decide (t ≤ now)
        | none => false
      if taken then last := some now
      IO.println s!"probe {now} {bit taken} {laneWord m last}"
    | 5 =>
      let r := m.poll shipped now
      m := r.1
      let out := r.2.filter fun a => a != .freeze && a != .resume
      IO.println s!"drive none {now} {words (out.map actWord)} {laneWord m last}"
    | _ =>
      let i ← anyInput 100
      let a := m.apply shipped i now
      let r := a.1.poll shipped now
      m := r.1
      let out := (a.2 ++ r.2).filter fun a => a != .freeze && a != .resume
      IO.println s!"drive {inputWord i} {now} {words (out.map actWord)} {laneWord m last}"

def main : IO Unit := do
  for seed in [:240] do
    let c : Config := {
      sender := seed % 3 != 2
      fromSend := seed % 2 = 0
      bar := if seed % 5 = 0 then 2500000 else 350000
      recoveryBar := if seed % 5 = 0 then 2500000 else 2000000
      liveness := if seed % 4 = 0 then 3000000 else 30000000
      windows := seed % 3 + 1 }
    discard <| (machine c 120).run (seed * 7919 + 1)
    discard <| (lane 120).run (seed * 104729 + 3)
