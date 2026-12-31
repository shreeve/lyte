import Lyte

/-!
Writes traces for `LeanArqTests` in `Wire/Tests/LyteWireTests`, which replays them
through a real pair of `ArqEndpoint`s cutting one byte to a segment. The expected
results come from the definitions the theorems are about.

    trace FIRST                      a fresh pair whose first segment is FIRST
    write BYTES                      queue a message
    poll SEQS                        the sender polls; the new segments it cuts
    segment SEQ LAST BYTE RESULT MESSAGES
                                     hand the receiver a segment
    ack CUMULATIVE BITS              the receiver polls; the ACK it writes
    acked CUMULATIVE BITS RESULT N   hand the sender an ACK; N segments, sent or
                                     queued, are then unacknowledged

Lists are joined by dots, `-` when empty; MESSAGES are joined by commas. RESULT is
`accepted`, `duplicate`, `beyond` or `refused`.
-/

open Lyte

structure Run where
  first : Nat
  /-- Every segment queued, and how many have been cut. -/
  sent : Array Frame := #[]
  count : Nat := 0
  tx : Tx
  rx : Rx
  acks : Array Ack := #[]
  random : Nat

abbrev Trace := StateT Run IO

def dots (l : List Nat) : String :=
  if l.isEmpty then "-" else ".".intercalate (l.map toString)

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

/-- `f` at the 257 numbers from `start`, the only ones a ring or a window can hold.
Storing it as a table keeps a long trace from calling through every earlier step. -/
def table (start : Nat) (f : Nat → Option Frame) : Array (Option Frame) :=
  Array.ofFn (n := 257) fun o => f ((start + o.val) % 65536)

def look (start : Nat) (entries : Array (Option Frame)) (s : Nat) : Option Frame :=
  (entries[(s + 65536 - start) % 65536]?).join

def setTx (tx : Tx) : Trace Unit := do
  let entries ← pure (table tx.base tx.slots)
  modify ({ · with tx := { tx with slots := look tx.base entries } })

def setRx (rx : Rx) : Trace Unit := do
  let entries ← pure (table rx.cumulative rx.waiting)
  modify ({ · with rx := { rx with waiting := look rx.cumulative entries } })

def write (size : Nat) : Trace Unit := do
  let mut bytes := #[]
  for _ in [:size] do
    bytes := bytes.push (← draw 256)
  let frames := bytes.mapIdx fun i byte => { last := i + 1 == size, body := [byte] : Frame }
  modify fun s => { s with sent := s.sent ++ frames }
  IO.println s!"write {dots bytes.toList}"

def poll : Trace Unit := do
  let mut cut := #[]
  while (← get).count < (← get).sent.size && (← get).tx.mayCut do
    let s ← get
    cut := cut.push s.tx.next
    setTx (s.tx.cut s.sent[s.count]!)
    modify ({ · with count := s.count + 1 })
  IO.println s!"poll {dots cut.toList}"

def give (seq : Nat) (f : Frame) : Trace Arrival := do
  let (rx, messages, arrival) := (← get).rx.accept seq f
  let word := match arrival with
    | .duplicate => "duplicate"
    | .beyondWindow => "beyond"
    | .accepted => "accepted"
  let done := if messages.isEmpty then "-" else ",".intercalate (messages.map dots)
  IO.println s!"segment {seq} {if f.last then 1 else 0} {dots f.body} {word} {done}"
  setRx rx
  return arrival

def writeAck : Trace Unit := do
  let ack := (← get).rx.ack
  IO.println s!"ack {ack.cumulative} {dots ack.bitmap}"
  modify fun s => { s with acks := s.acks.push ack }

/-- Hands over a segment; anything but one past the window earns an ACK. -/
def segment (seq : Nat) (f : Frame) : Trace Unit := do
  if (← give seq f) != .beyondWindow then writeAck

/-- Segment `i` of the stream, however old. -/
def genuineSegment (i : Nat) : Trace Unit := do
  let s ← get
  segment ((s.first + i) % 65536) s.sent[i]!

def acknowledge (a : Ack) : Trace Unit := do
  let s ← get
  let (word, tx) := match s.tx.acknowledge a with
    | some tx => ("accepted", tx)
    | none => ("refused", s.tx)
  setTx tx
  let left := tx.inFlight + (s.sent.size - s.count)
  IO.println s!"acked {a.cumulative} {dots a.bitmap} {word} {left}"

def lastAck : Trace Unit := do
  if let some a := (← get).acks.back? then acknowledge a

/-- Loss, reordering, and repeats, with `hostile` traffic neither end would send. -/
def churn (hostile : Bool) : Trace Unit := do
  write 1
  poll
  for _ in [:250] do
    let s ← get
    match ← draw (if hostile then 16 else 13) with
    | 0 => write (1 + (← draw 60)); poll
    | 1 | 2 => write (1 + (← draw 3)); poll
    | 3 | 4 | 5 =>
      -- The next few in order.
      let taken := (s.rx.cumulative + 1 + 65536 - s.first) % 65536
      for i in [taken : min s.count (taken + 1 + (← draw 40))] do
        genuineSegment i
    | 6 | 7 | 8 | 9 => genuineSegment (s.count - 1 - (← draw (min s.count 300)))
    | 10 | 11 => lastAck; poll
    | 12 =>
      if s.acks.size > 0 then
        acknowledge s.acks[s.acks.size - 1 - (← draw (min s.acks.size 200))]!
        poll
    | 13 =>
      segment ((s.rx.cumulative + 65536 - 300 + (← draw 900)) % 65536)
        { last := (← draw 2) == 0, body := [← draw 256] }
    | 14 => segment (← draw 65536) { last := false, body := [← draw 256] }
    | _ =>
      let mut bits := []
      for bit in [:← draw 256] do
        if (← draw 4) == 0 then bits := bits ++ [bit]
      acknowledge
        { cumulative := (s.tx.base + 65536 - 300 + (← draw 700)) % 65536, bitmap := bits }

/-- Everything in order for `rounds` windows, through the 16-bit wrap. -/
def march (rounds : Nat) : Trace Unit := do
  for _ in [:rounds] do
    let before := (← get).count
    write 100
    poll
    for i in [before : (← get).count] do
      genuineSegment i
    lastAck

/-- The oldest segment lost while the window fills behind it, then found. -/
def headLost : Trace Unit := do
  write 300
  poll
  for _ in [:3] do
    for i in [1 : (← get).count] do
      genuineSegment i
    lastAck
    poll
  genuineSegment 0
  lastAck
  poll

def trace (first seed : Nat) (t : Trace Unit) : IO Unit := do
  IO.println s!"trace {first}"
  let s := Sys.start first
  discard <| t.run { first, tx := s.tx, rx := s.rx, random := seed }

def main : IO Unit := do
  for first in [0, 65300, 65535] do
    trace first 1 headLost
    trace first 1 (march 6)
  for seed in [:120] do
    let first := if seed % 3 = 0 then 0 else 65536 - seed * 11
    trace first (seed * 7919 + 1) (churn (seed % 2 = 1))
