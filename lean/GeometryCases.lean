import Lyte

/-!
Writes cases for `LeanGeometryTests` in `Wire/Tests/LyteWireTests`, which puts them to the
real `FecGeometryTable`, `FecGeometry`, and `FecField`. The expected results come from the
definitions the theorems are about.

    cut REGIME BUDGET TOTAL none                 the ladder refuses the frame
    cut REGIME BUDGET TOTAL K M SIZE LAST I START STOP FIELD
                                                 its geometry, shard size, and last data
                                                 shard; the bytes of data shard I; and that
                                                 shard's fec field
    field RAW none                               a field that names no shard
    field RAW I K M TOTAL
-/

open Lyte.Geometry

def next (random : Nat) : Nat := (random * 25214903917 + 11) % 2 ^ 48

def cut (r : Regime) (budget total random : Nat) : IO Unit := do
  let head := s!"cut {match r with | .clean => "clean" | .lossy => "lossy"} {budget} {total}"
  match ladder r budget total with
  | none => IO.println s!"{head} none"
  | some g =>
    let i := random / 65536 % g.k
    IO.println s!"{head} {g.k} {g.m} {g.size} {g.wire (g.k - 1)} {i} {g.start i} {g.stop i} {encode i g}"

def field (raw : Nat) : IO Unit := do
  match decode raw with
  | none => IO.println s!"field {raw} none"
  | some (i, g) => IO.println s!"field {raw} {i} {g.k} {g.m} {g.total}"

def main : IO Unit := do
  let mut random := 1
  for r in [Regime.clean, .lossy] do
    for budget in [1112, 1100, 700, 255, 8, 2, 1] do
      -- Every shard count, at both of its edges, and past the last.
      for k in [0:258] do
        for total in [k * budget, k * budget + 1, k * budget + budget / 2] do
          random := next random
          cut r budget total random
    for budget in [0, 1113] do cut r budget 5000 random
    for _ in [:2000] do
      random := next random
      cut r 1112 (random / 65536 % 290000) random
  for _ in [:6000] do
    -- Fields near the valid ones, and some from nowhere.
    random := next random
    let k := random / 65536 % 260
    random := next random
    let m := random / 65536 % 40
    random := next random
    let total := random / 65536 % (k * 1130 + 2)
    random := next random
    let i := random / 65536 % (k + m + 2)
    random := next random
    let scheme := if random / 65536 % 12 = 0 then random / 1048576 % 4 else 1
    let top := if random / 65536 % 5 = 0 then random / 1048576 % 256 else 0
    field (i % 256 + k % 256 * 2 ^ 8 + m * 2 ^ 16 + scheme * 2 ^ 24 + total * 2 ^ 32 + top * 2 ^ 56)
