import Lyte

/-!
Writes traces for `LeanLedgerTests` in `SystemTests/Tests/LyteClientHostTests`, which replays
them through a real `SeqGapTracker`, the report codec, and a real `RateEstimator`. The expected
results come from the definitions the theorems are about. Times are nanoseconds.

    trace RECEIVED MISSING        a new session, whose totals start from these
    arrive N RECEIVED MISSING     datagram N, and the client's totals after it
    report                        the client makes its next report; they count from 0
    hear NOW I LOST COUNTED       report I reaches the host
-/

open Lyte.Ledger

structure State where
  tracker : Tracker := {}
  host : Host := {}
  /-- What the totals start from, to take them through the 32-bit wrap. -/
  start : Nat × Nat
  made : Array Totals := #[]
  /-- Reports on their way. -/
  flying : List Nat := []
  /-- Datagrams on their way, and the next to be sent. -/
  sent : List Nat := []
  next : Nat
  now : Nat := 0
  random : Nat

abbrev Trace := StateT State IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let s ← get
  let random := (s.random * 25214903917 + 11) % 2 ^ 48
  set { s with random }
  return random / 65536 % bound

/-- Takes one of these, mostly the oldest when the path is calm. -/
def pick (from_ : List Nat) (wild : Nat) : Trace (Option Nat) := do
  let any ← draw (max from_.length 1)
  let at_ := if (← draw 10) < wild then any else from_.length - 1
  return from_[at_]?

def arrive (n : Nat) : Trace Unit := do
  modify fun s => { s with tracker := s.tracker.record n }
  let t := (← get).tracker
  IO.println s!"arrive {n} {t.received} {t.missing}"

def hear (i : Nat) : Trace Unit := do
  let s ← get
  let host := s.host.ingest s.now s.made[i]!
  set { s with host }
  IO.println s!"hear {s.now} {i} {host.lost} {host.counted}"

def walk (steps wild loss : Nat) : Trace Unit := do
  for _ in [:steps] do
    match ← draw 16 with
    | 0 | 1 | 2 | 3 | 4 =>
      modify fun s => { s with sent := s.next :: s.sent, next := s.next + 1 }
      if (← draw 100) < loss then modify fun s => { s with sent := s.sent.tail }
      -- Now and then the numbers leap, and what was on its way comes too late to tell.
      if (← draw 400) = 0 then
        let leap ← draw 9000
        modify fun s => { s with next := s.next + leap }
    | 5 | 6 | 7 | 8 | 9 | 10 =>
      if let some n ← pick (← get).sent wild then
        arrive n
        -- Some come twice.
        if (← draw 20) != 0 then modify fun s => { s with sent := s.sent.erase n }
    | 11 | 12 =>
      let s ← get
      let totals := (BitVec.ofNat 32 (s.start.1 + s.tracker.received),
        BitVec.ofNat 32 (s.start.2 + s.tracker.missing))
      IO.println "report"
      set { s with made := s.made.push totals, flying := s.made.size :: s.flying }
      if (← draw 8) = 0 then modify fun s => { s with flying := s.flying.tail }
    | _ =>
      if let some i ← pick (← get).flying wild then
        hear i
        modify fun s => { s with flying := s.flying.erase i }
    let wait ← match ← draw 200 with
      | 0 => pure 1000000000
      | 1 => pure 1000000001
      | 2 => draw 2000000000
      | _ => draw 12000000
    if (← draw 3) != 0 then modify fun s => { s with now := s.now + wait }

def main : IO Unit := do
  for seed in [0:60] do
    let start := if seed % 3 = 0 then (2 ^ 32 - 200, 2 ^ 32 - 20) else (0, 0)
    IO.println s!"trace {start.1} {start.2}"
    discard <| StateT.run (walk 1200 (seed % 5 * 2) (seed % 4 * 5))
      { start, next := if seed % 2 = 0 then 65400 else 7, random := seed }
