import Lyte.Negotiation

/-!
Writes traces for `LeanNegotiationTests` in `Wire/Tests/LyteWireTests`, which replays
them through `CapabilityDeclaration.decode`, a real pair of `CapabilityNegotiator`s, and
`SessionStateMachine`. The expected results come from the definitions the theorems are
about.

    pair MAP MAP RESULT              a host and a client declare; what each agrees to:
                                     `malformed`, `failed`, or the agreed set
    again MAP RESULT                 one more declaration, at both ends
    update PARAMS HOST CLIENT SIZE   a proposal, at both ends; the client's size after
    flags KEYS                       the flags 9 to 17 agreed, and `images`
    silence BAR                      a fresh host under each rule, at time 0
    evidence T | sent T              what it notes
    poll T SENDS EVIDENCE            whether each rule has frozen it by T

A MAP is `KEY=VALUE` joined by commas, `-` when empty. A key is its encoded bytes joined
by dots. A value is `uN`, `b0`, `b1`, `l` and dotted numbers, or `x` and its encoded
bytes. An agreed set is the MAP of its encoding.
-/

open Lyte

def dots (l : List Nat) : String :=
  if l.isEmpty then "-" else ".".intercalate (l.map toString)

def Val.word : Val → String
  | .uint n => s!"u{n}"
  | .bool b => if b then "b1" else "b0"
  | .ids l => s!"l{dots l}"
  | .other bytes => s!"x{dots bytes}"

def word (m : CapMap) : String :=
  if m.isEmpty then "-"
  else ",".intercalate (m.map fun e => s!"{dots e.1}={Val.word e.2}")

/-- `encodeCbor`, whose sort puts the unknown keys among the known. -/
def encoded (c : Caps) : CapMap :=
  let known : CapMap := [([1], .uint c.minor), ([2], .ids c.codecs), ([3], .ids c.chroma),
    ([4], .bool c.idleSilence), ([5], .ids c.features), ([6], .bool c.audioExpress),
    ([7], .bool c.resume), ([8], .uint c.ceiling)]
  (known ++ c.extra).mergeSort fun x y => decide (x.1 ≤ y.1)

abbrev Trace := StateT Nat IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get) * 25214903917 + 11) % 2 ^ 48
  set next
  return next / 65536 % bound

def pick {α : Type} [Inhabited α] (l : List α) : Trace α := do
  return l[← draw l.length]!

def subset (l : List Nat) : Trace (List Nat) := do
  let mut out := []
  for x in l do
    if (← draw 3) != 0 then out := out ++ [x]
  return out

/-- Mostly ascending. -/
def someIds (l : List Nat) : Trace Val := do
  let kept ← subset l
  return .ids (if (← draw 40) == 0 then kept ++ kept else kept)

/-- Foreign keys, in encoded order: numbers, a byte string, and texts, among them one
letter written two ways that Unicode calls equal. -/
def foreignKeys : List (List Nat) :=
  [[0], [9], [10], [11], [12], [13], [14], [15], [16], [17], [18], [24, 200],
   [25, 1, 0], [32], [65, 7], [98, 195, 169], [99, 101, 204, 129], [130, 1, 2]]

def foreignValues : List Val :=
  [.bool true, .bool true, .bool true, .bool true, .bool false, .uint 1, .ids [],
   .ids [1, 2], .ids [2, 1], .other [246], .other [98, 195, 169],
   .other [99, 101, 204, 129], .other [129, 98, 195, 169],
   .other [129, 99, 101, 204, 129], .other [161, 1, 245]]

/-- A key of 1 to 8, usually present and usually well typed. -/
def known (k : Nat) (v : Trace Val) : Trace CapMap := do
  match ← draw 60 with
  | 0 => return []
  | 1 => return [([k], ← pick foreignValues)]
  | _ => return [([k], ← v)]

def aMap : Trace CapMap := do
  let mut m : CapMap := []
  if (← draw 8) == 0 then m := [([0], ← pick foreignValues)]
  m := m ++ (← known 1 (return .uint (← pick [0, 1, 2, 65535, 65535, 65536])))
  m := m ++ (← known 2 (someIds [1, 2, 77]))
  m := m ++ (← known 3 (someIds [1, 2, 9]))
  for k in [4, 5, 6, 7, 8] do
    if (← draw 5) != 0 then
      m := m ++ (← known k (match k with
        | 5 => someIds [1, 2, 3]
        | 8 => return .uint (← pick [1152, 1153, 1400, 1500, 9000, 2 ^ 32 - 1, 1151, 2 ^ 32])
        | _ => return .bool ((← draw 2) == 0)))
  for k in foreignKeys.drop 1 do
    if (← draw 2) == 0 then
      let plain := [9] ≤ k && k ≤ [17] && (← draw 3) != 0
      m := m ++ [(k, ← if plain then pure (.bool true) else pick foreignValues)]
  -- Now and then two keys out of order, or one repeated.
  match ← draw 60, m with
  | 0, x :: y :: rest => return y :: x :: rest
  | 1, x :: rest => return x :: x :: rest
  | _, _ => return m

/-- A map that usually has common ground with others. -/
def aFriendlyMap : Trace CapMap := do
  let m ← aMap
  let rest := m.filter fun e => ![[0], [1], [2], [3], [8]].contains e.1
  return [([1], .uint (← draw 3)), ([2], .ids [1]), ([3], .ids [1, 2])] ++
    rest.filter (·.1 < [8]) ++ [([8], .uint (← pick [1152, 1300, 1500]))] ++
    rest.filter fun e => [8] < e.1

def outcome : Answer → String
  | .agreed c => word (encoded c)
  | .failed => "failed"
  | .refused => "refused"
  | .accepted => "accepted"
  | .rejected => "rejected"

def declareAgain (host client : Negotiator) : Trace (Negotiator × Negotiator) := do
  let m ← if (← draw 2) == 0 then aMap else aFriendlyMap
  match Caps.decode m with
  | none =>
    IO.println s!"again {word m} malformed"
    return (host, client)
  | some c =>
    let (host, a) := host.declaration c
    let (client, b) := client.declaration c
    if a != b then throw <| IO.userError "a settled negotiator answered"
    IO.println s!"again {word m} {outcome a}"
    return (host, client)

def propose (host client : Negotiator) : Trace (Negotiator × Negotiator) := do
  let sizes := [.uint 1152, .uint 1151, .uint 1200, .uint 1300, .uint 1301, .uint 1500,
    .uint (2 ^ 32), .bool true]
  let one := (8, ← pick sizes)
  let params ← match ← draw 6 with
    | 0 => pure [(3, .ids [2]), one]
    | 1 => pure [one, (17, .bool true)]
    | _ => pure [one]
  let (host, a) := host.update params
  let (client, b) := client.update params
  let m := word (params.map fun p => ([p.1], p.2))
  IO.println s!"update {m} {outcome a} {outcome b} {client.operative}"
  return (host, client)

def pair (friendly : Bool) : Trace Unit := do
  let make := if friendly then aFriendlyMap else aMap
  let (x, y) := (← make, ← make)
  match Caps.decode x, Caps.decode y with
  | some a, some b =>
    let (host, atHost) := Negotiator.declaration { client := false, mine := a } b
    let (client, atClient) := Negotiator.declaration { client := true, mine := b } a
    if atHost != atClient then throw <| IO.userError "the ends disagree"
    IO.println s!"pair {word x} {word y} {outcome atHost}"
    if let some c := host.agreed then
      let on := (List.range 18).filter fun k => 9 ≤ k && c.flag k
      IO.println s!"flags {dots on} {if c.images then 1 else 0}"
    let mut ends := (host, client)
    for _ in [:← draw 5] do
      ends ← if (← draw 3) == 0 then declareAgain ends.1 ends.2 else propose ends.1 ends.2
  | a, b =>
    IO.println s!"pair {word x} {word y} {if a.isNone then "malformed" else "-"},{
      if b.isNone then "malformed" else "-"}"

/-- Evidence and sends at random gaps, each rule polled until both have frozen. -/
def silence : Trace Unit := do
  let bar ← pick [350, 350, 500]
  IO.println s!"silence {bar}"
  let mut sends : Silence := { bySends := true, heardAt := 0 }
  let mut evidence : Silence := { bySends := false, heardAt := 0 }
  let mut now := 0
  let mut frozen := (false, false)
  for _ in [:40] do
    now := now + (← pick [0, 1, 40, 100, 349, 350, 2000])
    -- Each rule is polled before anything new is noted, as the host's timer does.
    frozen := (frozen.1 || sends.frozen bar now, frozen.2 || evidence.frozen bar now)
    IO.println s!"poll {now} {if frozen.1 then 1 else 0} {if frozen.2 then 1 else 0}"
    if frozen.1 then break
    let m ← if (← draw 3) == 0 then pure (Moment.sent now) else pure (Moment.evidence now)
    IO.println (match m with | .evidence t => s!"evidence {t}" | .sent t => s!"sent {t}")
    (sends, evidence) := (sends.note m, evidence.note m)

def main : IO Unit := do
  for seed in [:3000] do
    discard <| (pair (seed % 3 != 0)).run (seed * 7919 + 1)
  for seed in [:600] do
    discard <| silence.run (seed * 104729 + 1)
