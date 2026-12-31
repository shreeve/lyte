import Lyte.Setup

/-!
Writes traces for `LeanSetupTests` in `SystemTests/Tests/LyteClientHostTests`, which
replays them through real `ClientHandshakeInitiator`s, one `HandshakeAcceptor`, and the
`Session`s it answers with. The expected results come from the definitions the theorems
are about. Times are nanoseconds, in whole microseconds.

    host SECRET ENTER LEAVE          a fresh listener: cookies on or off, and the
                                     flood thresholds
    dial D ATTEMPTS INTERVAL T       client D begins; its first message is D's
    tick D T RESULT                  `wait`, `retransmit`, or `exhausted`
    first D REAL ADDRESS PORT T COOKIE REPLY MODE LIVE
                                     D's first message reaches the host, altered when
                                     REAL is 0; for a D never dialed it is junk
    challenge D K RESULT             challenge K reaches client D: `reply` or `ignored`
    message2 D S RESULT              session S's answer reaches client D
    sealed D S OPENS LIVE            client D, in session S, sends one sealed datagram
    expire T LIVE                    the shell's check for an abandoned answer
    close                            the session ends

COOKIE is `-`, a challenge's number, or that number and `x` for one altered. REPLY is
`message2:S`, `offPath`, `busy`, `known`, `challenge`, `throttled`, `invalid`, or
`failed`. MODE is whether the gate then demands cookies. LIVE is the host's session, with
`!` once it is confirmed, or `-`.
-/

open Lyte.Setup

structure Client where
  dial : Dial
  tuple : Tuple
  joined : Option Nat := none
  deriving Inhabited

structure Run where
  host : Host := .fresh {}
  /-- By dial; `none` for one that is only junk. -/
  clients : Array (Option Client) := #[]
  /-- Which dial each session answers. -/
  sessions : Array Nat := #[]
  cookies : Array Cookie := #[]
  now : Nat := 1000000
  random : Nat

abbrev Trace := StateT Run IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

def pick {α : Type} [Inhabited α] (l : List α) : Trace α := do
  return l[← draw l.length]!

def later (micros : Nat) : Trace Unit := modify fun s => { s with now := s.now + micros * 1000 }

def live (h : Host) : String :=
  match h.live with
  | some a => s!"{a.session}{if a.confirmed then "!" else ""}"
  | none => "-"

def bit (b : Bool) : Nat := if b then 1 else 0

def start (config : GateConfig) : Trace Unit := do
  IO.println s!"host {bit config.secret} {config.enter} {config.leave}"
  modify fun s => { host := .fresh config, random := s.random }

def dial (tuple : Tuple) (attempts interval : Nat) : Trace Nat := do
  let s ← get
  let d := s.clients.size
  IO.println s!"dial {d} {attempts} {interval} {s.now}"
  set { s with clients := s.clients.push (some { dial := { attempts, interval, sentAt := s.now }, tuple }) }
  return d

/-- A dial number whose first message is junk. -/
def junk : Trace Nat := do
  let s ← get
  set { s with clients := s.clients.push none }
  return s.clients.size

def setClient (d : Nat) (c : Client) : Trace Unit :=
  modify fun s => { s with clients := s.clients.set! d (some c) }

def tick (d : Nat) : Trace Tick := do
  let s ← get
  let some c := s.clients[d]! | return .wait
  let (dial, result) := c.dial.tick s.now
  setClient d { c with dial }
  let word := match result with
    | .wait => "wait" | .retransmit => "retransmit" | .exhausted => "exhausted"
  IO.println s!"tick {d} {s.now} {word}"
  return result

/-- Hands the host a first message; a new challenge gets the next number. -/
def first (d : Nat) (tuple : Tuple) (real : Bool := true) (cookie : Option Nat := none)
    (altered : Bool := false) : Trace Reply := do
  let s ← get
  let real := real && s.clients[d]!.isSome
  let presented := cookie.map fun k => { s.cookies[k]! with proof := !altered }
  let (host, reply) := s.host.initiation s.now tuple { dial := d, genuine := real } presented
  let word := match reply with
    | .message2 _ x => s!"message2:{x}"
    | .offPath => "offPath"
    | .busy => "busy"
    | .refused .known => "known"
    | .refused (.challenge _) => "challenge"
    | .refused .throttled => "throttled"
    | .refused .invalid => "invalid"
    | .refused _ => "failed"
  let shown := match cookie with
    | some k => s!"{k}{if altered then "x" else ""}"
    | none => "-"
  IO.println s!"first {d} {bit real} {tuple.address} {tuple.port} {s.now} {shown} {word} {
    bit host.acceptor.gate.cookieMode} {live host}"
  let cookies := match reply with
    | .refused (.challenge c) => s.cookies.push c
    | _ => s.cookies
  let sessions := if host.next > s.host.next then s.sessions.push d else s.sessions
  set { s with host, cookies, sessions }
  return reply

def challenge (d k : Nat) : Trace Bool := do
  let some c := (← get).clients[d]! | return false
  let (dial, answered) := c.dial.challenge
  setClient d { c with dial }
  IO.println s!"challenge {d} {k} {if answered then "reply" else "ignored"}"
  return answered

def message2 (d x : Nat) : Trace Unit := do
  let s ← get
  let some c := s.clients[d]! | return
  let (dial, reading) := c.dial.message2 (s.sessions[x]! == d)
  let word := match reading with
    | .ignored => "ignored" | .rejected => "rejected" | .established => "established"
  IO.println s!"message2 {d} {x} {word}"
  setClient d { c with dial, joined := if reading = .established then some x else c.joined }

def sealed (d : Nat) : Trace Unit := do
  let s ← get
  let some c := s.clients[d]! | return
  let some x := c.joined | return
  let (host, opened) := s.host.sealed x
  IO.println s!"sealed {d} {x} {bit opened} {live host}"
  set { s with host }

def expire : Trace Unit := do
  let s ← get
  let host := s.host.expire s.now
  IO.println s!"expire {s.now} {live host}"
  set { s with host }

def close : Trace Unit := do
  IO.println "close"
  modify fun s => { s with host := s.host.close }

/-- One send by client `d` with every answer to it delivered, unless `drop` loses it. -/
def exchange (d : Nat) (drop : Nat → Trace Bool) : Trace Unit := do
  let some c := (← get).clients[d]! | return
  if ← drop 0 then return
  let mut reply ← first d c.tuple
  if let .refused (.challenge _) := reply then
    let k := (← get).cookies.size - 1
    if ← drop 1 then return
    unless ← challenge d k do return
    if ← drop 2 then return
    reply ← first d c.tuple (cookie := some k)
  if let .message2 _ x := reply then
    if ← drop 3 then return
    message2 d x
    if ← drop 4 then return
    sealed d

/-- A client's whole schedule over a network that loses each datagram with odds
`lost` in ten, and from send `heal` on loses none. -/
def schedule (attempts interval lost heal : Nat) : Trace Unit := do
  let d ← dial ⟨← draw 4, ← draw 3⟩ attempts interval
  let mut send := 0
  let mut waiting := true
  while waiting do
    let losing := send < heal
    exchange d fun _ => return losing && (← draw 10) < lost
    let some c := (← get).clients[d]! | return
    if c.joined.isSome then return
    later (interval / 1000 / 2)
    expire
    discard <| tick d
    later (interval / 1000 / 2)
    expire
    waiting := (← tick d) == .retransmit
    send := send + 1

def anyTuple : Trace Tuple := return ⟨← draw 4, ← draw 2⟩

/-- Everything out of order: old messages, altered ones, wrong addresses, junk. -/
def churn (steps : Nat) : Trace Unit := do
  for _ in [:3] do
    discard <| dial (← anyTuple) 3 700000000
  for _ in [:steps] do
    let s ← get
    let d := s.clients.size - 1 - (← draw (min s.clients.size 5))
    match ← draw 20 with
    | 0 | 1 => discard <| dial (← anyTuple) (1 + (← draw 5)) (← pick [700000000, 2000000000])
    | 2 => discard <| first (← junk) (← anyTuple)
    | 3 => discard <| first d (← anyTuple) (real := false)
    | 4 | 5 | 6 =>
      if let some c := s.clients[d]! then discard <| first d c.tuple
    | 7 => discard <| first d (← anyTuple)
    | 8 | 9 =>
      if s.cookies.size > 0 then
        let k := s.cookies.size - 1 - (← draw (min s.cookies.size 4))
        let c := s.cookies[k]!
        match ← draw 6 with
        | 0 => discard <| first d (← anyTuple) (cookie := some k)
        | 1 => discard <| first c.first.dial c.tuple (cookie := some k) (altered := true)
        | _ => discard <| first c.first.dial c.tuple (real := c.first.genuine) (cookie := some k)
    | 10 =>
      if s.cookies.size > 0 then
        discard <| challenge d (s.cookies.size - 1 - (← draw (min s.cookies.size 4)))
    | 11 | 12 | 13 =>
      if s.sessions.size > 0 then
        let x := s.sessions.size - 1 - (← draw (min s.sessions.size 3))
        message2 (if (← draw 4) == 0 then d else s.sessions[x]!) x
    | 14 | 15 => sealed d
    | 16 => discard <| tick d
    | 17 => expire
    | 18 => if (← draw 3) == 0 then close
    | _ => exchange d fun _ => return false
    later (← pick [0, 0, 1, 100, 1000, 20000, 100000, 500000, 700000, 3000000, 12000000])

/-- Junk from many addresses fast enough to engage the cookie dial, with an honest
client dialing through it. -/
def flood (count gap : Nat) : Trace Unit := do
  for i in [:count] do
    discard <| first (← junk) ⟨10 + i % 200, i⟩
    later gap
    if i % 40 = 39 then schedule 3 700000000 0 0
  later 2000000
  schedule 3 700000000 0 0

/-- More cookies, addresses, and answered dials than the memories hold. -/
def overflow : Trace Unit := do
  start { enter := 1, leave := 0 }
  let mut held := #[]
  for i in [:300] do
    let j ← junk
    discard <| first j ⟨i, 7⟩
    let k := (← get).cookies.size - 1
    discard <| first j ⟨i, 7⟩ (cookie := some k)
    held := held.push (j, i, k)
    later 20000
  for i in [0, 1, 43, 44, 45, 46, 47, 48, 100, 299] do
    let (j, address, k) := held[i]!
    discard <| first j ⟨address, 7⟩ (cookie := some k)
    later 20000
  start {}
  for _ in [:1026] do
    discard <| first (← dial ⟨1, 1⟩ 1 700000000) ⟨1, 1⟩
    later 100000
  for d in [5, 3, 2, 1, 0, 1025, 4] do
    discard <| first d ⟨1, 1⟩
    later 100000

/-- `answer_outlives_dial` and the instants on either side of each limit. -/
def limits : Trace Unit := do
  start {}
  let d ← dial ⟨1, 1⟩ 5 2000000000
  discard <| first d ⟨1, 1⟩
  later 11999999
  expire
  discard <| first d ⟨1, 1⟩
  later 11999999
  expire
  discard <| first d ⟨1, 1⟩
  later 6000001
  expire
  later 1
  expire
  discard <| first d ⟨1, 1⟩
  let e ← dial ⟨1, 1⟩ 5 2000000000
  discard <| first e ⟨1, 1⟩
  later 12000000
  expire
  -- A cookie at the end of its life, and just past it.
  for past in [0, 1] do
    start { enter := 1, leave := 0 }
    let d ← dial ⟨1, 1⟩ 3 700000000
    discard <| first d ⟨1, 1⟩
    later (30000000 + past)
    discard <| first d ⟨1, 1⟩ (cookie := some 0)
  -- An arrival leaves the flood window just after a second.
  for past in [0, 1] do
    start { enter := 2, leave := 1 }
    for wait in [0, 1000000 + past] do
      later wait
      discard <| first (← junk) ⟨1, 1⟩
  -- `delayed_dial_strands_the_next`.
  start {}
  let old ← dial ⟨1, 1⟩ 3 700000000
  let new ← dial ⟨1, 1⟩ 3 700000000
  discard <| first new ⟨1, 1⟩
  discard <| first old ⟨1, 1⟩
  message2 new 0
  sealed new
  later 12000000
  expire
  sealed new
  schedule 3 700000000 0 0

def main : IO Unit := do
  let run (seed : Nat) (t : Trace Unit) : IO Unit := discard <| t.run { random := seed * 7919 + 1 }
  run 0 limits
  run 1 overflow
  for seed in [:60] do
    let config : GateConfig := match seed % 4 with
      | 0 => {}
      | 1 => { secret := false }
      | 2 => { enter := 3, leave := 1 }
      | _ => { enter := 1, leave := 0 }
    run seed do
      start config
      churn 150
    run (seed + 1000) do
      start config
      for _ in [:4] do
        schedule 5 2000000000 (← draw 9) (← draw 5)
        if (← get).host.live.any (·.confirmed) then close
        schedule 3 700000000 (← draw 9) (← draw 3)
        close
  for (count, gap) in [(200, 5000), (200, 30000), (100, 90000)] do
    run count do
      start {}
      flood count gap
    run count do
      start { secret := false }
      flood count gap
