import Lyte

/-!
Writes traces for `LeanRepairTests` in `Client/Tests/LyteClientSessionTests`, which replays
them through a real `ClientNackPolicy` and `ClientIdrRecovery`. The expected results come
from the definitions the theorems are about.

    trace BUDGET DEADLINE RETRY              a fresh policy and recovery
    missing FRAME SHARDS PARITY AGE RTT NOW OUT
    impossible FRAME NOW OUT                 parity cannot save the frame
    repaired FRAME NOW                       a repair shard was used
    decoded FRAME NOW
    gone FRAME NOW OUT
    refused FRAME NOW OUT                    the host refused the repair
    beat NOW FRAMES                          the frames whose repair is overdue
    demand NOW                               damage joins the recovery episode
    healed NOW                               a keyframe ends it
    due NOW 0|1                              whether a request goes now

OUT is `-`, `keyframe`, or the shards asked for, joined by dots.
-/

open Lyte.Repair

structure Run where
  cfg : Config
  retry : Nat
  books : Array (Option Book) := Array.replicate 12 none
  /-- `none` with no episode open, or when its last request went. -/
  episode : Option (Option Nat) := none
  now : Nat := 1000000
  random : Nat

abbrev Trace := StateT Run IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

def dots (l : List Nat) : String :=
  if l.isEmpty then "-" else ".".intercalate (l.map toString)

def word : List Out → String
  | [] => "-"
  | .keyframe :: _ => "keyframe"
  | .nack s :: _ => dots s

def one (f : Nat) (i : In) : Trace (List Out) := do
  let s ← get
  let (book, outs) := step s.cfg s.books[f]! i
  set { s with books := s.books.set! f book }
  return outs

def shards : Trace (List Nat) := do
  let mut out := []
  let share := 1 + (← draw 4)
  for i in [:10] do
    if (← draw 5) < share then out := out ++ [i]
  return out

def beat : Trace Unit := do
  let now := (← get).now
  let mut over := []
  for f in [:12] do
    if (← one f (.beat now)).contains .keyframe then over := over ++ [f]
  IO.println s!"beat {now} {dots over}"

def request : Trace Unit := do
  let s ← get
  let now := s.now
  match ← draw 8 with
  | 0 | 1 =>
    IO.println s!"demand {now}"
    if s.episode.isNone then set { s with episode := some none }
  | 2 =>
    IO.println s!"healed {now}"
    set { s with episode := none }
  | _ =>
    let goes := s.episode.any (due s.retry · now)
    IO.println s!"due {now} {if goes then 1 else 0}"
    if goes then set { s with episode := some (some now) }

def churn : Trace Unit := do
  for _ in [:500] do
    let f ← draw 12
    let now := (← get).now
    match ← draw 16 with
    | 0 | 1 | 2 | 3 =>
      let s ← shards
      let parity ← draw 5
      let age ← draw 220000
      let rtt ← draw 60000
      let outs ← one f (.missing s parity age rtt now)
      IO.println s!"missing {f} {dots s} {parity} {age} {rtt} {now} {word outs}"
    | 4 | 5 => IO.println s!"impossible {f} {now} {word (← one f (.impossible now))}"
    | 6 =>
      discard <| one f (.repaired now)
      IO.println s!"repaired {f} {now}"
    | 7 =>
      discard <| one f (.decoded now)
      IO.println s!"decoded {f} {now}"
    | 8 => IO.println s!"gone {f} {now} {word (← one f (.gone now))}"
    | 9 => IO.println s!"refused {f} {now} {word (← one f (.refused now))}"
    | 10 | 11 => beat
    | _ => request
    let wait ← draw 40000
    modify fun s => { s with now := s.now + wait }

def main : IO Unit := do
  for seed in [0:80] do
    let budget := if seed % 2 = 0 then 250000 else 1000000
    IO.println s!"trace {budget} 250000 500000"
    discard <| StateT.run churn
      { cfg := { budget, deadline := 250000 }, retry := 500000, random := seed }
