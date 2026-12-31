import Lyte

/-!
Writes traces for `LeanKeyframeTests` in `Client/Tests/LyteTransportTests`, which replays
them through a real session core, video pipeline, and renderer handoff. The expected
results come from the definitions the theorems are about.

    trace                a fresh client
    arrive KEY           the next frame arrives whole; KEY is 1 for a keyframe
    lose                 the next frame is lost
    demand               something else reports damage
    frame TRIP           the handoff takes a frame off its queue; TRIP is 1 when the
                         renderer had failed
    damage               the handoff takes a damage report off its queue
    give                 the renderer takes one frame
    break                the renderer fails

Every line but `trace` ends with ASKING QUEUED SHOWN: whether an episode is open, how
many messages wait for the handoff, and the last frame the renderer was given since its
last flush, `-` for none.
-/

open Lyte.Keyframe

structure Run where
  sys : Sys := {}
  random : Nat

abbrev Trace := StateT Run IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

/-- Sends every report that is owed: the replay has one thread, so none waits. -/
def told (s : Sys) : Sys :=
  let n := s.floating + if s.owed then 1 else 0
  { s with owed := false, floating := 0, inbox := s.inbox ++ List.replicate n .damage }

def step (word : String) (s : Sys) : Trace Unit := do
  let s := told s
  let shown := match s.shown with
    | none => "-"
    | some n => toString n
  IO.println s!"{word} {if s.gate.isSome then 1 else 0} {s.inbox.length} {shown}"
  if s.torn then throw (IO.userError "the model tore the chain")
  modify ({ · with sys := s })

def arrive (key : Bool) : Trace Unit := do
  step s!"arrive {if key then 1 else 0}" ((← get).sys.arrive key)

/-- The pipeline reports a lost frame itself, and once more through the repair policy. -/
def lose : Trace Unit := do
  let s := (← get).sys.lose
  step "lose" { s with gate := s.gate.demand, floating := s.floating + 1 }

def demand : Trace Unit := do
  let s := (← get).sys
  step "demand" { s with gate := s.gate.demand, floating := s.floating + 1 }

def take (trip : Bool) : Trace Unit := do
  let s := (← get).sys
  match s.inbox with
  | [] => return
  | .frame f :: rest =>
    step s!"frame {if trip then 1 else 0}" (s.takeFrame 4 trip false f rest)
  | .damage :: rest => step "damage" (s.takeDamage rest)

def give : Trace Unit := do
  let s := (← get).sys
  match s.hand.entries with
  | [] => return
  | f :: rest => step "give" (s.give f rest)

def breakDown : Trace Unit := do step "break" (← get).sys.breakDown

/-- Everything interleaves; `lossy` is how many frames in 40 are lost. -/
def churn (lossy : Nat) (stalled : Bool) : Trace Unit := do
  for _ in [:400] do
    match ← draw 16 with
    | 0 | 1 | 2 | 3 | 4 =>
      let roll ← draw 40
      if roll < lossy then lose
      else arrive (roll ≥ 36 || ((← get).sys.gate.isSome && roll ≥ 24))
    | 5 | 6 | 7 | 8 | 9 => take ((← draw 40) == 0)
    | 10 => if (← draw 20) == 0 then demand
    | 11 => if (← draw 20) == 0 then breakDown
    | _ => unless stalled && (← draw 4) != 0 do give

/-- Lets everything land. -/
def settle : Trace Unit := do
  while !(← get).sys.inbox.isEmpty || !(← get).sys.hand.entries.isEmpty do
    take false
    give

def main : IO Unit := do
  let run (seed : Nat) (body : Trace Unit) : IO Unit := do
    IO.println "trace"
    discard <| StateT.run body { random := seed }
  -- A keyframe and the frames behind it, all arriving before the renderer takes any.
  run 1 do
    arrive true; take false; give; lose; take false; take false
    arrive true; arrive false; arrive false
    take false; take false; take false; give; give; give
  -- The opening keyframe is lost.
  run 2 do
    lose; arrive false; arrive false; settle; arrive true; arrive false; settle
  -- A keyframe already sent on when a frame behind it is lost.
  run 3 do
    arrive true; settle; demand; arrive true; take false; take false
    lose; arrive false; give; settle; arrive true; settle
  for seed in [10:130] do
    run seed do
      churn (seed % 4) (seed % 3 == 0)
      settle
      arrive true
      settle
