import Lyte.Shot

/-!
# One-shot groups

The groups of `ArqEndpoint` that carry one message each, in
`Wire/Sources/LyteWire/Arq/ArqEndpoint.swift`, over the same network as
`Lyte/Reliable.lean`. A group's id is 16 bits, skips 0, and comes around after 65,535
one-shots, so an id alone does not say which message it is for. Three rules together
keep it unambiguous: the sender's span (`maxOneShotGroupSpan`), when the receiver
forgets a closed group (`closeRecvGroup`), and the transport's replay window.

As in `Lyte/Reliable.lean`, when to send is left open, and so is when the receiver
gives a group up: its lifetime may run out at any moment.
-/

namespace Lyte
open Tracker (distance)

/-- The id of one-shot `k`, counting from 0. -/
def name (k : Nat) : Nat := k % 65535 + 1

theorem name_range (k : Nat) : 1 ≤ name k ∧ name k ≤ 65535 := by simp only [name]; omega

theorem name_add (k : Nat) {d : Nat} (lt : d < 65535) :
    name (k + d) = name k + d ∨ name (k + d) + 65535 = name k + d := by
  simp only [name]; omega

/-- The two ids half the space away from `k`'s are those of one-shots 32,766 to
32,768 from it, never nearer. -/
theorem half_apart {j k : Nat} (after : j < k + 32766) (before : k < j + 32766) :
    ¬ (name j = (name k + 32768) % 65536 ∨ name j = (name k + 32769) % 65536) := by
  have := name_range j
  have := name_range k
  by_cases le : j ≤ k
  · have := name_add j (d := k - j) (by omega)
    rw [show j + (k - j) = k by omega] at this
    omega
  · have := name_add k (d := j - k) (by omega)
    rw [show k + (j - k) = j by omega] at this
    omega

theorem half_named (j : Nat) :
    name j = (name (j + 32767) + 32768) % 65536 ∨
      name j = (name (j + 32767) + 32769) % 65536 := by
  have := name_range j
  have := name_add j (d := 32767) (by omega)
  omega

/-! ## The sender -/

/-- `SendGroup` for a one-shot: its message, and how many segments have been cut. -/
structure Shot where
  pieces : List (List Nat)
  cut : Nat
  tx : Tx

/-- `isDrained`. -/
def Shot.drained (s : Shot) : Bool := s.tx.base == s.tx.next && s.cut == s.pieces.length

/-- `highestOneShotSent`, and the one-shots in `sendGroups`: `shot` means something
only at the ids in `live`. -/
structure Outbox where
  highest : Option Nat
  live : List Nat
  shot : Nat → Shot

/-- `nextOneShotGroup`. -/
def Outbox.next (o : Outbox) : Nat :=
  match o.highest with
  | none => 1
  | some h => if (h + 1) % 65536 = 0 then 1 else (h + 1) % 65536

def Outbox.put (o : Outbox) (id : Nat) (s : Shot) : Outbox :=
  { o with shot := fun x => if x = id then s else o.shot x }

/-- `sendOneShot`; `none` is `queueFull`, for an id too far past one still live. -/
def Outbox.send (o : Outbox) (pieces : List (List Nat)) : Option Outbox :=
  if o.live.all fun j => (o.next + 65536 - j) % 65536 < 8192 then
    some { highest := some o.next, live := o.next :: o.live,
           shot := (o.put o.next { pieces, cut := 0, tx := .fresh }).shot }
  else none

/-- `cutSegment`. -/
def Outbox.cut (o : Outbox) (id : Nat) : Outbox :=
  let s := o.shot id
  o.put id { s with cut := s.cut + 1, tx := s.tx.cut (segment s.pieces s.cut) }

inductive Reply
  | late | unknown | refused | taken | finished
  deriving Repr, DecidableEq

/-- `ingestAck` for one block. `finished` is the event `oneShotAcknowledged`. -/
def Outbox.acknowledge (o : Outbox) (id : Nat) (a : Ack) : Outbox × Reply :=
  if id ∈ o.live then
    match (o.shot id).tx.acknowledge a with
    | none => (o, .refused)
    | some tx =>
      let s := { o.shot id with tx }
      if s.drained then ({ o with live := o.live.filter (· != id) }, .finished)
      else (o.put id s, .taken)
  else match o.highest with
    | some h => (o, if distance h id ≤ 0 then .late else .unknown)
    | none => (o, .unknown)

/-! ## The receiver -/

/-- The one-shots in `recvGroups` (`rx` means something only at the ids in `opened`),
and `closedRecvGroups`. -/
structure Inbox where
  opened : List Nat
  rx : Nat → Rx
  closed : Nat → Option Nat

/-- `closeRecvGroup`. -/
def Inbox.close (b : Inbox) (id : Nat) : Inbox where
  opened := b.opened.filter (· != id)
  rx := b.rx
  closed := fun x =>
    if x = (id + 32768) % 65536 ∨ x = (id + 32769) % 65536 then none
    else if x = id then some (b.rx id).cumulative
    else b.closed x

inductive Verdict
  | closed | refused | arrived (a : Arrival)
  deriving Repr, DecidableEq

/-- `ingestSegment` for a one-shot, with room for `limit` open groups: the new state,
the message completed, and the verdict. -/
def Inbox.accept (limit : Nat) (b : Inbox) (id seq : Nat) (f : Frame) :
    Inbox × List (List Nat) × Verdict :=
  if (b.closed id).isSome then (b, [], .closed)
  else if id ∉ b.opened ∧ limit ≤ b.opened.length then (b, [], .refused)
  else
    let (r, out, arrival) := (if id ∈ b.opened then b.rx id else .fresh).accept seq f
    let b := { b with
      opened := if id ∈ b.opened then b.opened else id :: b.opened
      rx := fun x => if x = id then r else b.rx x }
    (if out.isEmpty then b else b.close id, out, .arrived arrival)

/-- What `appendAckFrames` writes for one group, if it knows it. -/
def Inbox.report (b : Inbox) (id : Nat) : Option Ack :=
  match b.closed id with
  | some c => some { cumulative := c, bitmap := [] }
  | none => if id ∈ b.opened then some (b.rx id).ack else none

/-! ## The whole system -/

structure Shots where
  /-- One-shots sent so far. -/
  count : Nat := 0
  outbox : Outbox := { highest := none, live := [], shot := fun _ => ⟨[], 0, .fresh⟩ }
  inbox : Inbox := { opened := [], rx := fun _ => .fresh, closed := fun _ => none }
  /-- Every message delivered, with its id. -/
  out : List (Nat × List Nat) := []
  /-- Every id reported `oneShotAcknowledged`. -/
  told : List Nat := []
  data : List (List (Nat × Nat × Frame)) := []
  acks : List (List (Nat × Ack)) := []
  dataSeen : Nat := 0
  acksSeen : Nat := 0

/-- What can happen next. `msgs k` is the message of one-shot `k`, cut into pieces.

A datagram holds at most 1,112 bytes, so at most 123 segments of 9 bytes or more, and
at most 185 ACK blocks of 6 or more. The receiver may write an ACK for any group it
knows, whenever it likes, which covers every way of polling. -/
inductive Shots.Step (msgs : Nat → List (List Nat)) (limit : Nat) (s : Shots) : Shots → Prop
  | send (o : Outbox) (room : s.outbox.send (msgs s.count) = some o) :
    Step msgs limit s { s with count := s.count + 1, outbox := o }
  | cut (id : Nat) (live : id ∈ s.outbox.live) (room : (s.outbox.shot id).tx.span < 256)
    (more : (s.outbox.shot id).cut < (s.outbox.shot id).pieces.length) :
    Step msgs limit s { s with outbox := s.outbox.cut id }
  | transmit (segments : List (Nat × Nat × Frame)) (fits : segments.length ≤ 123)
    (live : ∀ p ∈ segments, p.1 ∈ s.outbox.live ∧
      (s.outbox.shot p.1).tx.slots p.2.1 = some p.2.2) :
    Step msgs limit s { s with data := s.data ++ [segments] }
  | deliver (c : Nat) (segments : List (Nat × Nat × Frame)) (p : Nat × Nat × Frame)
    (there : s.data[c]? = some segments) (mem : p ∈ segments)
    (inReach : s.dataSeen ≤ c + 64) :
    Step msgs limit s { s with
      inbox := (s.inbox.accept limit p.1 p.2.1 p.2.2).1
      out := s.out ++ (s.inbox.accept limit p.1 p.2.1 p.2.2).2.1.map fun m => (p.1, m)
      dataSeen := max s.dataSeen (c + 1) }
  | report (blocks : List (Nat × Ack)) (fits : blocks.length ≤ 185)
    (known : ∀ p ∈ blocks, s.inbox.report p.1 = some p.2) :
    Step msgs limit s { s with acks := s.acks ++ [blocks] }
  | deliverAck (c : Nat) (blocks : List (Nat × Ack)) (p : Nat × Ack)
    (there : s.acks[c]? = some blocks) (mem : p ∈ blocks)
    (inReach : s.acksSeen ≤ c + 64) :
    Step msgs limit s { s with
      outbox := (s.outbox.acknowledge p.1 p.2).1
      told := s.told ++
        if (s.outbox.acknowledge p.1 p.2).2 = .finished then [p.1] else []
      acksSeen := max s.acksSeen (c + 1) }
  | giveUp (id : Nat) (opened : id ∈ s.inbox.opened) :
    Step msgs limit s { s with inbox := s.inbox.close id }

inductive Shots.Reachable (msgs : Nat → List (List Nat)) (limit : Nat) : Shots → Prop
  | start : Reachable msgs limit {}
  | step {s s' : Shots} :
    Reachable msgs limit s → Step msgs limit s s' → Reachable msgs limit s'

/-- What `sendOneShot` accepts: a message that is not empty and fits in the queue. -/
def Sendable (msgs : Nat → List (List Nat)) : Prop :=
  ∀ k, 0 < (msgs k).length ∧ (msgs k).length ≤ 32512

/-! ## Counting datagrams -/

/-- The ids a datagram names. -/
def named {α : Type} (l : List (List (Nat × α))) (e : Nat) : List Nat :=
  (l.getD e []).map (·.1)

theorem named_push {α : Type} {l : List (List (Nat × α))} {x : List (Nat × α)} {e : Nat}
    (lt : e < l.length) : named (l ++ [x]) e = named l e := by
  simp [named, List.getD, List.getElem?_append_left lt]

theorem named_of {α : Type} {l : List (List (Nat × α))} {x : List (Nat × α)} {e : Nat}
    {p : Nat × α} (there : l[e]? = some x) (mem : p ∈ x) : p.1 ∈ named l e := by
  simp only [named, List.getD, there, Option.getD_some, List.mem_map]
  exact ⟨p, mem, rfl⟩

/-- 63 datagrams name at most 63 datagrams' worth of one-shots in a row. -/
theorem pigeonhole {ids : Nat → List Nat} {most c lo many : Nat}
    (small : ∀ e, (ids e).length ≤ most) (few : many ≤ 65535)
    (all : ∀ j, lo ≤ j → j < lo + many → ∃ e, c < e ∧ e < c + 64 ∧ name j ∈ ids e) :
    many ≤ 63 * most := by
  let names := (List.range many).map fun o => name (lo + o)
  let pool := (List.range 63).flatMap fun o => ids (c + 1 + o)
  have distinct : names.Nodup := by
    refine List.pairwise_map.2 ((List.nodup_range (n := many)).imp_of_mem ?_)
    intro a b ma mb ne e
    simp only [List.mem_range] at ma mb
    simp only [name] at e
    omega
  have within : names ⊆ pool := by
    intro x mx
    simp only [names, List.mem_map, List.mem_range] at mx
    obtain ⟨o, lt, rfl⟩ := mx
    obtain ⟨e, lo', hi, m⟩ := all (lo + o) (by omega) (by omega)
    simp only [pool, List.mem_flatMap, List.mem_range]
    exact ⟨e - (c + 1), by omega, by rwa [show c + 1 + (e - (c + 1)) = e by omega]⟩
  have bound : ∀ n, ((List.range n).flatMap fun o => ids (c + 1 + o)).length ≤ n * most := by
    intro n
    induction n with
    | zero => simp
    | succ n ih =>
      have := small (c + 1 + n)
      simp only [List.range_succ, List.flatMap_append, List.length_append, List.flatMap_cons,
        List.flatMap_nil, List.append_nil, Nat.succ_mul]
      omega
  have := distinct.length_le_of_subset within
  have := bound 63
  simp only [names, pool, List.length_map, List.length_range] at *
  omega

/-! ## The invariant -/

/-- `g` with a new value at `k`. -/
def upd (g : Nat → Peer) (k : Nat) (x : Peer) : Nat → Peer := fun j => if j = k then x else g j

@[simp] theorem upd_same (g : Nat → Peer) (k : Nat) (x : Peer) : upd g k x k = x := by simp [upd]
theorem upd_other (g : Nat → Peer) {k j : Nat} (x : Peer) (ne : j ≠ k) : upd g k x j = g j := by
  simp [upd, ne]

/-- `g k` is one-shot `k` at both ends. `ks` are those delivered and `js` those reported
acknowledged, in order. `dm` and `am` say how many one-shots had been sent when each
datagram was. -/
structure ShotsInv (msgs : Nat → List (List Nat)) (g : Nat → Peer) (ks js : List Nat)
    (dm am : Nat → Nat) (s : Shots) : Prop where
  group : ∀ k, Group (msgs k) (g k)
  later : ∀ k, s.count ≤ k → g k = .fresh
  highest : s.outbox.highest = if s.count = 0 then none else some (name (s.count - 1))
  live : ∀ id ∈ s.outbox.live, ∃ k, id = name k ∧ k < s.count ∧ k ∉ js ∧
    s.outbox.shot id = ⟨msgs k, (g k).cut, (g k).tx⟩
  owed : ∀ k, k < s.count → k ∈ js ∨ (name k ∈ s.outbox.live ∧ s.count ≤ k + 8192)
  undrained : ∀ k, k < s.count → k ∉ js → (g k).tx.base = (g k).tx.next →
    (g k).cut ≠ (msgs k).length
  told : s.told = js.map name
  toldOnce : js.Nodup
  toldDone : ∀ k ∈ js, (g k).n = (msgs k).length
  out : s.out = ks.map fun k => (name k, (msgs k).flatten)
  outOnce : ks.Nodup
  outDone : ∀ k, k ∈ ks ↔ (g k).n = (msgs k).length
  opened : ∀ id ∈ s.inbox.opened, ∃ k, id = name k ∧ (g k).shut = false ∧
    (g k).touched = true ∧ s.inbox.rx id = (g k).rx
  unopened : ∀ k, (g k).shut = false → (g k).touched = true → name k ∈ s.inbox.opened
  closed : ∀ id c, s.inbox.closed id = some c → ∃ k, id = name k ∧ (g k).shut = true ∧
    c = (g k).rx.cumulative ∧ (g (k + 32767)).shut = false
  shut : ∀ k, (g k).shut = true →
    (s.inbox.closed (name k)).isSome ∨ ∃ k', (g k').shut = true ∧ k + 32766 ≤ k'
  dataSeen : s.dataSeen ≤ s.data.length
  dataMono : ∀ c e, c ≤ e → e < s.data.length → dm c ≤ dm e ∧ dm e ≤ s.count
  dataSmall : ∀ e, (named s.data e).length ≤ 123
  carried : ∀ k, (g k).touched = true →
    ∃ e, e < s.dataSeen ∧ name k ∈ named s.data e ∧ k < dm e
  earlier : ∀ e, e < s.data.length → ∀ k, k + 8192 < dm e →
    ∃ e', e' < e ∧ name k ∈ named s.data e' ∧ k < dm e'
  genuine : ∀ c segments, s.data[c]? = some segments → ∀ p ∈ segments, ∃ k i,
    p = (name k, wire 0 i, segment (msgs k) i) ∧ k < dm c ∧ dm c ≤ k + 8192 ∧ i < (g k).cut
  acksSeen : s.acksSeen ≤ s.acks.length
  acksMono : ∀ c e, c ≤ e → e < s.acks.length → am c ≤ am e ∧ am e ≤ s.count
  acksSmall : ∀ e, (named s.acks e).length ≤ 185
  reported : ∀ k ∈ js, ∃ e, e < s.acksSeen ∧ name k ∈ named s.acks e ∧ k < am e
  truthful : ∀ c blocks, s.acks[c]? = some blocks → ∀ p ∈ blocks, ∃ k m, p.1 = name k ∧
    k < am c ∧ am c ≤ k + 40960 ∧ Truthful (segment (msgs k)) 0 m (g k).n (g k).rx p.2

variable {msgs : Nat → List (List Nat)} {limit : Nat} {g : Nat → Peer} {ks js : List Nat}
  {dm am : Nat → Nat} {s s' : Shots}

theorem shotsInv_start (ok : Sendable msgs) :
    ShotsInv msgs (fun _ => .fresh) [] [] (fun _ => 0) (fun _ => 0) {} where
  group := fun k => .fresh (ok k).1
  later := fun _ _ => rfl
  highest := by simp
  live := fun _ m => by simp at m
  owed := fun _ lt => by simp at lt
  undrained := fun _ lt => by simp at lt
  told := by simp
  toldOnce := by simp
  toldDone := fun _ m => by simp at m
  out := by simp
  outOnce := by simp
  outDone := fun k => by have := (ok k).1; simp [Peer.fresh]; omega
  opened := fun _ m => by simp at m
  unopened := fun _ _ t => by simp [Peer.fresh] at t
  closed := fun _ _ m => by simp at m
  shut := fun _ t => by simp [Peer.fresh] at t
  dataSeen := by simp
  dataMono := fun _ _ _ lt => by simp at lt
  dataSmall := fun _ => by simp [named]
  carried := fun _ t => by simp [Peer.fresh] at t
  earlier := fun _ lt => by simp at lt
  genuine := fun _ _ there => by simp at there
  acksSeen := by simp
  acksMono := fun _ _ _ lt => by simp at lt
  acksSmall := fun _ => by simp [named]
  reported := fun _ m => by simp at m
  truthful := fun _ _ there => by simp at there

theorem ShotsInv.sent (h : ShotsInv msgs g ks js dm am s) {k : Nat} (t : (g k).touched = true) :
    k < s.count := by
  by_cases lt : k < s.count
  · exact lt
  · rw [h.later k (by omega)] at t
    simp [Peer.fresh] at t

theorem ShotsInv.toldShut (h : ShotsInv msgs g ks js dm am s) {k : Nat} (m : k ∈ js) :
    (g k).shut = true := (h.group k).whole (h.toldDone k m)

/-- A one-shot the receiver has not closed is among the last 8,192 sent. -/
theorem ShotsInv.recent (h : ShotsInv msgs g ks js dm am s) {k : Nat} (o : (g k).shut = false) :
    s.count ≤ k + 8192 := by
  by_cases lt : k < s.count
  · rcases h.owed k lt with m | ⟨_, near⟩
    · simp [h.toldShut m] at o
    · exact near
  · omega

/-- What the receiver holds under the id of one-shot `k` is one-shot `k`'s, as long as
it has not heard of one half the id space later. -/
theorem ShotsInv.lookup (h : ShotsInv msgs g ks js dm am s) {k : Nat} (le : k ≤ s.count)
    (far : ∀ j, (g j).touched = true → j < k + 32766) :
    (s.inbox.closed (name k) = if (g k).shut then some (g k).rx.cumulative else none) ∧
      (name k ∈ s.inbox.opened ↔ (g k).shut = false ∧ (g k).touched = true) ∧
      (name k ∈ s.inbox.opened → s.inbox.rx (name k) = (g k).rx) := by
  have own : ∀ j, name k = name j → (g j).touched = true →
      ((g j).shut = true → (g (j + 32767)).shut = false) → j = k := by
    intro j e t gone
    have near := far j t
    by_cases older : j < k
    · have apart : j + 65535 ≤ k := by simp only [name] at e; omega
      have shutJ : (g j).shut = true := by
        rcases h.owed j (h.sent t) with m | ⟨_, x⟩
        · exact h.toldShut m
        · omega
      have := h.recent (gone shutJ)
      omega
    · simp only [name] at e
      omega
  refine ⟨?_, ?_, ?_⟩
  · cases w : s.inbox.closed (name k) with
    | some c =>
      obtain ⟨j, e, sh, cum, gone⟩ := h.closed _ _ w
      have := own j e ((h.group j).shut sh) fun _ => gone
      subst this
      simp [sh, cum]
    | none =>
      split
      · rename_i sh
        rcases h.shut k sh with x | ⟨k', sh', x⟩
        · simp [w] at x
        · have := far k' ((h.group k').shut sh')
          omega
      · rfl
  · constructor
    · intro m
      obtain ⟨j, e, sh, t, _⟩ := h.opened _ m
      have := own j e t fun x => by simp [sh] at x
      subst this
      exact ⟨sh, t⟩
    · rintro ⟨sh, t⟩
      exact h.unopened k sh t
  · intro m
    obtain ⟨j, e, sh, t, r⟩ := h.opened _ m
    have := own j e t fun x => by simp [sh] at x
    subst this
    exact r

/-- What the replay window buys the receiver: when a segment of one-shot `k` is
accepted, it has heard of nothing half the id space later. -/
theorem ShotsInv.data_reach (h : ShotsInv msgs g ks js dm am s) {c k : Nat}
    (lt : c < s.data.length) (inReach : s.dataSeen ≤ c + 64) (near : dm c ≤ k + 8192)
    {j : Nat} (t : (g j).touched = true) : j < k + 32766 := by
  obtain ⟨e, seen, _, below⟩ := h.carried j t
  have := h.dataSeen
  by_cases old : e ≤ c
  · have := (h.dataMono e c old lt).1
    omega
  · by_cases ok : dm e ≤ dm c + 8192 + 7749
    · omega
    · have := pigeonhole (ids := named s.data) (c := c) (lo := dm c) (many := 7750)
        h.dataSmall (by omega) fun i lo hi => by
          obtain ⟨e', lt', m, x⟩ := h.earlier e (by omega) i (by omega)
          refine ⟨e', ?_, by omega, m⟩
          by_cases y : e' ≤ c
          · have := (h.dataMono e' c y lt).1
            omega
          · omega
      omega

/-- What it buys the sender: an ACK in reach is for the one-shot now using its id. -/
theorem ShotsInv.ack_reach (h : ShotsInv msgs g ks js dm am s) {c k k' : Nat}
    (lt : c < s.acks.length) (inReach : s.acksSeen ≤ c + 64) (known : k < am c)
    (near : am c ≤ k + 40960) (same : name k = name k') (sent : k' < s.count)
    (live : s.count ≤ k' + 8192) : k' = k := by
  have := (h.acksMono c c (Nat.le_refl _) lt).2
  by_cases e : k' = k
  · exact e
  · have apart : k + 65535 ≤ k' := by simp only [name] at same; omega
    have := pigeonhole (ids := named s.acks) (c := c) (lo := am c) (many := 11656)
      h.acksSmall (by omega) fun i lo hi => by
        rcases h.owed i (by omega) with m | ⟨_, x⟩
        · obtain ⟨e', lt', m, x⟩ := h.reported i m
          refine ⟨e', ?_, by omega, m⟩
          by_cases y : e' ≤ c
          · have := (h.acksMono e' c y lt).1
            omega
          · omega
        · omega
    omega

/-- A live one-shot's group, by its id. -/
theorem ShotsInv.owner (h : ShotsInv msgs g ks js dm am s) {id : Nat} (m : id ∈ s.outbox.live) :
    ∃ k, id = name k ∧ k < s.count ∧ s.count ≤ k + 8192 ∧ k ∉ js ∧
      s.outbox.shot id = ⟨msgs k, (g k).cut, (g k).tx⟩ := by
  obtain ⟨k, e, lt, no, w⟩ := h.live id m
  rcases h.owed k lt with x | ⟨_, x⟩
  · exact absurd x no
  · exact ⟨k, e, lt, x, no, w⟩

theorem ShotsInv.next (h : ShotsInv msgs g ks js dm am s) : s.outbox.next = name s.count := by
  simp only [Outbox.next, h.highest]
  by_cases z : s.count = 0
  · simp [z, name]
  · simp only [z, ite_false, name]
    by_cases top : ((s.count - 1) % 65535 + 1 + 1) % 65536 = 0
    · simp only [top, ite_true]; omega
    · simp only [top, ite_false]; omega

/-! ## Each step keeps it -/

/-- A step at the sender, for one-shot `k`. -/
theorem ShotsInv.at_sender (h : ShotsInv msgs g ks js dm am s) {k : Nat} (lt : k < s.count)
    {t : Tx} {b cut : Nat} (more : (g k).cut ≤ cut)
    (holds : Group (msgs k) { g k with cut := cut, base := b, tx := t })
    {o : Outbox} {js' : List Nat} {seen : Nat}
    (highest : o.highest = s.outbox.highest)
    (live : ∀ id ∈ o.live, ∃ j, id = name j ∧ j < s.count ∧ j ∉ js' ∧ o.shot id =
      ⟨msgs j, (upd g k { g k with cut := cut, base := b, tx := t } j).cut,
        (upd g k { g k with cut := cut, base := b, tx := t } j).tx⟩)
    (owed : ∀ j, j < s.count → j ∈ js' ∨ (name j ∈ o.live ∧ s.count ≤ j + 8192))
    (more' : ∀ j ∈ js, j ∈ js') (undrained : k ∉ js' → t.base = t.next → cut ≠ (msgs k).length)
    (once : js'.Nodup) (done : ∀ j ∈ js', (g j).n = (msgs j).length)
    (seenLe : seen ≤ s.acks.length)
    (reported : ∀ j ∈ js', ∃ e, e < seen ∧ name j ∈ named s.acks e ∧ j < am e) :
    ShotsInv msgs (upd g k { g k with cut := cut, base := b, tx := t }) ks js' dm am
      { s with outbox := o, told := js'.map name, acksSeen := seen } := by
  have n : ∀ j, (upd g k { g k with cut := cut, base := b, tx := t } j).n = (g j).n := by
    intro j; unfold upd; split
    · rename_i e; rw [e]
    · rfl
  have rx : ∀ j, (upd g k { g k with cut := cut, base := b, tx := t } j).rx = (g j).rx := by
    intro j; unfold upd; split
    · rename_i e; rw [e]
    · rfl
  have touched : ∀ j,
      (upd g k { g k with cut := cut, base := b, tx := t } j).touched = (g j).touched := by
    intro j; unfold upd; split
    · rename_i e; rw [e]
    · rfl
  have shut : ∀ j,
      (upd g k { g k with cut := cut, base := b, tx := t } j).shut = (g j).shut := by
    intro j; unfold upd; split
    · rename_i e; rw [e]
    · rfl
  have grown : ∀ j, (g j).cut ≤
      (upd g k { g k with cut := cut, base := b, tx := t } j).cut := by
    intro j; unfold upd; split
    · rename_i e; rw [e]; exact more
    · exact Nat.le_refl _
  exact { h with
    group := fun j => by
      by_cases e : j = k
      · subst e; rw [upd_same]; exact holds
      · rw [upd_other _ _ e]; exact h.group j
    later := fun j le => by
      simp only at le
      rw [upd_other _ _ (by omega)]
      exact h.later j le
    highest := by simp only [highest]; exact h.highest
    live := live
    owed := owed
    undrained := fun j lj no => by
      by_cases e : j = k
      · subst e; rw [upd_same]; exact undrained no
      · rw [upd_other _ _ e]; exact h.undrained j lj fun m => no (more' j m)
    told := rfl
    toldOnce := once
    toldDone := fun j m => by rw [n]; exact done j m
    outDone := fun j => by rw [n]; exact h.outDone j
    opened := fun id m => by simp only [rx, touched, shut]; exact h.opened id m
    unopened := fun j => by simp only [touched, shut]; exact h.unopened j
    closed := fun id c m => by simp only [rx, shut]; exact h.closed id c m
    shut := fun j => by simp only [shut]; exact h.shut j
    carried := fun j => by simp only [touched]; exact h.carried j
    genuine := fun c segments there p mem => by
      obtain ⟨j, i, e, x, y, z⟩ := h.genuine c segments there p mem
      exact ⟨j, i, e, x, y, by have := grown j; omega⟩
    acksSeen := seenLe
    reported := reported
    truthful := fun c blocks there p mem => by simp only [n, rx]; exact h.truthful c blocks there p mem }

theorem step_send (ok : Sendable msgs) (h : ShotsInv msgs g ks js dm am s) {o : Outbox}
    (room : s.outbox.send (msgs s.count) = some o) :
    ShotsInv msgs g ks js dm am { s with count := s.count + 1, outbox := o } := by
  simp only [Outbox.send, h.next] at room
  split at room
  · rename_i all
    simp only [List.all_eq_true, decide_eq_true_eq] at all
    simp only [Option.some.injEq] at room
    subst room
    have fresh := h.later s.count (Nat.le_refl _)
    have newest : s.count ∉ js := fun m => by
      have := h.sent ((h.group _).shut (h.toldShut m))
      omega
    exact { h with
      later := fun k le => h.later k (by simp only at le; omega)
      highest := by simp
      live := fun id m => by
        simp only [List.mem_cons] at m
        by_cases e : id = name s.count
        · refine ⟨s.count, e, by simp, newest, ?_⟩
          simp [Outbox.put, e, fresh, Peer.fresh]
        · obtain ⟨k, e', lt, no, w⟩ := h.live id (by simpa [e] using m)
          exact ⟨k, e', by simp only; omega, no, by simpa [Outbox.put, e] using w⟩
      owed := fun k lt => by
        simp only at lt
        by_cases e : k = s.count
        · subst e
          exact .inr ⟨by simp, by simp⟩
        · rcases h.owed k (by omega) with m | ⟨m, near⟩
          · exact .inl m
          · refine .inr ⟨by simp [m], ?_⟩
            have := all _ m
            have := name_range k
            have := name_add k (d := s.count - k) (by omega)
            rw [show k + (s.count - k) = s.count by omega] at this
            simp only
            omega
      undrained := fun k lt no => by
        simp only at lt
        by_cases e : k = s.count
        · subst e
          have := (ok s.count).1
          intro _
          simp only [fresh, Peer.fresh]
          omega
        · exact h.undrained k (by omega) no
      dataMono := fun c e le lt => by
        have := h.dataMono c e le lt
        exact ⟨this.1, by simp only; omega⟩
      acksMono := fun c e le lt => by
        have := h.acksMono c e le lt
        exact ⟨this.1, by simp only; omega⟩ }
  · simp at room

theorem step_cut (h : ShotsInv msgs g ks js dm am s) {id : Nat} (m : id ∈ s.outbox.live)
    (room : (s.outbox.shot id).tx.span < 256)
    (more : (s.outbox.shot id).cut < (s.outbox.shot id).pieces.length) :
    ∃ g', ShotsInv msgs g' ks js dm am { s with outbox := s.outbox.cut id } := by
  obtain ⟨k, e, lt, near, no, w⟩ := h.owner m
  subst e
  rw [w] at room more
  have := h.at_sender lt (Nat.le_succ _) ((h.group k).cutting room more)
    (o := s.outbox.cut (name k)) (js' := js) (seen := s.acksSeen) rfl ?_ h.owed (fun _ m => m) ?_ h.toldOnce
    h.toldDone h.acksSeen h.reported
  · exact ⟨_, by rw [← h.told] at this; exact this⟩
  · intro id' m'
    obtain ⟨j, e', lt', near', no', w'⟩ := h.owner (id := id') m'
    refine ⟨j, e', lt', no', ?_⟩
    simp only [Outbox.cut, Outbox.put]
    by_cases e : j = k
    · subst e
      simp [e', w]
    · have : name j ≠ name k := by simp only [name]; omega
      rw [upd_other _ _ e, e', ite_eq_right this, ← e']
      exact w'
  · intro _ empty
    have holds := (h.group k).tx
    have := holds.le
    have := holds.room
    simp only [Tx.cut, holds.base, holds.next, wire] at empty
    rw [holds.span] at room
    omega

theorem step_transmit (h : ShotsInv msgs g ks js dm am s) {segments : List (Nat × Nat × Frame)}
    (fits : segments.length ≤ 123)
    (live : ∀ p ∈ segments, p.1 ∈ s.outbox.live ∧
      (s.outbox.shot p.1).tx.slots p.2.1 = some p.2.2) :
    ShotsInv msgs g ks js (noting dm s.data.length s.count) am
      { s with data := s.data ++ [segments] } := by
  have seen := h.dataSeen
  have old : ∀ e, e < s.data.length → noting dm s.data.length s.count e = dm e := by
    intro e lt
    have : e ≠ s.data.length := by omega
    simp [noting, this]
  have new : noting dm s.data.length s.count s.data.length = s.count := by simp [noting]
  exact { h with
    dataSeen := by simp only [List.length_append]; omega
    dataMono := fun c e le lt => by
      simp only [List.length_append, List.length_singleton] at lt
      by_cases last : e = s.data.length
      · subst last
        rw [new]
        by_cases last' : c = s.data.length
        · subst last'; rw [new]; exact ⟨Nat.le_refl _, Nat.le_refl _⟩
        · rw [old c (by omega)]
          exact ⟨(h.dataMono c c (Nat.le_refl _) (by omega)).2, Nat.le_refl _⟩
      · rw [old c (by omega), old e (by omega)]
        exact h.dataMono c e le (by omega)
    dataSmall := fun e => by
      by_cases lt : e < s.data.length
      · simp only [named_push lt]; exact h.dataSmall e
      · by_cases last : e = s.data.length
        · subst last; simpa [named, List.getD] using fits
        · simp [named, List.getD, List.getElem?_eq_none (l := s.data ++ [segments])
            (i := e) (by simp; omega)]
    carried := fun k t => by
      obtain ⟨e, lt, m, x⟩ := h.carried k t
      exact ⟨e, lt, by simp only [named_push (show e < s.data.length by omega)]; exact m,
        by rw [old e (by omega)]; exact x⟩
    earlier := fun e lt k near => by
      simp only [List.length_append, List.length_singleton] at lt
      by_cases last : e = s.data.length
      · subst last
        rw [new] at near
        have t : (g k).touched = true := by
          rcases h.owed k (by omega) with m | ⟨_, x⟩
          · exact (h.group k).shut (h.toldShut m)
          · omega
        obtain ⟨e', lt', m, x⟩ := h.carried k t
        exact ⟨e', by omega, by simp only [named_push (show e' < s.data.length by omega)]; exact m,
          by rw [old e' (by omega)]; exact x⟩
      · rw [old e (by omega)] at near
        obtain ⟨e', lt', m, x⟩ := h.earlier e (by omega) k near
        exact ⟨e', lt', by simp only [named_push (show e' < s.data.length by omega)]; exact m,
          by rw [old e' (by omega)]; exact x⟩
    genuine := fun c segs there p mem => by
      rcases getElem?_push there with ⟨there, _⟩ | ⟨e, same⟩
      · obtain ⟨k, i, x⟩ := h.genuine c segs there p mem
        exact ⟨k, i, by rw [old c (getElem?_lt there)]; exact x⟩
      · subst same
        subst e
        obtain ⟨m, w⟩ := live p mem
        obtain ⟨k, e, lt, near, _, shot⟩ := h.owner m
        rw [shot] at w
        obtain ⟨i, _, hi, e1, e2⟩ := (h.group k).tx.slots _ _ w
        exact ⟨k, i, by rw [← e, ← e1, ← e2], by rw [new]; exact lt, by rw [new]; exact near, hi⟩ }

/-- Every ACK the receiver can write is true, and names a one-shot recent enough. -/
theorem ShotsInv.report_true (h : ShotsInv msgs g ks js dm am s) {id : Nat} {a : Ack}
    (w : s.inbox.report id = some a) : ∃ k, id = name k ∧ k < s.count ∧ s.count ≤ k + 40960 ∧
      Truthful (segment (msgs k)) 0 (g k).n (g k).n (g k).rx a := by
  simp only [Inbox.report] at w
  split at w
  · rename_i c there
    obtain ⟨k, e, sh, cum, gone⟩ := h.closed _ _ there
    have := h.recent gone
    refine ⟨k, e, h.sent ((h.group k).shut sh), by omega, ?_⟩
    simp only [Option.some.injEq] at w
    rw [← w, cum]
    exact (h.group k).last_word
  · split at w
    · rename_i m
      obtain ⟨k, e, sh, t, r⟩ := h.opened _ m
      have := h.recent sh
      refine ⟨k, e, h.sent t, by omega, ?_⟩
      simp only [Option.some.injEq] at w
      rw [← w, r]
      exact (ack_truthful (h.group k).rx).1
    · simp at w

theorem step_report (h : ShotsInv msgs g ks js dm am s) {blocks : List (Nat × Ack)}
    (fits : blocks.length ≤ 185) (known : ∀ p ∈ blocks, s.inbox.report p.1 = some p.2) :
    ShotsInv msgs g ks js dm (noting am s.acks.length s.count)
      { s with acks := s.acks ++ [blocks] } := by
  have seen := h.acksSeen
  have old : ∀ e, e < s.acks.length → noting am s.acks.length s.count e = am e := by
    intro e lt
    have : e ≠ s.acks.length := by omega
    simp [noting, this]
  have new : noting am s.acks.length s.count s.acks.length = s.count := by simp [noting]
  exact { h with
    acksSeen := by simp only [List.length_append]; omega
    acksMono := fun c e le lt => by
      simp only [List.length_append, List.length_singleton] at lt
      by_cases last : e = s.acks.length
      · subst last
        rw [new]
        by_cases last' : c = s.acks.length
        · subst last'; rw [new]; exact ⟨Nat.le_refl _, Nat.le_refl _⟩
        · rw [old c (by omega)]
          exact ⟨(h.acksMono c c (Nat.le_refl _) (by omega)).2, Nat.le_refl _⟩
      · rw [old c (by omega), old e (by omega)]
        exact h.acksMono c e le (by omega)
    acksSmall := fun e => by
      by_cases lt : e < s.acks.length
      · simp only [named_push lt]; exact h.acksSmall e
      · by_cases last : e = s.acks.length
        · subst last; simpa [named, List.getD] using fits
        · simp [named, List.getD, List.getElem?_eq_none (l := s.acks ++ [blocks])
            (i := e) (by simp; omega)]
    reported := fun k m => by
      obtain ⟨e, lt, m, x⟩ := h.reported k m
      exact ⟨e, lt, by simp only [named_push (show e < s.acks.length by omega)]; exact m,
        by rw [old e (by omega)]; exact x⟩
    truthful := fun c bs there p mem => by
      rcases getElem?_push there with ⟨there, _⟩ | ⟨e, same⟩
      · obtain ⟨k, m, x⟩ := h.truthful c bs there p mem
        exact ⟨k, m, by rw [old c (getElem?_lt there)]; exact x⟩
      · subst same
        subst e
        obtain ⟨k, e, lt, near, truth⟩ := h.report_true (known p mem)
        exact ⟨k, _, e, by rw [new]; exact lt, by rw [new]; exact near, truth⟩ }

/-- A datagram accepted, whatever became of its segment. -/
theorem ShotsInv.see (h : ShotsInv msgs g ks js dm am s) {c : Nat} (lt : c < s.data.length) :
    ShotsInv msgs g ks js dm am { s with dataSeen := max s.dataSeen (c + 1) } :=
  { h with
    dataSeen := by have := h.dataSeen; simp only; omega
    carried := fun k t => by
      obtain ⟨e, x, y⟩ := h.carried k t
      exact ⟨e, by simp only; omega, y⟩ }

/-- A step at the receiver, for one-shot `k`, which it has not closed. -/
theorem ShotsInv.at_receiver (h : ShotsInv msgs g ks js dm am s) {k : Nat} (lt : k < s.count)
    (stillOpen : (g k).shut = false) (far : ∀ j, (g j).touched = true → j < k + 32766)
    {n : Nat} {r : Rx} {shut : Bool}
    (holds : Group (msgs k) { g k with n := n, rx := r, touched := true, shut := shut })
    (le : (g k).n ≤ n)
    (kept : ∀ i, Has (segment (msgs k)) 0 (g k).n (g k).rx i → Has (segment (msgs k)) 0 n r i)
    (carried : ∃ e, e < s.dataSeen ∧ name k ∈ named s.data e ∧ k < dm e)
    {b : Inbox} (rx : b.rx = fun x => if x = name k then r else s.inbox.rx x)
    (opened : ∀ x, x ∈ b.opened ↔ (x = name k ∨ x ∈ s.inbox.opened) ∧ ¬ (shut = true ∧ x = name k))
    (closed : b.closed = if shut then (fun x =>
      if x = (name k + 32768) % 65536 ∨ x = (name k + 32769) % 65536 then none
      else if x = name k then some r.cumulative else s.inbox.closed x) else s.inbox.closed) :
    ShotsInv msgs (upd g k { g k with n := n, rx := r, touched := true, shut := shut })
      (if n = (msgs k).length then ks ++ [k] else ks) js dm am
      { s with
        inbox := b
        out := s.out ++ if n = (msgs k).length then [(name k, (msgs k).flatten)] else [] } := by
  have near := h.recent stillOpen
  have part : (g k).n ≠ (msgs k).length := fun e => by
    simp [(h.group k).whole e] at stillOpen
  have notOut : k ∉ ks := fun m => part ((h.outDone k).1 m)
  have notTold : k ∉ js := fun m => part (h.toldDone k m)
  have other : ∀ j, j ≠ k → upd g k { g k with n := n, rx := r, touched := true, shut := shut } j
      = g j := fun j ne => upd_other _ _ ne
  have name_ne : ∀ j, j ≠ k → j < s.count → s.count ≤ j + 8192 → name j ≠ name k := by
    intro j _ _ _
    simp only [name]
    omega
  exact { h with
    group := fun j => by
      by_cases e : j = k
      · subst e; rw [upd_same]; exact holds
      · rw [other j e]; exact h.group j
    later := fun j lj => by
      simp only at lj
      rw [other j (by omega)]
      exact h.later j lj
    live := fun id m => by
      obtain ⟨j, e, lj, no, w⟩ := h.live id m
      refine ⟨j, e, lj, no, ?_⟩
      by_cases e : j = k
      · subst e; rw [upd_same]; exact w
      · rw [other j e]; exact w
    undrained := fun j lj no => by
      by_cases e : j = k
      · subst e; rw [upd_same]; exact h.undrained j lj no
      · rw [other j e]; exact h.undrained j lj no
    toldDone := fun j m => by
      rw [other j (fun e => notTold (e ▸ m))]
      exact h.toldDone j m
    out := by
      by_cases e : n = (msgs k).length
      · simp [e, h.out]
      · simp [e, h.out]
    outOnce := by
      split
      · refine List.nodup_append.2 ⟨h.outOnce, by simp, ?_⟩
        intro a m b' m'
        simp only [List.mem_singleton] at m'
        rintro rfl
        exact notOut (m' ▸ m)
      · exact h.outOnce
    outDone := fun j => by
      by_cases e : j = k
      · subst e
        rw [upd_same]
        by_cases e : n = (msgs j).length
        · simp [e]
        · simp [e, notOut]
      · rw [other j e]
        split
        · simp [e, h.outDone j]
        · exact h.outDone j
    opened := fun id m => by
      obtain ⟨m, notShut⟩ := (opened id).1 m
      by_cases e : id = name k
      · refine ⟨k, e, ?_⟩
        rw [upd_same]
        exact ⟨by simpa [e] using notShut, rfl, by simp [rx, e]⟩
      · obtain ⟨j, e', sh, t, w⟩ := h.opened id (m.resolve_left e)
        have ne : j ≠ k := fun x => e (x ▸ e')
        refine ⟨j, e', ?_⟩
        rw [other j ne]
        exact ⟨sh, t, by simpa [rx, e] using w⟩
    unopened := fun j sh t => by
      refine (opened _).2 ?_
      by_cases e : j = k
      · subst e
        rw [upd_same] at sh
        simp only at sh
        exact ⟨.inl rfl, by simp [sh]⟩
      · rw [other j e] at sh t
        have := name_ne j e (h.sent t) (h.recent sh)
        exact ⟨.inr (h.unopened j sh t), fun x => this x.2⟩
    closed := fun id c w => by
      simp only [closed] at w
      have old : s.inbox.closed id = some c →
          (shut = true → id ≠ (name k + 32768) % 65536 ∧ id ≠ (name k + 32769) % 65536) →
          ∃ j, id = name j ∧
            (upd g k { g k with n := n, rx := r, touched := true, shut := shut } j).shut = true ∧
            c = (upd g k { g k with n := n, rx := r, touched := true, shut := shut } j).rx.cumulative ∧
            (upd g k { g k with n := n, rx := r, touched := true, shut := shut } (j + 32767)).shut
              = false := by
        intro w apart
        obtain ⟨j, e, sh, cum, gone⟩ := h.closed id c w
        have ne : j ≠ k := fun x => by simp [x, stillOpen] at sh
        refine ⟨j, e, ?_⟩
        rw [other j ne]
        refine ⟨sh, cum, ?_⟩
        by_cases half : j + 32767 = k
        · rw [half, upd_same]
          cases shut with
          | false => rfl
          | true =>
            have := apart rfl
            have := half_named j
            rw [half] at this
            omega
        · rw [other _ half]; exact gone
      cases shut with
      | false => exact old (by simpa using w) (fun x => by simp at x)
      | true =>
        simp only [ite_true] at w
        split at w
        · simp at w
        · rename_i apart
          split at w
          · rename_i e
            refine ⟨k, e, ?_⟩
            rw [upd_same, other _ (by omega)]
            refine ⟨rfl, by simpa using w.symm, ?_⟩
            cases sh : (g (k + 32767)).shut with
            | false => rfl
            | true =>
              have := far _ ((h.group _).shut sh)
              omega
          · exact old w fun _ => not_or.1 apart
    shut := fun j sh => by
      by_cases e : j = k
      · subst e
        rw [upd_same] at sh
        simp only at sh
        refine .inl ?_
        have : name j ≠ (name j + 32768) % 65536 ∧ name j ≠ (name j + 32769) % 65536 := by
          simp only [name]; omega
        simp [closed, sh, this]
      · rw [other j e] at sh
        have reach := far j ((h.group j).shut sh)
        by_cases gone : k ≥ j + 32766 ∧ shut = true
        · exact .inr ⟨k, by rw [upd_same]; exact gone.2, by omega⟩
        · rcases h.shut j sh with w | ⟨k', sh', le'⟩
          · refine .inl ?_
            cases shut with
            | false => simpa [closed] using w
            | true =>
              have := half_apart reach (by
                have : ¬ k ≥ j + 32766 := fun x => gone ⟨x, rfl⟩
                omega)
              simp only [closed, ite_true, this, ite_false]
              split
              · rfl
              · exact w
          · have ne : k' ≠ k := fun x => by simp [x, stillOpen] at sh'
            exact .inr ⟨k', by rw [other k' ne]; exact sh', le'⟩
    carried := fun j t => by
      by_cases e : j = k
      · subst e; exact carried
      · rw [other j e] at t; exact h.carried j t
    genuine := fun c segments there p mem => by
      obtain ⟨j, i, e, x, y, z⟩ := h.genuine c segments there p mem
      refine ⟨j, i, e, x, y, ?_⟩
      by_cases e : j = k
      · subst e; rw [upd_same]; exact z
      · rw [other j e]; exact z
    truthful := fun c blocks there p mem => by
      obtain ⟨j, m, e, x, y, z⟩ := h.truthful c blocks there p mem
      refine ⟨j, m, e, x, y, ?_⟩
      by_cases e : j = k
      · subst e; rw [upd_same]; exact z.mono le kept
      · rw [other j e]; exact z }

theorem step_giveUp (h : ShotsInv msgs g ks js dm am s) {id : Nat} (m : id ∈ s.inbox.opened) :
    ∃ g', ShotsInv msgs g' ks js dm am { s with inbox := s.inbox.close id } := by
  obtain ⟨k, e, sh, t, w⟩ := h.opened id m
  subst e
  have part : (g k).n ≠ (msgs k).length := fun e => by simp [(h.group k).whole e] at sh
  have := h.recent sh
  have := h.at_receiver (h.sent t) sh (fun j t' => by have := h.sent t'; omega) (n := (g k).n)
    (r := (g k).rx) (shut := true) (b := s.inbox.close (name k))
    (by simpa [t] using (h.group k).giveUp t) (Nat.le_refl _) (fun _ x => x) (h.carried k t)
    (by funext x; simp only [Inbox.close]; split
        · rename_i e; rw [e, w]
        · rfl)
    (fun x => by
      simp only [Inbox.close, List.mem_filter, bne_iff_ne, true_and]
      by_cases e : x = name k
      · simp [e]
      · simp [e])
    (by simp [Inbox.close, w])
  simp only [part, ite_false, List.append_nil] at this
  exact ⟨_, this⟩

/-- A segment of one-shot `k` arriving, from a datagram within reach. -/
theorem step_deliver (ok : Sendable msgs) (h : ShotsInv msgs g ks js dm am s) {c : Nat}
    {segments : List (Nat × Nat × Frame)} {p : Nat × Nat × Frame}
    (there : s.data[c]? = some segments) (mem : p ∈ segments) (inReach : s.dataSeen ≤ c + 64) :
    ∃ g' ks', ShotsInv msgs g' ks' js dm am { s with
      inbox := (s.inbox.accept limit p.1 p.2.1 p.2.2).1
      out := s.out ++ (s.inbox.accept limit p.1 p.2.1 p.2.2).2.1.map fun m => (p.1, m)
      dataSeen := max s.dataSeen (c + 1) } := by
  have inside := getElem?_lt there
  obtain ⟨k, i, e, lt, near, cut⟩ := h.genuine c segments there p mem
  have sent : k < s.count := by
    have := (h.dataMono c c (Nat.le_refl _) inside).2
    omega
  have far : ∀ j, (g j).touched = true → j < k + 32766 :=
    fun j t => h.data_reach inside inReach near t
  obtain ⟨closed, opened, rx⟩ := h.lookup (Nat.le_of_lt sent) far
  have seen := h.see inside
  have carried : ∃ e, e < max s.dataSeen (c + 1) ∧ name k ∈ named s.data e ∧ k < dm e :=
    ⟨c, by omega, by have := named_of there mem; rwa [e] at this, lt⟩
  subst e
  simp only [Inbox.accept]
  split
  · exact ⟨g, ks, by simpa using seen⟩
  · rename_i notClosed
    split
    · exact ⟨g, ks, by simpa using seen⟩
    · have sh : (g k).shut = false := by
        cases sh : (g k).shut with
        | false => rfl
        | true => simp [closed, sh] at notClosed
      have start : (if name k ∈ s.inbox.opened then s.inbox.rx (name k) else .fresh)
          = (g k).rx := by
        split
        · rename_i m; exact rx m
        · rename_i m
          refine ((h.group k).untouched ?_).1.symm
          cases t : (g k).touched with
          | false => rfl
          | true => exact absurd (opened.2 ⟨sh, t⟩) m
      rw [start]
      obtain ⟨n', holds, out, le, kept, _⟩ := (h.group k).arrive (ok k).2 sh cut
      rw [out]
      refine ⟨upd g k { g k with
          n := n', rx := ((g k).rx.accept (wire 0 i) (segment (msgs k) i)).1, touched := true,
          shut := decide (n' = (msgs k).length) },
        if n' = (msgs k).length then ks ++ [k] else ks, ?_⟩
      · have := seen.at_receiver sent sh far holds le kept carried
          (b := (if (if n' = (msgs k).length then [(msgs k).flatten] else []).isEmpty then
              { s.inbox with
                opened := if name k ∈ s.inbox.opened then s.inbox.opened
                  else name k :: s.inbox.opened
                rx := fun x => if x = name k then
                  ((g k).rx.accept (wire 0 i) (segment (msgs k) i)).1 else s.inbox.rx x }
            else Inbox.close { s.inbox with
                opened := if name k ∈ s.inbox.opened then s.inbox.opened
                  else name k :: s.inbox.opened
                rx := fun x => if x = name k then
                  ((g k).rx.accept (wire 0 i) (segment (msgs k) i)).1 else s.inbox.rx x } (name k)))
          (by split
              · rfl
              · rfl)
          (fun x => by
            have open' : x ∈ (if name k ∈ s.inbox.opened then s.inbox.opened
                else name k :: s.inbox.opened) ↔ x = name k ∨ x ∈ s.inbox.opened := by
              split
              · rename_i m
                exact ⟨.inr, fun y => y.elim (fun e => e ▸ m) id⟩
              · exact List.mem_cons
            by_cases e : n' = (msgs k).length
            · simp only [e, ite_true, List.isEmpty_cons, Bool.false_eq_true, ite_false, Inbox.close,
                List.mem_filter, open', decide_true, true_and, bne_iff_ne, ne_eq]
            · simp [e, open'])
          (by
            by_cases e : n' = (msgs k).length
            · simp [e, Inbox.close]
            · simp [e])
        by_cases e : n' = (msgs k).length
        · simpa [e] using this
        · simpa [e] using this

/-- What an honest ACK does to a one-shot that is still live. -/
theorem ShotsInv.answer (ok : Sendable msgs) (h : ShotsInv msgs g ks js dm am s) {c : Nat}
    {blocks : List (Nat × Ack)} {p : Nat × Ack} (there : s.acks[c]? = some blocks)
    (mem : p ∈ blocks) (inReach : s.acksSeen ≤ c + 64) (m : p.1 ∈ s.outbox.live) :
    ∃ k, p.1 = name k ∧ k < s.count ∧ s.count ≤ k + 8192 ∧ k ∉ js ∧ k < am c ∧
      s.outbox.shot p.1 = ⟨msgs k, (g k).cut, (g k).tx⟩ ∧
      ∃ t b, (g k).tx.acknowledge p.2 = some t ∧
        Group (msgs k) { g k with tx := t, base := b } := by
  have inside := getElem?_lt there
  obtain ⟨k, at', e, known, near, truth⟩ := h.truthful c blocks there p mem
  obtain ⟨k', e', lt, near', no, shot⟩ := h.owner m
  have same := h.ack_reach inside inReach known near (e.symm.trans e') lt near'
  subst same
  obtain ⟨t, b, took, holds, _⟩ := (h.group k').acknowledge (ok k').2 truth
  exact ⟨k', e, lt, near', no, known, shot, t, b, took, holds⟩

theorem step_deliverAck (ok : Sendable msgs) (h : ShotsInv msgs g ks js dm am s) {c : Nat}
    {blocks : List (Nat × Ack)} {p : Nat × Ack} (there : s.acks[c]? = some blocks)
    (mem : p ∈ blocks) (inReach : s.acksSeen ≤ c + 64) :
    ∃ g' js', ShotsInv msgs g' ks js' dm am { s with
      outbox := (s.outbox.acknowledge p.1 p.2).1
      told := s.told ++
        if (s.outbox.acknowledge p.1 p.2).2 = .finished then [p.1] else []
      acksSeen := max s.acksSeen (c + 1) } := by
  have inside := getElem?_lt there
  have seenLe : max s.acksSeen (c + 1) ≤ s.acks.length := by have := h.acksSeen; omega
  have reported : ∀ j ∈ js, ∃ e, e < max s.acksSeen (c + 1) ∧ name j ∈ named s.acks e ∧
      j < am e := fun j m => by
    obtain ⟨e, x, y⟩ := h.reported j m
    exact ⟨e, by omega, y⟩
  simp only [Outbox.acknowledge]
  split
  · rename_i m
    obtain ⟨k, e, lt, near, no, known, shot, t, b, took, holds⟩ :=
      h.answer ok there mem inReach m
    have others : ∀ id ∈ s.outbox.live, id ≠ name k → ∃ j, id = name j ∧ j < s.count ∧
        j ∉ js ∧ j ≠ k ∧ s.outbox.shot id = ⟨msgs j,
          (upd g k { g k with tx := t, base := b } j).cut,
          (upd g k { g k with tx := t, base := b } j).tx⟩ := by
      intro id m ne
      obtain ⟨j, e, lt, no, w⟩ := h.live id m
      have ne' : j ≠ k := fun x => ne (x ▸ e)
      exact ⟨j, e, lt, no, ne', by rw [upd_other _ _ ne']; exact w⟩
    simp only [shot, took]
    split
    · rename_i done
      simp only [Shot.drained, Bool.and_eq_true, beq_iff_eq] at done
      have all := holds.drained done.1 done.2
      refine ⟨upd g k { g k with tx := t, base := b }, js ++ [k], ?_⟩
      have := h.at_sender lt (Nat.le_refl _) holds (js' := js ++ [k])
        (o := { s.outbox with live := s.outbox.live.filter (· != p.1) }) rfl
        (fun id m => by
          simp only [List.mem_filter, bne_iff_ne, e] at m
          obtain ⟨j, x, y, z, ne, w⟩ := others id m.1 m.2
          exact ⟨j, x, y, by simp [z, ne], w⟩)
        (fun j lj => by
          by_cases same : j = k
          · exact .inl (by simp [same])
          · rcases h.owed j lj with x | ⟨x, y⟩
            · exact .inl (by simp [x])
            · refine .inr ⟨?_, y⟩
              have : name j ≠ name k := by simp only [name]; omega
              simp [x, e, this])
        (fun j m => by simp [m]) (fun no => absurd (by simp) no)
        (List.nodup_append.2 ⟨h.toldOnce, by simp, fun a x b y => by
          simp only [List.mem_singleton] at y
          rintro rfl
          exact no (y ▸ x)⟩)
        (fun j m => by
          simp only [List.mem_append, List.mem_singleton] at m
          rcases m with m | m
          · exact h.toldDone j m
          · rw [m]; exact all)
        seenLe
        (fun j m => by
          simp only [List.mem_append, List.mem_singleton] at m
          rcases m with m | m
          · exact reported j m
          · refine ⟨c, by omega, ?_, by rw [m]; exact known⟩
            have := named_of there mem
            rwa [e, ← m] at this)
      simpa [h.told, e] using this
    · rename_i more
      refine ⟨upd g k { g k with tx := t, base := b }, js, ?_⟩
      have := h.at_sender lt (Nat.le_refl _) holds (js' := js)
        (o := s.outbox.put p.1 ⟨msgs k, (g k).cut, t⟩) rfl
        (fun id m => by
          by_cases same : id = name k
          · exact ⟨k, same, lt, no, by simp [Outbox.put, e, same]⟩
          · obtain ⟨j, x, y, z, _, w⟩ := others id m same
            exact ⟨j, x, y, z, by simpa [Outbox.put, e, same] using w⟩)
        h.owed (fun _ m => m)
        (fun _ x y => more (by simp [Shot.drained, x, y]))
        h.toldOnce h.toldDone seenLe reported
      simpa [h.told] using this
  · refine ⟨g, js, ?_⟩
    have still : ShotsInv msgs g ks js dm am { s with acksSeen := max s.acksSeen (c + 1) } :=
      { h with acksSeen := seenLe, reported := reported }
    split
    · rename_i highest _
      by_cases z : distance highest p.1 ≤ 0
      · simpa [z] using still
      · simpa [z] using still
    · simpa using still

theorem reachable_shotsInv (ok : Sendable msgs) (h : Shots.Reachable msgs limit s) :
    ∃ g ks js dm am, ShotsInv msgs g ks js dm am s := by
  induction h with
  | start => exact ⟨_, _, _, _, _, shotsInv_start ok⟩
  | step _ st ih =>
    obtain ⟨g, ks, js, dm, am, i⟩ := ih
    cases st with
    | send o room => exact ⟨_, _, _, _, _, step_send ok i room⟩
    | cut id live room more =>
      obtain ⟨_, i⟩ := step_cut i live room more
      exact ⟨_, _, _, _, _, i⟩
    | transmit segments fits live => exact ⟨_, _, _, _, _, step_transmit i fits live⟩
    | deliver c segments p there mem inReach =>
      obtain ⟨_, _, i⟩ := step_deliver ok i there mem inReach
      exact ⟨_, _, _, _, _, i⟩
    | report blocks fits known => exact ⟨_, _, _, _, _, step_report i fits known⟩
    | deliverAck c blocks p there mem inReach =>
      obtain ⟨_, _, i⟩ := step_deliverAck ok i there mem inReach
      exact ⟨_, _, _, _, _, i⟩
    | giveUp id opened =>
      obtain ⟨_, i⟩ := step_giveUp i opened
      exact ⟨_, _, _, _, _, i⟩

/-! ## What follows -/

/-- **Each one-shot at most once, whole, and an acknowledgement means delivery.**
Whatever the network does, `ks` lists the one-shots delivered, none twice, each with
exactly the message sent under its id; and every one reported acknowledged is among
them, none reported twice. -/
theorem one_shots (ok : Sendable msgs) (h : Shots.Reachable msgs limit s) :
    ∃ ks js : List Nat, ks.Nodup ∧ js.Nodup ∧ (∀ k ∈ ks, k < s.count) ∧ (∀ k ∈ js, k ∈ ks) ∧
      s.out = (ks.map fun k => (name k, (msgs k).flatten)) ∧ s.told = js.map name := by
  obtain ⟨g, ks, js, dm, am, i⟩ := reachable_shotsInv ok h
  refine ⟨ks, js, i.outOnce, i.toldOnce, fun k m => ?_, fun k m => ?_, i.out, i.told⟩
  · exact i.sent ((i.group k).shut ((i.group k).whole ((i.outDone k).1 m)))
  · exact (i.outDone k).2 (i.toldDone k m)

/-- **An id is free when it comes around.** The next one-shot's id is never 0, no
unacknowledged one-shot uses it, and the receiver has forgotten the last one that did. -/
theorem next_id_free (ok : Sendable msgs) (h : Shots.Reachable msgs limit s) :
    s.outbox.next ≠ 0 ∧ s.outbox.next ∉ s.outbox.live ∧ s.outbox.next ∉ s.inbox.opened ∧
      s.inbox.closed s.outbox.next = none := by
  obtain ⟨g, ks, js, dm, am, i⟩ := reachable_shotsInv ok h
  have fresh := i.later s.count (Nat.le_refl _)
  obtain ⟨closed, opened, _⟩ := i.lookup (Nat.le_refl s.count) fun j t => by
    have := i.sent t; omega
  rw [i.next]
  refine ⟨by simp [name], fun m => ?_, fun m => ?_, by simp [closed, fresh, Peer.fresh]⟩
  · obtain ⟨k, e, lt, near, _⟩ := i.owner m
    simp only [name] at e
    omega
  · have := (opened.1 m).2
    simp [fresh, Peer.fresh] at this

/-- The span refuses no one-shot while every unacknowledged one is among the 8,190 sent
just before it. -/
theorem send_succeeds (ok : Sendable msgs) (h : Shots.Reachable msgs limit s)
    (recent : ∀ id ∈ s.outbox.live, ∃ k, id = name k ∧ k < s.count ∧ s.count ≤ k + 8190) :
    (s.outbox.send (msgs s.count)).isSome := by
  obtain ⟨g, ks, js, dm, am, i⟩ := reachable_shotsInv ok h
  simp only [Outbox.send, i.next]
  have all : (s.outbox.live.all fun j => (name s.count + 65536 - j) % 65536 < 8192) = true := by
    simp only [List.all_eq_true, decide_eq_true_eq]
    intro id m
    obtain ⟨k, e, _, _⟩ := recent id m
    subst e
    have := name_range k
    have := name_add k (d := s.count - k) (by omega)
    rw [show k + (s.count - k) = s.count by omega] at this
    omega
  simp [all]

/-- An honest ACK for a one-shot is never taken for a forgery. -/
theorem one_shot_ack_never_refused (ok : Sendable msgs) (h : Shots.Reachable msgs limit s)
    {c : Nat} {blocks : List (Nat × Ack)} {p : Nat × Ack} (there : s.acks[c]? = some blocks)
    (mem : p ∈ blocks) (inReach : s.acksSeen ≤ c + 64) :
    (s.outbox.acknowledge p.1 p.2).2 ≠ .refused := by
  obtain ⟨g, ks, js, dm, am, i⟩ := reachable_shotsInv ok h
  unfold Outbox.acknowledge
  split
  · rename_i m
    obtain ⟨k, _, _, _, _, _, shot, t, b, took, _⟩ := i.answer ok there mem inReach m
    simp only [shot, took]
    split <;> simp
  · split
    · dsimp only
      split <;> simp
    · simp

/-- The receiver closed the group with segments still missing: its lifetime ran out. -/
def Shots.gaveUp (s : Shots) (id : Nat) : Prop :=
  ∃ c, s.inbox.closed id = some c ∧ (c + 1) % 65536 ≠ (s.outbox.shot id).pieces.length

/-- **Never stuck.** While any one-shot is unacknowledged and the receiver has given
none of them up, one of them can move: it has nothing in flight and a segment to cut,
or one round trip that gets through acknowledges its oldest segment. So the limit on
open groups, any limit but 0, can never hold every one-shot back. -/
theorem one_shots_never_stuck (ok : Sendable msgs) (h : Shots.Reachable msgs limit s)
    (some : s.outbox.live ≠ []) (room : 0 < limit)
    (kept : ∀ id ∈ s.outbox.live, ¬ s.gaveUp id) :
    ∃ id ∈ s.outbox.live, let shot := s.outbox.shot id
      (shot.tx.base = shot.tx.next ∧ shot.tx.span < 256 ∧ shot.cut < shot.pieces.length) ∨
      ∃ f, shot.tx.slots shot.tx.base = Option.some f ∧
        ∃ a, (s.inbox.accept limit id shot.tx.base f).1.report id = Option.some a ∧
          ∃ t, shot.tx.acknowledge a = Option.some t ∧
            t.base ≠ shot.tx.base ∧ t.slots shot.tx.base = none := by
  obtain ⟨g, ks, js, dm, am, i⟩ := reachable_shotsInv ok h
  have choice : ∃ k, name k ∈ s.outbox.live ∧
      (name k ∈ s.inbox.opened ∨ s.inbox.opened.length < limit) := by
    cases o : s.inbox.opened with
    | nil =>
      obtain ⟨id, m⟩ := List.exists_mem_of_ne_nil _ some
      obtain ⟨k, e, _⟩ := i.owner m
      exact ⟨k, e ▸ m, .inr (by simpa using room)⟩
    | cons id rest =>
      have m : id ∈ s.inbox.opened := by simp [o]
      obtain ⟨k, e, sh, t, _⟩ := i.opened id m
      rcases i.owed k (i.sent t) with x | ⟨x, _⟩
      · simp [i.toldShut x] at sh
      · exact ⟨k, x, .inl (by simp [e])⟩
  obtain ⟨k₀, m, admitted⟩ := choice
  refine ⟨name k₀, m, ?_⟩
  obtain ⟨k, e, lt, near, no, shot⟩ := i.owner m
  have whole := kept _ m
  rw [e] at admitted shot whole ⊢
  have grp := i.group k
  have len := (ok k).2
  have cl := grp.cut_le
  have nl := grp.n_le
  obtain ⟨closed, opened, rx⟩ := i.lookup (Nat.le_of_lt lt) fun j t => by
    have := i.sent t; omega
  simp only [shot]
  by_cases empty : (g k).tx.base = (g k).tx.next
  · refine .inl ⟨empty, ?_, ?_⟩
    · simp only [Tx.span, empty]; omega
    · have := i.undrained k lt no empty
      omega
  · refine .inr ?_
    have ble := grp.tx.le
    have flying : (g k).base < (g k).cut := by
      by_cases x : (g k).base = (g k).cut
      · exact absurd (by rw [grp.tx.base, grp.tx.next, x]) empty
      · omega
    obtain ⟨f, w⟩ := Option.isSome_iff_exists.1 (grp.front flying)
    obtain ⟨b, lo, hi, e1, e2⟩ := grp.tx.slots _ _ w
    have : b = (g k).base := by simp only [wire] at e1; omega
    subst this
    subst e2
    rw [grp.tx.base]
    refine ⟨_, w, ?_⟩
    have base : ∀ {t : Tx}, (t.base ≠ (g k).tx.base ∧ t.slots (g k).tx.base = none) →
        t.base ≠ wire 0 (g k).base ∧ t.slots (wire 0 (g k).base) = none := fun x => by
      rwa [grp.tx.base] at x
    cases sh : (g k).shut with
    | true =>
      simp only [sh, ite_true] at closed
      have all : (g k).n = (msgs k).length := by
        by_cases x : (g k).n = (msgs k).length
        · exact x
        · refine absurd ⟨_, closed, ?_⟩ whole
          rw [shot, grp.rx.cumulative]
          simp only
          omega
      obtain ⟨t, took, moved⟩ := grp.moves len flying grp.last_word (.inl (by omega))
      refine ⟨_, ?_, t, took, base moved⟩
      simp [Inbox.accept, Inbox.report, closed]
    | false =>
      simp only [sh, Bool.false_eq_true, ite_false] at closed
      have start : (if name k ∈ s.inbox.opened then s.inbox.rx (name k) else .fresh)
          = (g k).rx := by
        split
        · rename_i m; exact rx m
        · rename_i m
          refine (grp.untouched ?_).1.symm
          cases t : (g k).touched with
          | false => rfl
          | true => exact absurd (opened.2 ⟨sh, t⟩) m
      have admit : ¬ (name k ∉ s.inbox.opened ∧ limit ≤ s.inbox.opened.length) := by
        rintro ⟨x, y⟩
        rcases admitted with z | z
        · exact x z
        · omega
      obtain ⟨n', holds, out, _, _, has⟩ := grp.arrive len sh flying
      have apart : ¬ (name k = (name k + 32768) % 65536 ∨ name k = (name k + 32769) % 65536) :=
        half_apart (by omega) (by omega)
      simp only [Inbox.accept, closed, Option.isSome_none, Bool.false_eq_true, ite_false, admit,
        start, out]
      by_cases all : n' = (msgs k).length
      · obtain ⟨t, took, moved⟩ := holds.moves len flying holds.last_word (.inl (by
          simp only; omega))
        refine ⟨_, ?_, t, took, base moved⟩
        simp [all, Inbox.report, Inbox.close, apart]
      · obtain ⟨t, took, moved⟩ := holds.moves len flying (ack_truthful holds.rx).1
          (ack_complete holds.rx has)
        refine ⟨_, ?_, t, took, base moved⟩
        by_cases m : name k ∈ s.inbox.opened
        · simp [all, Inbox.report, closed, m]
        · simp [all, Inbox.report, closed, m]

end Lyte
