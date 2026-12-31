import Lyte
import Std.Data.HashMap

/-!
Writes traces for `LeanOneShotTests` in `Wire/Tests/LyteWireTests`, which replays them
through a real pair of `ArqEndpoint`s cutting one byte to a segment. The expected
results come from the definitions the theorems are about. The ordered stream runs over
the same endpoints as group 0, by its own model, so either would show if it disturbed
the other.

    trace LIMIT                      a fresh pair, with room for LIMIT open one-shots
    send BYTES ID                    send a one-shot; the id it gets, or `full`
    write BYTES                      queue a message on the ordered stream
    poll ID:SEQS ...                 the sender polls; the new segments it cuts
    segment ID SEQ LAST BYTE RESULT MESSAGES
                                     hand the receiver a segment
    report ID:CUMULATIVE:BITS ...    the receiver polls; the ACK blocks it writes
    acked ID CUMULATIVE BITS RESULT N
                                     hand the sender an ACK block; N segments, sent or
                                     queued, are then unacknowledged
    expire                           every open one-shot reaches its lifetime

Lists are joined by dots, `-` when empty; MESSAGES are joined by commas.
-/

open Lyte Std

structure Run where
  limit : Nat
  random : Nat := 1
  outbox : Outbox
  inbox : Inbox
  shots : HashMap Nat Shot := {}
  rxs : HashMap Nat Rx := {}
  closed : HashMap Nat Nat := {}
  /-- The ordered stream: its segments, how many have been cut, and both ends. -/
  stream : Array Frame := #[]
  count : Nat := 0
  tx : Tx := .fresh
  rx : Rx := .fresh
  /-- Every segment cut, every ACK block written, and the groups owed one. -/
  cuts : Array (Nat × Nat × Frame) := #[]
  acks : Array (Nat × Ack) := #[]
  owed : List Nat := []

abbrev Trace := StateT Run IO

def dots (l : List Nat) : String :=
  if l.isEmpty then "-" else ".".intercalate (l.map toString)

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

/-- `f` at the `size` numbers from `start`, the only ones a ring or a window can hold.
Storing it as a table keeps a long trace from calling through every earlier step. -/
def table (start size : Nat) (f : Nat → Option Frame) : Array (Option Frame) :=
  Array.ofFn (n := size) fun o => f ((start + o.val) % 65536)

def look (start : Nat) (entries : Array (Option Frame)) (s : Nat) : Option Frame :=
  (entries[(s + 65536 - start) % 65536]?).join

def storeTx (tx : Tx) : Trace Tx := do
  let entries ← pure (table tx.base tx.span tx.slots)
  return { tx with slots := look tx.base entries }

def storeRx (rx : Rx) : Trace Rx := do
  let entries ← pure (table rx.cumulative 257 rx.waiting)
  return { rx with waiting := look rx.cumulative entries }

/-- Keeps the new sender, stored as a table; only one-shot `id` has changed. -/
def setOutbox (o : Outbox) (id : Nat) : Trace Unit := do
  let shots ← if id ∈ o.live then do
      let shot := o.shot id
      let tx ← storeTx shot.tx
      pure ((← get).shots.insert id { shot with tx })
    else pure ((← get).shots.erase id)
  modify ({ · with
    shots, outbox := { o with shot := fun x => shots.getD x ⟨[], 0, .fresh⟩ } })

/-- Keeps the new receiver, stored as tables; only one-shot `id` has changed, and the
closed entries at it and half the space away. -/
def setInbox (b : Inbox) (id : Nat) : Trace Unit := do
  let rxs ← if id ∈ b.opened then do
      let rx ← storeRx (b.rx id)
      pure ((← get).rxs.insert id rx)
    else pure ((← get).rxs.erase id)
  let mut closed := (← get).closed
  for x in [id, (id + 32767) % 65536, (id + 32768) % 65536, (id + 32769) % 65536] do
    closed := match b.closed x with
      | some c => closed.insert x c
      | none => closed.erase x
  let kept ← pure closed
  modify ({ · with
    rxs, closed := kept
    inbox := { b with rx := fun x => rxs.getD x .fresh, closed := fun x => kept[x]? } })

def bytes (size : Nat) : Trace (List Nat) := do
  let mut all := #[]
  for _ in [:size] do
    all := all.push (← draw 256)
  return all.toList

/-- Sends a one-shot of `size` segments; its id, unless it is refused. -/
def send (size : Nat) : Trace (Option Nat) := do
  let message ← bytes size
  let o := (← get).outbox
  match o.send (message.map ([·])) with
  | some o' =>
    IO.println s!"send {dots message} {o.next}"
    setOutbox o' o.next
    return some o.next
  | none =>
    IO.println s!"send {dots message} full"
    return none

def write (size : Nat) : Trace Unit := do
  let message ← bytes size
  let frames := message.toArray.mapIdx fun i byte =>
    { last := i + 1 == size, body := [byte] : Frame }
  modify fun s => { s with stream := s.stream ++ frames }
  IO.println s!"write {dots message}"

/-- Cuts all each group may, the ordered stream first and then by id. -/
def poll : Trace Unit := do
  let mut words := #[]
  let mut seqs := #[]
  while (← get).count < (← get).stream.size && (← get).tx.mayCut do
    let s ← get
    let f := s.stream[s.count]!
    seqs := seqs.push s.tx.next
    let tx ← storeTx (s.tx.cut f)
    modify fun r => { r with tx, count := s.count + 1, cuts := r.cuts.push (0, s.tx.next, f) }
  if seqs.size > 0 then words := words.push s!"0:{dots seqs.toList}"
  for id in (← get).outbox.live.toArray.qsort (· < ·) do
    seqs := #[]
    let mut more := true
    while more do
      let o := (← get).outbox
      let shot := o.shot id
      more := shot.cut < shot.pieces.length && shot.tx.mayCut
      if more then
        seqs := seqs.push shot.tx.next
        modify fun r =>
          { r with cuts := r.cuts.push (id, shot.tx.next, segment shot.pieces shot.cut) }
        setOutbox (o.cut id) id
    if seqs.size > 0 then words := words.push s!"{id}:{dots seqs.toList}"
  IO.println (" ".intercalate ("poll" :: words.toList))

def give (id seq : Nat) (f : Frame) : Trace Unit := do
  let s ← get
  let (messages, word) ← if id = 0 then do
      let (rx, messages, arrival) := s.rx.accept seq f
      let rx ← storeRx rx
      modify ({ · with rx })
      pure (messages, Verdict.arrived arrival)
    else do
      let (inbox, messages, verdict) := s.inbox.accept s.limit id seq f
      setInbox inbox id
      pure (messages, verdict)
  let (result, owes) := match word with
    | .closed => ("closed", true)
    | .refused => ("refused", false)
    | .arrived .duplicate => ("duplicate", true)
    | .arrived .beyondWindow => ("beyond", false)
    | .arrived .accepted => ("accepted", true)
  if owes && !s.owed.contains id then modify fun r => { r with owed := id :: r.owed }
  let done := if messages.isEmpty then "-" else ",".intercalate (messages.map dots)
  IO.println s!"segment {id} {seq} {if f.last then 1 else 0} {dots f.body} {result} {done}"

def report : Trace Unit := do
  let s ← get
  let mut words := #[]
  for id in s.owed.toArray.qsort (· < ·) do
    if let some a := if id = 0 then some s.rx.ack else s.inbox.report id then
      words := words.push s!"{id}:{a.cumulative}:{dots a.bitmap}"
      modify fun r => { r with acks := r.acks.push (id, a) }
  modify ({ · with owed := [] })
  IO.println (" ".intercalate ("report" :: words.toList))

def acknowledge (id : Nat) (a : Ack) : Trace Unit := do
  let s ← get
  let word ← if id = 0 then do
      match s.tx.acknowledge a with
      | some tx =>
        let tx ← storeTx tx
        modify ({ · with tx })
        pure "taken"
      | none => pure "refused"
    else do
      let (o, reply) := s.outbox.acknowledge id a
      setOutbox o id
      pure <| match reply with
        | .late => "late"
        | .unknown => "unknown"
        | .refused => "refused"
        | .taken => "taken"
        | .finished => "finished"
  let s ← get
  let mut left := s.tx.inFlight + (s.stream.size - s.count)
  for id in s.outbox.live do
    let shot := s.outbox.shot id
    left := left + shot.tx.inFlight + (shot.pieces.length - shot.cut)
  IO.println s!"acked {id} {a.cumulative} {dots a.bitmap} {word} {left}"

def expire : Trace Unit := do
  report
  for id in (← get).inbox.opened do
    setInbox ((← get).inbox.close id) id
  IO.println "expire"

/-- Hands over every segment cut since number `from'`, but those of `lost`. -/
def deliverSince (from' : Nat) (lost : Option Nat := none) : Trace Unit := do
  let cuts := (← get).cuts
  for i in [from' : cuts.size] do
    let (id, seq, f) := cuts[i]!
    if some id != lost then give id seq f

def acknowledgeSince (from' : Nat) : Trace Unit := do
  let acks := (← get).acks
  for i in [from' : acks.size] do
    acknowledge acks[i]!.1 acks[i]!.2

/-- Loss, reordering, and repeats, with `hostile` traffic neither end would send. -/
def churn (hostile : Bool) : Trace Unit := do
  write 1
  poll
  for _ in [:250] do
    let s ← get
    match ← draw (if hostile then 20 else 17) with
    | 0 => discard <| send (1 + (← draw 200)); poll
    | 1 | 2 | 3 => discard <| send (1 + (← draw 4)); poll
    | 4 => write (1 + (← draw 20)); poll
    | 5 | 6 | 7 =>
      -- What one group has sent and is still owed an ACK for, in order.
      let live := 0 :: s.outbox.live
      let id := live[← draw live.length]!
      let from' := s.cuts.size - min s.cuts.size 600
      for i in [from' : s.cuts.size] do
        let (id', seq, f) := s.cuts[i]!
        if id' = id && (← draw 12) != 0 then give id seq f
    | 8 | 9 | 10 =>
      let (id, seq, f) := s.cuts[s.cuts.size - 1 - (← draw (min s.cuts.size 60))]!
      give id seq f
    | 11 =>
      let (id, seq, f) := s.cuts[← draw s.cuts.size]!
      give id seq f
    | 12 | 13 => report
    | 14 | 15 =>
      report
      let acks := (← get).acks
      for i in [acks.size - min acks.size 6 : acks.size] do
        if (← draw 5) != 0 then acknowledge acks[i]!.1 acks[i]!.2
      poll
    | 16 =>
      if (← draw 4) = 0 then expire
      else if s.acks.size > 0 then
        let (id, a) := s.acks[← draw s.acks.size]!
        acknowledge id a
        poll
    | 17 =>
      let live := s.outbox.live
      if live.length > 0 then
        let id := live[← draw live.length]!
        let mut bits := []
        for bit in [:← draw 256] do
          if (← draw 4) == 0 then bits := bits ++ [bit]
        acknowledge id
          { cumulative := ((s.outbox.shot id).tx.base + 65536 - 100 + (← draw 300)) % 65536
            bitmap := bits }
    | 18 =>
      acknowledge ((s.outbox.next + (← draw 300)) % 65535 + 1) { cumulative := 0, bitmap := [] }
    | _ =>
      let opened := s.inbox.opened
      if opened.length > 0 then
        let id := opened[← draw opened.length]!
        give id (((s.inbox.rx id).cumulative + 257 + (← draw 30000)) % 65536)
          { last := false, body := [0] }

/-- `rounds` of 50 one-shots, each delivered and acknowledged but `lost`, with one from
long before delivered again. -/
def march (rounds : Nat) (lost : Option Nat := none) : Trace Unit := do
  for _ in [:rounds] do
    let cutsBefore := (← get).cuts.size
    let acksBefore := (← get).acks.size
    for _ in [:50] do
      discard <| send 1
    poll
    deliverSince cutsBefore lost
    let cuts := (← get).cuts
    let (id, seq, f) := cuts[cuts.size - 1 - (← draw (min cuts.size 24000))]!
    if some id != lost then give id seq f
    report
    acknowledgeSince acksBefore

/-- The segments on both sides of where the receiver forgets, delivered again. -/
def edge : Trace Unit := do
  let cuts := (← get).cuts
  for back in [32760 : 32776] do
    let (id, seq, f) := cuts[cuts.size - 1 - back]!
    give id seq f
  report

/-- Ids through the wrap, with one one-shot lost until the sender may go no further. -/
def aroundTheIds : Trace Unit := do
  march 1240
  edge
  let lost ← send 1
  let at' := (← get).cuts.size
  poll
  march 164 lost
  let (id, seq, f) := (← get).cuts[at']!
  give id seq f
  let acksBefore := (← get).acks.size
  report
  acknowledgeSince acksBefore
  march 100
  edge

def trace (limit seed : Nat) (t : Trace Unit) : IO Unit := do
  IO.println s!"trace {limit}"
  let s : Shots := {}
  discard <| t.run { limit, outbox := s.outbox, inbox := s.inbox, random := seed }

def main : IO Unit := do
  trace 4 1 aroundTheIds
  for seed in [:100] do
    trace (1 + seed % 4) (seed * 7919 + 1) (churn (seed % 2 = 1))
