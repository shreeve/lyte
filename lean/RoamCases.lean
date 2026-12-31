import Lyte

/-!
Writes traces for `LeanRoamTests` in `Client/Tests/LyteClientCoreTests`, which replays
them through a real `RoamingPolicy`. The expected results come from the definitions the
theorems are about. Times are microseconds.

    roam ADDRESS
    INPUT NOW ACTIONS ADDRESS STATUS DEADLINE

ACTIONS are joined by commas; `-` is empty or none.
-/

open Lyte.Roam

def orNone (t : Option Nat) : String := (t.map toString).getD "-"

def actWord : Act → String
  | .scan => "scan"
  | .dial a found => s!"dial:{a}:{if found then 1 else 0}"
  | .expired => "expired"

def inputWord : Input → String
  | .connect => "connect"
  | .established a => s!"established:{a}"
  | .wentSilent => "silent"
  | .evidence => "evidence"
  | .closed => "closed"
  | .pathChanged => "path"
  | .reconnect => "reconnect"
  | .scanned a => s!"scanned:{orNone a}"
  | .dialFailed => "failed"
  | .tick => "tick"

/-- `RoamingPolicy.status`. -/
def status (p : Policy) : String :=
  match p.dialing with
  | some a => s!"dialing:{a}"
  | none =>
    if p.scanning || !p.alive then "searching"
    else if p.silentSince.isSome then "silent" else "attached"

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
  | 2 | 3 | 4 | 5 => return at_
  | 6 => return max now (at_ - 1)
  | 7 => return at_ + 1
  | 8 => return now + (← draw 500000)
  | _ => return now + (← draw 9000000)

def shipped : Config := {}

/-- Mostly what a driver would report next; anything at all once in `wild`. -/
def choose (p : Policy) (wild : Nat) : Rand Input := do
  let sight : Rand (Option Nat) := do
    match ← draw 4 with
    | 0 => return none
    | 1 => return some (← draw 3)
    | _ => return some p.address
  if (← draw wild) = 0 then
    match ← draw 9 with
    | 0 => return .connect
    | 1 => return .established (← draw 3)
    | 2 => return .wentSilent
    | 3 => return .evidence
    | 4 => return .closed
    | 5 => return .pathChanged
    | 6 => return .reconnect
    | 7 => return .scanned (← sight)
    | _ => return .dialFailed
  if p.scanInFlight && (← draw 3) = 0 then return .scanned (← sight)
  if let some a := p.dialing then
    match ← draw 6 with
    | 0 => return .established a
    | 1 | 2 => return .dialFailed
    | _ => pure ()
  if p.alive then
    match ← draw 8 with
    | 0 | 1 => return .wentSilent
    | 2 => return .pathChanged
    | 3 => return if (← draw 3) = 0 then .evidence else .tick
    | _ => pure ()
  return .tick

def walk (steps wild : Nat) (fresh : Bool) : Rand Unit := do
  let mut now := 1000000 + (← draw 1000000)
  let mut p := Policy.new shipped 0
  IO.println "roam 0"
  for n in [:steps] do
    now ← later now (p.deadlines shipped).min?
    let i ← if n = 0 && fresh then pure Input.connect else choose p wild
    let r := p.apply shipped i now
    p := r.1
    let acts := if r.2.isEmpty then "-" else ",".intercalate (r.2.map actWord)
    IO.println s!"{inputWord i} {now} {acts} {p.address} {status p} \
      {orNone (p.deadlines shipped).min?}"

def main : IO Unit := do
  for seed in [:400] do
    discard <| (walk 100 (if seed % 4 = 0 then 4 else 40) (seed % 3 = 0)).run (seed * 7919 + 1)
