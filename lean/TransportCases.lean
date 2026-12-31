import Lyte

/-!
Writes traces for `LeanTransportTests` in `Wire/Tests/LyteWireTests`, which replays
them through a real pair of `NoiseTransport`s. The expected result on each line
comes from the definitions the theorems are about.

    trace                 a fresh pair
    send SEQ COUNTER      seal at SEQ; COUNTER is `-` when `seal` must refuse
    deliver N RESULT      hand over the Nth datagram sealed in this trace
    forge SEQ RESULT      a datagram at SEQ that authenticates under no counter

RESULT is `accepted`, `replayed`, `stale` or `unauthentic`.
-/

open Lyte

structure Run where
  sender : Tracker := {}
  receiver : Tracker := {}
  sealed : Array Nat := #[]
  random : Nat

abbrev Trace := StateT Run IO

def Lyte.Result.word : Result → String
  | .accepted _ => "accepted"
  | .replayed => "replayed"
  | .stale => "stale"
  | .unauthentic => "unauthentic"

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

/-- Seals `jump` places past the last seal. -/
def sendAhead (jump : Nat) : Trace Unit := do
  let s ← get
  let seq := (s.sender.highest.getD 0 + jump) % 65536
  match send s.sender seq with
  | none => IO.println s!"send {seq} -"
  | some (c, sender) =>
    IO.println s!"send {seq} {c}"
    set { s with sender, sealed := s.sealed.push c }

def deliver (n : Nat) : Trace Unit := do
  let s ← get
  let (result, receiver) := receive s.receiver (genuine s.sealed[n]!)
  IO.println s!"deliver {n} {result.word}"
  set { s with receiver }

def deliverLast : Trace Unit := do deliver ((← get).sealed.size - 1)

def forge (seq : Nat) : Trace Unit := do
  let s ← get
  let (result, receiver) := receive s.receiver { seq, sealedAt := none }
  IO.println s!"forge {seq} {result.word}"
  set { s with receiver }

/-- Moves the sender `gap` places on without delivering anything. -/
def lose (gap : Nat) : Trace Unit := do
  let mut left := gap
  while left > 0 do
    let step := min left 32767
    sendAhead step
    left := left - step

/-- A full window, then a gap, then enough traffic to recover across it. -/
def recovery (gap : Nat) : Trace Unit := do
  for i in [:80] do
    sendAhead (if i = 0 then 0 else 1)
    deliverLast
  lose gap
  deliverLast
  for _ in [:90] do
    sendAhead 1
    deliverLast

/-- One datagram, the refusals that arm the resync (or one too few), then a real
datagram `gap` ahead. -/
def edge (refusals gap : Nat) : Trace Unit := do
  sendAhead 5
  deliverLast
  for _ in [:refusals] do
    forge 6
  lose gap
  deliverLast

/-- Loss, reordering, repeats, forgeries, and jumps on both sides of the limit. -/
def churn : Trace Unit := do
  sendAhead (← draw 65536)
  for _ in [:200] do
    match ← draw 12 with
    | 0 => sendAhead (← draw 65536)
    | 1 => sendAhead (32760 + (← draw 16))
    | 2 | 3 => sendAhead (1 + (← draw 80))
    | 4 | 5 | 6 => sendAhead 1
    | 7 | 8 => deliverLast
    | 9 | 10 =>
      let size := (← get).sealed.size
      deliver (size - 1 - (← draw (min size 80)))
    | _ =>
      let newest := (← get).receiver.highest.getD 0
      forge ((newest + 65536 - 70 + (← draw 140)) % 65536)

def trace (seed : Nat) (t : Trace Unit) : IO Unit := do
  IO.println "trace"
  discard <| t.run { random := seed }

def main : IO Unit := do
  for gap in [1, 63, 64, 65, 32767, 32768, 40000, 65471, 65472, 65473, 65500, 65535,
      65536, 65537, 131000, 131072, 200000, 327600, 327679, 327680, 327681, 400000] do
    trace 0 (recovery gap)
  for refusals in [7, 8] do
    for gap in [32768, 65535, 65536, 65537, 327679, 327680, 327681] do
      trace 0 (edge refusals gap)
  for seed in [:300] do
    trace (seed * 7919 + 1) churn
