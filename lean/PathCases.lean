import Lyte

/-!
Writes traces for `LeanPathTests` in `Host/Tests/HostSessionTests`, which replays them
through a real `PathValidator`. The expected results come from the definitions the
theorems are about. Times are nanoseconds.

    path FIRST NOW
    datagram PATH OURS PLACE BYTES TOKEN NOW EVENTS SNAP
    response PATH TOKEN NOW EVENTS SNAP
    advance NOW EVENTS SNAP

PLACE is CHANNEL:INDEX; TOKEN is what the validator draws if it draws one. SNAP is
PRIMARY FALLBACK DEADLINE. Lists are joined by commas; `-` is empty or none.
-/

open Lyte.Path

def orNone (t : Option Nat) : String := (t.map toString).getD "-"
def bit (b : Bool) : String := if b then "1" else "0"

def eventWord : Event → String
  | .challenge path token => s!"challenge:{path}:{token}"
  | .promoted primary fallback => s!"promoted:{primary}:{fallback}"
  | .keyframe => "keyframe"
  | .abandoned path => s!"abandoned:{path}"
  | .expired path => s!"expired:{path}"

abbrev Rand := StateT Nat IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Rand Nat := do
  let next := ((← get) * 25214903917 + 11) % 2 ^ 48
  set next
  return next / 65536 % bound

def shipped : Config := {}

/-- Now, at `due`, either side of it, or some time on. -/
def later (now : Nat) (due : Option Nat) : Rand Nat := do
  let at_ := max now (due.getD now)
  match ← draw 12 with
  | 0 | 1 | 2 => return now
  | 3 | 4 => return at_
  | 5 => return max now (at_ - 1)
  | 6 => return at_ + 1
  | 7 | 8 | 9 | 10 => return now + (← draw 60000000)
  | _ => return now + (← draw 1500000000)

def walk (steps first : Nat) : Rand Unit := do
  let mut now ← draw 1000000000
  let mut v : Validator := { primary := 0 }
  -- The client's next index on each channel, from just short of the 16-bit wrap.
  let mut sent := #[first, first + 20]
  let mut token := 1
  IO.println s!"path 0 {now}"
  for _ in [:steps] do
    now ← later now (v.next shipped)
    let mut head := ""
    let mut r : Validator × List Event := (v, [])
    match ← draw 8 with
    | 0 =>
      r := v.advance shipped now
      head := s!"advance {now}"
    | 1 | 2 =>
      -- Mostly the right answer; sometimes from elsewhere, stale, or guessed.
      let (path, answer) := match v.probe with
        | some p => (p.path, p.token)
        | none => (1, token)
      let other ← draw 4
      let path := if (← draw 6) = 0 then other else path
      let answer := if (← draw 6) = 0 then answer - 1 else answer
      r := v.response shipped path answer now
      head := s!"response {path} {answer} {now}"
    | _ =>
      let other ← draw 4
      let path := if (← draw 3) = 0 then v.primary else other
      let ours := (← draw 8) != 0
      let channel ← draw 2
      -- Usually the next one sent; otherwise a straggler from up to 40 back.
      let next := sent[channel]!
      let place ← match ← draw 6 with
        | 0 => pure none
        | 1 | 2 => pure (some (channel, next - 1 - (← draw 40)))
        | _ => pure (some (channel, next))
      sent := sent.set! channel (next + 1)
      let bytes := #[10, 21, 41, 61, 200, 1147][← draw 6]!
      token := token + 1
      r := v.datagram shipped path ours place bytes token now
      let word := match place with
        | some (c, i) => s!"{c}:{i}"
        | none => "-"
      head := s!"datagram {path} {bit ours} {word} {bytes} {token} {now}"
    v := r.1
    let events := if r.2.isEmpty then "-" else ",".intercalate (r.2.map eventWord)
    IO.println s!"{head} {events} {v.primary} {orNone v.fallback} {orNone (v.next shipped)}"

def main : IO Unit := do
  for seed in [:300] do
    discard <| (walk 120 (if seed % 2 = 0 then 100 else 65480)).run (seed * 7919 + 1)
