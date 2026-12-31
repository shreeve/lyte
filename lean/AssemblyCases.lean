import Lyte

/-!
Writes traces for `LeanAssemblyTests` in `Wire/Tests/LyteWireTests`, which replays them
through a real `VideoAssembler` with real erasure coding. The expected results come from
the definitions the theorems are about.

    trace HOLD STALE CAP                      a fresh assembler
    shard NOW FRAME K M SHAPED INDEX EVENTS HELD
                                              a shard arrives; SHAPED is 0 when the frame is
                                              not one the decoder would know
    tick NOW EVENTS HELD                      the clock alone

EVENTS are joined by commas, `-` when there are none: `frame:N`, `skipped:A:B:WHY`,
`evicted:N:WHY`, `late:N`, `mismatched:N`, `duplicate:N:I`. HELD is how many frames are
tracked afterward.
-/

open Lyte.Assembly

/-- A payload is only whether its frame is shaped; the replay makes the bytes. -/
def code : Code Bool Bool where
  decode _ slots := slots.head?.map (·.2)
  shaped b := b

structure Run where
  cfg : Config
  state : State Bool Bool := {}
  now : Nat := 1000000
  /-- Each frame's data and parity shards, and whether it is shaped. -/
  frames : Array (Nat × Nat × Bool) := #[]
  random : Nat

abbrev Trace := StateT Run IO

/-- A draw below `bound` (a 48-bit linear congruential generator, high bits). -/
def draw (bound : Nat) : Trace Nat := do
  let next := ((← get).random * 25214903917 + 11) % 2 ^ 48
  modify ({ · with random := next })
  return next / 65536 % bound

def Why.word : Why → String
  | .holdback => "holdback"
  | .gaveUp => "gaveUp"
  | .corrupt => "corrupt"
  | .stale => "stale"
  | .capacity => "capacity"

def Out.word : Out Bool → String
  | .frame n _ => s!"frame:{n}"
  | .skipped a b why => s!"skipped:{a}:{b}:{Why.word why}"
  | .evicted n why => s!"evicted:{n}:{Why.word why}"
  | .late n => s!"late:{n}"
  | .mismatched n => s!"mismatched:{n}"
  | .duplicate n i => s!"duplicate:{n}:{i}"

def step (word : String) (i : Input Bool) : Trace Unit := do
  let s ← get
  let (outs, state) := s.state.step code s.cfg i
  let events := if outs.isEmpty then "-" else ",".intercalate (outs.map Out.word)
  IO.println s!"{word} {events} {state.groups.length}"
  set { s with state }

/-- Shard `index` of frame `n`, cut as `k` and `m` say. -/
def send (n k m : Nat) (shaped : Bool) (index : Nat) : Trace Unit := do
  let now := (← get).now
  step s!"shard {now} {n} {k} {m} {if shaped then 1 else 0} {index}"
    (.shard now { frame := n, geo := { k, n := k + m }, index, payload := shaped })

def tick : Trace Unit := do
  let now := (← get).now
  step s!"tick {now}" (.tick now)

/-- Frames arrive around a moving front: early, late, repeated, short, and never. -/
def churn (first loss pace : Nat) : Trace Unit := do
  for _ in [:60] do
    let k := 1 + (← draw 4)
    let m ← draw 3
    let shaped := (← draw 25) != 0
    modify fun s => { s with frames := s.frames.push (k, m, shaped) }
  let mut queue : Array (Nat × Nat) := #[]
  for f in [:60] do
    let (k, m, _) := (← get).frames[f]!
    let gone := (← draw 12) == 0
    for i in [:k + m] do
      unless gone || (← draw 20) < loss do
        queue := queue.push (f, i)
        if (← draw 15) == 0 then queue := queue.push (f, i)
  while !queue.isEmpty do
    let reach := if (← draw 12) == 0 then 40 else 6
    let at_ := (← draw reach) % queue.size
    let (f, i) := queue[at_]!
    queue := queue.eraseIdx! at_
    let (k, m, shaped) := (← get).frames[f]!
    if (← draw 60) == 0 then send (first + f) (k + 1) m shaped 0
    send (first + f) k m shaped i
    let wait ← draw pace
    -- Now and then a clock steps back.
    modify fun s => { s with now := if wait == 1 then s.now - 500 else s.now + wait }
    if (← draw 10) == 0 then tick
  modify fun s => { s with now := s.now + s.cfg.stale }
  tick

def main : IO Unit := do
  for seed in [0:120] do
    let cfg : Config := match seed % 4 with
      | 0 => { hold := 3, stale := 250000, cap := 64 }
      | 1 => { hold := 6, stale := 1000000, cap := 64 }
      | 2 => { hold := 3, stale := 20000, cap := 4 }
      | _ => { hold := 2, stale := 60000, cap := 8 }
    IO.println s!"trace {cfg.hold} {cfg.stale} {cfg.cap}"
    discard <| StateT.run (churn (seed * 7919) (seed % 5) (2000 + seed % 7 * 2000))
      { cfg, random := seed }
