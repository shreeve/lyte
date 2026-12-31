/-!
# Finding the host again

The model of `Client/Sources/LyteClientCore/RoamingPolicy.swift`: when the client scans
and dials after its session goes quiet, closes, or its network changes. Times are whole
microseconds. An address is a number; ports and the matching of a sighting to the pinned
identity are left out, so a scan here either sights the host somewhere or does not.
-/

namespace Lyte.Roam

structure Config where
  scanAfter : Nat := 3000000
  redialAfter : Nat := 8000000
  grace : Nat := 3000000
  scanFloor : Nat := 1000000
  scanCeiling : Nat := 15000000
  dialFloor : Nat := 2000000
  dialCeiling : Nat := 30000000
  budget : Nat := 45000000

inductive Act where
  | scan
  | dial (address : Nat) (discovered : Bool)
  | expired
  deriving DecidableEq, Repr

structure Policy where
  address : Nat
  alive : Bool := true
  establishBy : Option Nat := none
  expired : Bool := false
  silentSince : Option Nat := none
  graceUntil : Option Nat := none
  waived : Bool := false
  scanning : Bool := false
  scanInFlight : Bool := false
  nextScanAt : Option Nat := none
  scanGap : Nat
  /-- The address being dialed. -/
  dialing : Option Nat := none
  /-- `sightingAwaitingDial`. -/
  held : Option Nat := none
  dialAt : Nat := 0
  dialGap : Nat
  /-- `pendingSameAddressSighting`. -/
  pending : Option Nat := none
  deriving DecidableEq, Repr

def Policy.new (c : Config) (address : Nat) : Policy :=
  { address, scanGap := c.scanFloor, dialGap := c.dialFloor }

/-- `sameAddressRedialReadyAt`. -/
def Policy.redialAt (c : Config) (p : Policy) : Option Nat :=
  if p.alive ∧ p.pending.isSome then
    p.silentSince.map fun s => if p.waived then s else s + c.redialAfter
  else none

/-- `probeDialPending`. -/
def Policy.probing (p : Policy) : Bool := !p.alive && p.dialing.isNone && !p.expired

/-- `nextDeadline`, as the deadlines it takes the least of. -/
def Policy.deadlines (c : Config) (p : Policy) : List Nat :=
  (if p.alive ∧ !p.scanning then (p.silentSince.map (· + c.scanAfter)).toList else []) ++
  p.graceUntil.toList ++
  (if p.scanning ∧ !p.scanInFlight then p.nextScanAt.toList else []) ++
  (if p.probing then [p.dialAt] else []) ++
  (p.redialAt c).toList ++
  (if p.dialing.isNone then p.establishBy.toList else [])

/-- `beginScanningIfNeeded`. -/
def Policy.beginScanning (c : Config) (p : Policy) : Policy × List Act :=
  if p.scanning then (p, [])
  else if p.scanInFlight then ({ p with scanning := true, scanGap := c.scanFloor }, [])
  else ({ p with scanning := true, scanGap := c.scanFloor, nextScanAt := none,
                 scanInFlight := true }, [.scan])

/-- `scheduleNextScan`. -/
def Policy.schedule (c : Config) (p : Policy) (now : Nat) : Policy :=
  { p with nextScanAt := some (now + p.scanGap), scanGap := min (p.scanGap * 2) c.scanCeiling }

/-- `dialNow`. -/
def Policy.dial (p : Policy) (address : Nat) (discovered : Bool) : Policy × List Act :=
  if p.dialing.isSome then (p, [])
  else ({ p with alive := false, pending := none, dialing := some address },
        [.dial address discovered])

/-- `dialSighting`. -/
def Policy.dialSighting (c : Config) (p : Policy) (address now : Nat) : Policy × List Act :=
  if address ≠ p.address then
    Policy.dial { p with dialGap := c.dialFloor, dialAt := now } address true
  else p.dial address true

/-- `expire`. -/
def Policy.expire (p : Policy) : Policy × List Act :=
  ({ p with establishBy := none, expired := true, scanning := false, nextScanAt := none,
            held := none }, [.expired])

/-- The grace after a path change has run out. -/
def Policy.tickGrace (c : Config) (p : Policy) (now : Nat) : Policy × List Act :=
  match p.graceUntil with
  | some g =>
    if g ≤ now then
      if p.silentSince.isSome then Policy.beginScanning c { p with graceUntil := none }
      else ({ p with graceUntil := none, waived := false }, [])
    else (p, [])
  | none => (p, [])

/-- Silence has lasted long enough to look around. -/
def Policy.tickSilence (c : Config) (p : Policy) (now : Nat) : Policy × List Act :=
  match p.silentSince with
  | some s =>
    if p.alive ∧ !p.scanning ∧ s + c.scanAfter ≤ now then p.beginScanning c else (p, [])
  | none => (p, [])

/-- The sighting in hand may be dialed. -/
def Policy.tickRedial (c : Config) (p : Policy) (now : Nat) : Policy × List Act :=
  match p.redialAt c, p.pending with
  | some t, some a => if t ≤ now ∧ p.dialing.isNone then p.dial a true else (p, [])
  | _, _ => (p, [])

/-- The last known address is due a try. -/
def Policy.tickProbe (p : Policy) (now : Nat) : Policy × List Act :=
  if p.probing ∧ p.dialAt ≤ now then p.dial p.address false else (p, [])

/-- A scan is due, and this beat has not dialed. -/
def Policy.tickScan (p : Policy) (dialed : Bool) (now : Nat) : Policy × List Act :=
  match p.nextScanAt with
  | some t =>
    if p.scanning ∧ !p.scanInFlight ∧ !dialed ∧ t ≤ now then
      ({ p with nextScanAt := none, scanInFlight := true }, [.scan])
    else (p, [])
  | none => (p, [])

def Policy.outOfTime (p : Policy) (now : Nat) : Bool :=
  match p.establishBy with
  | some t => decide (t ≤ now) && p.dialing.isNone
  | none => false

def Policy.tick (c : Config) (p : Policy) (now : Nat) : Policy × List Act :=
  if p.outOfTime now then p.expire else
  let g := p.tickGrace c now
  let s := g.1.tickSilence c now
  let r := s.1.tickRedial c now
  let d := r.1.tickProbe now
  let f := d.1.tickScan (r.2 != [] || d.2 != []) now
  (f.1, g.2 ++ s.2 ++ r.2 ++ d.2 ++ f.2)

/-- An action list before what the ticked policy adds. -/
def Policy.thenTick (c : Config) (r : Policy × List Act) (now : Nat) : Policy × List Act :=
  ((r.1.tick c now).1, r.2 ++ (r.1.tick c now).2)

inductive Input where
  | connect
  | established (address : Nat)
  | wentSilent
  | evidence
  | closed
  | pathChanged
  | reconnect
  | scanned (sighting : Option Nat)
  | dialFailed
  | tick
  deriving DecidableEq, Repr

def Policy.scanned (c : Config) (p : Policy) (sighting : Option Nat) (now : Nat) :
    Policy × List Act :=
  let p := { p with scanInFlight := false }
  if !p.scanning then (p, []) else
  match sighting with
  | none => (p.schedule c now).tick c now
  | some a =>
    if a ≠ p.address ∨ !p.alive ∨ p.waived then
      match p.dialing with
      | some target =>
        (Policy.schedule c { p with held := if a ≠ target then some a else p.held } now).tick c now
      | none => p.dialSighting c a now
    else (Policy.schedule c { p with pending := some a } now).tick c now

def Policy.dialFailed (c : Config) (p : Policy) (now : Nat) : Policy × List Act :=
  if p.dialing.isNone then (p, []) else
  let p := { p with dialing := none }
  if p.outOfTime now then p.expire else
  match p.held with
  | some a => Policy.dialSighting c { p with held := none } a now
  | none =>
    let p := { p with dialAt := now + p.dialGap, dialGap := min (p.dialGap * 2) c.dialCeiling }
    let p := if p.scanning ∧ !p.scanInFlight ∧ p.nextScanAt.isNone
      then { p with nextScanAt := some now } else p
    Policy.thenTick c (p.beginScanning c) now

def Policy.apply (c : Config) (p : Policy) (i : Input) (now : Nat) : Policy × List Act :=
  match i with
  | .connect =>
    Policy.tick c { p with alive := false, establishBy := some (now + c.budget), dialAt := now } now
  | .established a =>
    ({ Policy.new c a with expired := p.expired, dialAt := now }, [])
  | .wentSilent =>
    if !p.alive then (p, [])
    else Policy.tick c { p with silentSince := p.silentSince.or (some now) } now
  | .evidence =>
    if !p.alive then (p, []) else
    let p := { p with silentSince := none, graceUntil := none, waived := false, pending := none }
    if p.scanning then
      ({ p with scanning := false, nextScanAt := none, scanGap := c.scanFloor }, [])
    else (p, [])
  | .closed =>
    Policy.thenTick c (Policy.beginScanning c { p with alive := false, pending := none }) now
  | .pathChanged =>
    if !p.alive then (p, []) else
    if p.silentSince.isSome then
      Policy.thenTick c (Policy.beginScanning c { p with waived := true, graceUntil := none }) now
    else ({ p with waived := true, graceUntil := some (now + c.grace) }, [])
  | .reconnect =>
    Policy.thenTick c (Policy.beginScanning c
      { p with alive := false, scanning := false, pending := none, scanGap := c.scanFloor,
               dialGap := c.dialFloor, dialAt := now }) now
  | .scanned a => p.scanned c a now
  | .dialFailed => p.dialFailed c now
  | .tick => p.tick c now

/-- Anything may happen in any order; only the clock never runs back. -/
inductive Reach (c : Config) (first : Nat) : Policy → Nat → Prop
  | start (now : Nat) : Reach c first (.new c first) now
  | step {p : Policy} {now : Nat} (i : Input) : Reach c first p now →
    Reach c first (p.apply c i now).1 now
  | wait {p : Policy} {now later : Nat} : Reach c first p now → now ≤ later →
    Reach c first p later

/-- Figures that make sense. -/
structure Config.Sane (c : Config) : Prop where
  dial : c.dialFloor ≤ c.dialCeiling
  scan : 0 < c.scanFloor ∧ 0 < c.scanCeiling

structure Inv (c : Config) (p : Policy) (now : Nat) : Prop where
  /-- A session in use is not also being dialed for. -/
  one : p.alive = true → p.dialing = none
  /-- Nothing searches while the session is well. -/
  well : p.alive = true → p.silentSince = none → p.scanning = false
  /-- A search never stalls. -/
  search : p.scanning = true → p.scanInFlight = true ∨ p.nextScanAt.isSome ∨ p.dialing.isSome
  dialAt : p.dialAt ≤ now + c.dialCeiling
  dialGap : p.dialGap ≤ c.dialCeiling
  scanGap : 0 < p.scanGap
  /-- The first connect's budget runs only while there is no session. -/
  budget : p.establishBy.isSome → p.alive = false

theorem sane_default : ({} : Config).Sane := ⟨by simp, by simp⟩

theorem beginScanning_inv {c : Config} {p : Policy} {now : Nat} (sane : c.Sane)
    (h : Inv c p now) (quiet : p.alive = true → p.silentSince ≠ none) :
    Inv c (p.beginScanning c).1 now := by
  obtain ⟨a, b, s, d, g, k, l⟩ := h
  have := sane.scan
  unfold Policy.beginScanning
  split
  · exact ⟨a, b, s, d, g, k, l⟩
  · split <;> constructor <;> simp_all

/-- Dialing touches nothing the search needs. -/
theorem dial_inv {c : Config} {p : Policy} {now : Nat} (address : Nat) (found : Bool)
    (h : p.dialing = none ∨ Inv c p now) (d : p.dialAt ≤ now + c.dialCeiling)
    (g : p.dialGap ≤ c.dialCeiling) (k : 0 < p.scanGap) :
    Inv c (p.dial address found).1 now := by
  unfold Policy.dial
  split
  · rcases h with e | h
    · simp_all
    · exact h
  · constructor <;> simp_all

/-- What the first two parts of a tick leave alone. -/
def Kept (p q : Policy) : Prop :=
  q.alive = p.alive ∧ q.dialing = p.dialing ∧ q.silentSince = p.silentSince ∧
    q.establishBy = p.establishBy ∧ q.expired = p.expired ∧ q.dialAt = p.dialAt ∧
    q.pending = p.pending ∧ q.address = p.address

theorem beginScanning_kept (c : Config) (p : Policy) : Kept p (p.beginScanning c).1 ∧
    (p.beginScanning c).1.graceUntil = p.graceUntil ∧
    (p.beginScanning c).1.scanning = true ∧ (p.beginScanning c).1.waived = p.waived := by
  unfold Policy.beginScanning Kept
  split
  · simp_all
  · split <;> simp

theorem grace_spec {c : Config} {p : Policy} {now : Nat} (sane : c.Sane) (h : Inv c p now) :
    let q := (p.tickGrace c now).1
    Inv c q now ∧ Kept p q ∧ ∀ g, q.graceUntil = some g → now < g := by
  unfold Policy.tickGrace
  split
  · rename_i g e
    split
    · split
      · rename_i quiet
        have h' : Inv c { p with graceUntil := none } now := ⟨h.1, h.2, h.3, h.4, h.5, h.6, h.7⟩
        have := beginScanning_kept c { p with graceUntil := none }
        refine ⟨beginScanning_inv sane h' (fun _ e => by
          have e : p.silentSince = none := e
          simp [e] at quiet), this.1, ?_⟩
        intro g e
        exact absurd (this.2.1.symm.trans e) (by simp)
      · exact ⟨⟨h.1, h.2, h.3, h.4, h.5, h.6, h.7⟩, by simp [Kept], by simp⟩
    · refine ⟨h, by simp [Kept], fun g' e' => ?_⟩
      rw [e] at e'; simp only [Option.some.injEq] at e'; omega
  · rename_i e
    exact ⟨h, by simp [Kept], fun g' e' => by simp [e] at e'⟩

theorem silence_spec {c : Config} {p : Policy} {now : Nat} (sane : c.Sane) (h : Inv c p now) :
    let q := (p.tickSilence c now).1
    Inv c q now ∧ Kept p q ∧ q.graceUntil = p.graceUntil ∧
      (q.alive = true → q.scanning = false → ∀ s, q.silentSince = some s →
        now < s + c.scanAfter) := by
  unfold Policy.tickSilence
  split
  · rename_i s e
    split
    · have := beginScanning_kept c p
      refine ⟨beginScanning_inv sane h (fun _ n => by simp [e] at n), this.1, this.2.1,
        fun _ no => absurd (this.2.2.1.symm.trans no) (by simp)⟩
    · rename_i no
      refine ⟨h, by simp [Kept], rfl, fun al sc s' e' => ?_⟩
      rw [e] at e'; simp only [Option.some.injEq] at e'
      have al : p.alive = true := al
      have sc : p.scanning = false := sc
      simp only [al, sc, Bool.not_false, true_and] at no; omega
  · rename_i e
    exact ⟨h, by simp [Kept], rfl, fun _ _ s' e' => by simp [e] at e'⟩

/-- A dial has just been committed to. -/
def Dialed (p q : Policy) : Prop :=
  q.alive = false ∧ q.dialing.isSome ∧ q.graceUntil = p.graceUntil

theorem redial_spec {c : Config} {p : Policy} {now : Nat} (h : Inv c p now) :
    let r := p.tickRedial c now
    Inv c r.1 now ∧ (Dialed p r.1 ∧ r.2 ≠ [] ∨
      r = (p, []) ∧ ∀ t, p.redialAt c = some t → now < t) := by
  unfold Policy.tickRedial
  split
  · rename_i t a e q
    split
    · rename_i due
      refine ⟨dial_inv a true (.inr h) h.dialAt h.dialGap h.scanGap, .inl ?_⟩
      have := due.2
      unfold Policy.dial Dialed; simp_all
    · rename_i no
      refine ⟨h, .inr ⟨rfl, fun t' e' => ?_⟩⟩
      rw [e] at e'; simp only [Option.some.injEq] at e'
      have : p.alive = true := by
        unfold Policy.redialAt at e; split at e
        · rename_i x; exact x.1
        · simp at e
      have := h.one this
      simp only [this, Option.isNone_none, and_true] at no; omega
  · rename_i none
    refine ⟨h, .inr ⟨rfl, fun t e => ?_⟩⟩
    have e' := e
    unfold Policy.redialAt at e
    split at e
    · rename_i x
      cases q : p.pending with
      | none => simp [q] at x
      | some a => exact absurd q (none t a e')
    · simp at e

theorem probe_spec {c : Config} {p : Policy} {now : Nat} (h : Inv c p now) :
    let r := p.tickProbe now
    Inv c r.1 now ∧ (Dialed p r.1 ∧ r.2 ≠ [] ∨
      r = (p, []) ∧ (p.probing = true → now < p.dialAt)) := by
  unfold Policy.tickProbe
  split
  · rename_i due
    refine ⟨dial_inv _ false (.inr h) h.dialAt h.dialGap h.scanGap, .inl ?_⟩
    have := due.1
    unfold Policy.probing at this
    unfold Policy.dial Dialed; simp_all
  · rename_i no
    exact ⟨h, .inr ⟨rfl, fun e => by simp only [e, true_and] at no; omega⟩⟩

theorem scan_spec {c : Config} {p : Policy} {now : Nat} (dialed : Bool) (h : Inv c p now) :
    let q := (p.tickScan dialed now).1
    Inv c q now ∧ Kept p q ∧ q.graceUntil = p.graceUntil ∧ q.scanning = p.scanning ∧
      q.waived = p.waived ∧
      (dialed = false → q.scanning = true → q.scanInFlight = false →
        ∀ t, q.nextScanAt = some t → now < t) := by
  unfold Policy.tickScan
  split
  · rename_i t e
    split
    · rename_i due
      refine ⟨⟨h.1, h.2, fun _ => .inl rfl, h.4, h.5, h.6, h.7⟩, by simp [Kept], rfl, rfl, rfl, ?_⟩
      simp
    · rename_i no
      refine ⟨h, by simp [Kept], rfl, rfl, rfl, fun d s f t' e' => ?_⟩
      rw [e] at e'; simp only [Option.some.injEq] at e'
      have s : p.scanning = true := s
      have f : p.scanInFlight = false := f
      simp only [d, s, f, Bool.not_false, true_and] at no; omega
  · rename_i e
    exact ⟨h, by simp [Kept], rfl, rfl, rfl, fun _ _ _ t' e' => by simp [e] at e'⟩

/-- Nothing is due at `now`, except perhaps a scan. -/
structure Settled (c : Config) (p : Policy) (now : Nat) : Prop where
  silence : p.alive = true → p.scanning = false → ∀ s, p.silentSince = some s →
    now < s + c.scanAfter
  grace : ∀ g, p.graceUntil = some g → now < g
  probe : p.probing = true → now < p.dialAt
  redial : ∀ t, p.redialAt c = some t → now < t
  budget : p.dialing = none → ∀ t, p.establishBy = some t → now < t

def ScanLater (p : Policy) (now : Nat) : Prop :=
  p.scanning = true → p.scanInFlight = false → ∀ t, p.nextScanAt = some t → now < t

/-- What a tick inside the budget leaves behind. -/
theorem tick_spec {c : Config} {p : Policy} {now : Nat} (sane : c.Sane) (h : Inv c p now)
    (intime : p.outOfTime now = false) :
    let q := (p.tick c now).1
    Inv c q now ∧ Settled c q now ∧
      (ScanLater q now ∨
        p.dialing = none ∧ (p.alive = true ∨ p.expired = false) ∧ q.dialing.isSome) := by
  unfold Policy.tick
  rw [ite_eq_right (by simp [intime])]
  obtain ⟨gi, gk, gg⟩ := grace_spec sane h
  obtain ⟨si, sk, sg, ss⟩ := silence_spec sane gi
  simp only
  generalize (p.tickGrace c now) = G at *
  generalize (G.1.tickSilence c now) = S at *
  obtain ⟨ri, r⟩ := redial_spec si
  have rd : S.1.alive = false → S.1.tickRedial c now = (S.1, []) := by
    intro a
    have : S.1.redialAt c = none := by simp [Policy.redialAt, a]
    unfold Policy.tickRedial; rw [this]
  generalize (S.1.tickRedial c now) = R at *
  obtain ⟨pi, d⟩ := probe_spec ri
  have pd : R.1.expired = true ∨ R.1.dialing.isSome → R.1.tickProbe now = (R.1, []) := by
    intro x
    have : R.1.probing = false := by
      unfold Policy.probing
      rcases x with x | x
      · simp [x]
      · cases e : R.1.dialing with
        | none => simp [e] at x
        | some _ => simp
    unfold Policy.tickProbe; simp [this]
  have rsome : R.2 ≠ [] → S.1.dialing = none := fun x => by
    cases a : S.1.alive with
    | true => exact si.one a
    | false => exact absurd (by rw [rd a]) x
  generalize (R.1.tickProbe now) = D at *
  obtain ⟨fi, fk, fg, fsc, fw, fs⟩ := scan_spec (R.2 != [] || D.2 != []) pi
  generalize (D.1.tickScan (R.2 != [] || D.2 != []) now) = F at *
  obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8⟩ := gk
  obtain ⟨s1, s2, s3, s4, s5, s6, s7, s8⟩ := sk
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8⟩ := fk
  have grace : S.1.graceUntil = G.1.graceUntil := sg
  -- Either something was dialed, or every part had nothing due.
  by_cases dialed : D.1.alive = false ∧ D.1.dialing.isSome ∧ D.1.graceUntil = S.1.graceUntil ∧
      (R.2 ≠ [] ∨ D.2 ≠ [])
  · obtain ⟨al, di, gr, act⟩ := dialed
    refine ⟨fi, ⟨fun a => by simp [f1, al] at a, fun g e => gg g (by rw [← grace, ← gr, ← fg, e]),
      fun e => ?_, fun t e => ?_, fun n => by rw [f2.symm.trans n] at di; simp at di⟩, .inr ⟨?_, ?_, by rw [f2]; exact di⟩⟩
    · have none : F.1.probing = false := by
        unfold Policy.probing; rw [f2]
        cases x : D.1.dialing with
        | none => simp [x] at di
        | some _ => simp
      exact absurd (none.symm.trans e) (by simp)
    · have none : F.1.redialAt c = none := by simp [Policy.redialAt, f1, al]
      exact absurd (none.symm.trans e) (by simp)
    · rw [← g2, ← s2]
      rcases act with x | x
      · exact rsome x
      · rcases r with ⟨⟨_, rdi, _⟩, _⟩ | ⟨same, _⟩
        · exact absurd (by rw [pd (.inr rdi)]) x
        · cases e : S.1.dialing with
          | none => rfl
          | some a => exact absurd (by rw [pd (.inr (by simp [same, e]))]) x
    · rw [← g1, ← s1, ← g5, ← s5]
      cases a : S.1.alive with
      | true => exact .inl rfl
      | false =>
        right
        cases x : S.1.expired with
        | false => rfl
        | true =>
          have same := rd a
          rw [same] at act pd
          rcases act with y | y
          · exact absurd rfl y
          · exact absurd (by rw [pd (.inl x)]) y
  · rcases r with ⟨⟨ra, rb, rc⟩, rn⟩ | ⟨rsame, rlater⟩
    · have same := pd (.inr rb)
      exact absurd ⟨by rw [same]; exact ra, by rw [same]; exact rb, by rw [same]; exact rc,
        .inl rn⟩ dialed
    · rcases d with ⟨⟨da, db, dc⟩, dn⟩ | ⟨dsame, dlater⟩
      · exact absurd ⟨da, db, by rw [dc, rsame], .inr dn⟩ dialed
      · subst dsame; subst rsame
        simp only at *
        refine ⟨fi, ⟨fun a sc s e => ss (f1 ▸ a) (fsc ▸ sc) s (f3 ▸ e),
          fun g e => gg g (by rw [← grace, ← fg, e]), fun e => ?_, fun t e => ?_, fun n t e => ?_⟩,
          .inl fun sc fl t e => fs (by simp) sc fl t e⟩
        · rw [f6]; exact dlater (by simpa [Policy.probing, f1, f2, f5] using e)
        · exact rlater t (by simpa [Policy.redialAt, f1, f3, f7, fw] using e)
        · rw [f4, s4, g4] at e
          rw [f2, s2, g2] at n
          simp only [Policy.outOfTime, e, n, Option.isNone_none, Bool.and_true,
            decide_eq_false_iff_not] at intime
          omega

theorem settled_deadlines {c : Config} {p : Policy} {now : Nat} (h : Settled c p now)
    (scan : ScanLater p now) : ∀ d ∈ p.deadlines c, now < d := by
  intro d m
  simp only [Policy.deadlines, List.mem_append, Option.mem_toList] at m
  rcases m with ((((m | m) | m) | m) | m) | m
  · split at m
    · rename_i x
      simp only [Option.mem_toList, Option.map_eq_some_iff] at m
      obtain ⟨s, e, rfl⟩ := m
      exact h.silence x.1 (by simpa using x.2) s e
    · simp at m
  · exact h.grace d m
  · split at m
    · rename_i x; exact scan x.1 (by simpa using x.2) d (by simpa using m)
    · simp at m
  · split at m
    · rename_i x; simp only [List.mem_singleton] at m; subst m; exact h.probe x
    · simp at m
  · exact h.redial d m
  · split at m
    · rename_i x; exact h.budget (by simpa using x) d (by simpa using m)
    · simp at m

/-- With nothing due, a tick does nothing. -/
theorem idle_tick {c : Config} {p : Policy} {now : Nat} (h : Settled c p now)
    (scan : ScanLater p now) : p.tick c now = (p, []) := by
  have o : p.outOfTime now = false := by
    unfold Policy.outOfTime
    cases e : p.establishBy with
    | none => rfl
    | some t =>
      cases d : p.dialing with
      | some a => simp
      | none => have := h.budget d t e; simp; omega
  have g : p.tickGrace c now = (p, []) := by
    unfold Policy.tickGrace; split
    · rename_i g e; have := h.grace g e; rw [ite_eq_right (by omega)]
    · rfl
  have s : p.tickSilence c now = (p, []) := by
    unfold Policy.tickSilence; split
    · rename_i s e
      rw [ite_eq_right]
      rintro ⟨a, b, c⟩
      have := h.silence a (by simpa using b) s e; omega
    · rfl
  have r : p.tickRedial c now = (p, []) := by
    unfold Policy.tickRedial; split
    · rename_i t a e _; have := h.redial t e; rw [ite_eq_right (by omega)]
    · rfl
  have d : p.tickProbe now = (p, []) := by
    unfold Policy.tickProbe
    rw [ite_eq_right]
    rintro ⟨a, b⟩
    have := h.probe a; omega
  have f : p.tickScan false now = (p, []) := by
    unfold Policy.tickScan; split
    · rename_i t e
      rw [ite_eq_right]
      rintro ⟨a, b, _, d⟩
      have := scan a (by simpa using b) t e; omega
    · rfl
  unfold Policy.tick
  rw [ite_eq_right (by simp [o])]
  simp [g, s, r, d, f]

theorem expire_inv {c : Config} {p : Policy} {now : Nat} (h : Inv c p now) :
    Inv c p.expire.1 now :=
  ⟨h.1, fun _ _ => rfl, fun e => by simp [Policy.expire] at e, h.4, h.5, h.6,
    fun e => by simp [Policy.expire] at e⟩

theorem tick_inv {c : Config} {p : Policy} {now : Nat} (sane : c.Sane) (h : Inv c p now) :
    Inv c (p.tick c now).1 now := by
  cases o : p.outOfTime now with
  | false => exact (tick_spec sane h o).1
  | true => unfold Policy.tick; rw [ite_eq_left o]; exact expire_inv h

/-- Two ticks at one instant always finish the work due then, so the client never spins:
the second is needed only when the first one dialed or gave up. -/
theorem no_spin {c : Config} {p : Policy} {now : Nat} (sane : c.Sane) (h : Inv c p now) :
    ∀ d ∈ ((p.tick c now).1.tick c now).1.deadlines c, now < d := by
  cases o : p.outOfTime now with
  | true =>
    have e : p.tick c now = p.expire := by unfold Policy.tick; rw [ite_eq_left o]
    have gone : p.alive = false := h.budget (by
      unfold Policy.outOfTime at o; split at o <;> simp_all)
    obtain ⟨_, st, sc | ⟨_, x, _⟩⟩ := tick_spec sane (expire_inv h)
      (by simp [Policy.outOfTime, Policy.expire] : p.expire.1.outOfTime now = false)
    · rw [e]; exact settled_deadlines st sc
    · simp [Policy.expire, gone] at x
  | false =>
    obtain ⟨i, st, sc | ⟨_, _, di⟩⟩ := tick_spec sane h o
    · rw [idle_tick st sc]; exact settled_deadlines st sc
    · have o' : (p.tick c now).1.outOfTime now = false := by
        unfold Policy.outOfTime; split
        · cases x : (p.tick c now).1.dialing <;> simp_all
        · rfl
      obtain ⟨_, st, sc | ⟨x, _⟩⟩ := tick_spec sane i o'
      · exact settled_deadlines st sc
      · simp [x] at di

theorem inv_of_reach {c : Config} {first : Nat} {p : Policy} {now : Nat} (sane : c.Sane)
    (r : Reach c first p now) : Inv c p now := by
  induction r with
  | start now =>
    have := sane.dial; have := sane.scan
    constructor <;> simp [Policy.new] <;> omega
  | wait _ le ih => exact ⟨ih.1, ih.2, ih.3, by have := ih.4; omega, ih.5, ih.6, ih.7⟩
  | @step p now i _ ih =>
    have dials := sane.dial
    have scans := sane.scan
    obtain ⟨one, well, search, at_, gap, scan, budget⟩ := ih
    cases i with
    | connect =>
      exact tick_inv sane ⟨by simp, by simp, search, by simp, gap, scan, by simp⟩
    | established a => constructor <;> simp [Policy.apply, Policy.new] <;> omega
    | wentSilent =>
      simp only [Policy.apply]
      split
      · exact ⟨one, well, search, at_, gap, scan, budget⟩
      · refine tick_inv sane ⟨one, fun _ e => ?_, search, at_, gap, scan, budget⟩
        cases x : p.silentSince <;> simp [x] at e
    | evidence =>
      simp only [Policy.apply]
      split
      · exact ⟨one, well, search, at_, gap, scan, budget⟩
      · split
        · exact ⟨one, fun _ _ => rfl, by simp, at_, gap, scans.1, budget⟩
        · rename_i no
          exact ⟨one, fun _ _ => by simpa using no, search, at_, gap, scan, budget⟩
    | closed =>
      exact tick_inv sane (beginScanning_inv sane
        ⟨by simp, by simp, search, at_, gap, scan, by simp⟩ (by simp))
    | pathChanged =>
      simp only [Policy.apply]
      split
      · exact ⟨one, well, search, at_, gap, scan, budget⟩
      · split
        · rename_i dark
          refine tick_inv sane (beginScanning_inv sane
            ⟨one, well, search, at_, gap, scan, budget⟩ fun _ e => ?_)
          have e : p.silentSince = none := e
          simp [e] at dark
        · exact ⟨one, well, search, at_, gap, scan, budget⟩
    | reconnect =>
      exact tick_inv sane (beginScanning_inv sane
        ⟨by simp, by simp, by simp, by simp, dials, scans.1, by simp⟩ (by simp))
    | tick => exact tick_inv sane ⟨one, well, search, at_, gap, scan, budget⟩
    | scanned a =>
      have later : 0 < min (p.scanGap * 2) c.scanCeiling := by omega
      simp only [Policy.apply, Policy.scanned]
      split
      · rename_i no
        exact ⟨one, well, fun e => absurd e (by simpa using no), at_, gap, scan, budget⟩
      · split
        · exact tick_inv sane ⟨one, well, fun _ => .inr (.inl rfl), at_, gap, later, budget⟩
        · split
          · split
            · exact tick_inv sane ⟨one, well, fun _ => .inr (.inl rfl), at_, gap, later, budget⟩
            · rename_i idle
              simp only [Policy.dialSighting]
              split
              · exact dial_inv _ _ (.inl idle) (Nat.le_add_right _ _) dials scan
              · exact dial_inv _ _ (.inl idle) at_ gap scan
          · exact tick_inv sane ⟨one, well, fun _ => .inr (.inl rfl), at_, gap, later, budget⟩
    | dialFailed =>
      simp only [Policy.apply, Policy.dialFailed]
      split
      · exact ⟨one, well, search, at_, gap, scan, budget⟩
      · rename_i was
        have gone : p.alive = false := by
          cases a : p.alive with
          | false => rfl
          | true => simp [one a] at was
        split
        · exact ⟨fun _ => rfl, fun _ _ => rfl, by simp [Policy.expire], at_, gap, scan,
            by simp [Policy.expire]⟩
        · split
          · simp only [Policy.dialSighting]
            split
            · exact dial_inv _ _ (.inl rfl) (Nat.le_add_right _ _) dials scan
            · exact dial_inv _ _ (.inl rfl) at_ gap scan
          · refine tick_inv sane (beginScanning_inv sane ?_ fun a => ?_)
            · have next : p.dialAt ≤ now + c.dialCeiling := at_
              split
              · exact ⟨fun _ => rfl, fun a => by simp [gone] at a, fun _ => .inr (.inl rfl),
                  by simp only; omega, Nat.min_le_right _ _, scan, fun _ => gone⟩
              · rename_i no
                refine ⟨fun _ => rfl, fun a => by simp [gone] at a, fun sc => ?_,
                  by simp only; omega, Nat.min_le_right _ _, scan, fun _ => gone⟩
                have sc : p.scanning = true := sc
                simp only [sc, true_and] at no
                show p.scanInFlight = true ∨ p.nextScanAt.isSome ∨ _
                cases x : p.scanInFlight <;> cases y : p.nextScanAt <;> simp_all
            · split at a <;> simp [gone] at a

/-! ## What that means for a client -/

/-- A client that has lost its session, and has not run out its first budget, is dialing
or will dial within the longest gap between tries. It never gives up and never gets stuck. -/
theorem always_hunting {c : Config} {first : Nat} {p : Policy} {now : Nat} (sane : c.Sane)
    (r : Reach c first p now) (lost : p.alive = false) (trying : p.expired = false) :
    p.dialing.isSome ∨ ∃ d ∈ p.deadlines c, d ≤ now + c.dialCeiling := by
  cases e : p.dialing with
  | some _ => exact .inl rfl
  | none =>
    refine .inr ⟨p.dialAt, ?_, (inv_of_reach sane r).dialAt⟩
    simp [Policy.deadlines, Policy.probing, lost, trying, e]

/-- While it is looking, a scan is under way, or scheduled, or waiting on a dial. -/
theorem search_never_stalls {c : Config} {first : Nat} {p : Policy} {now : Nat}
    (sane : c.Sane) (r : Reach c first p now) (looking : p.scanning = true) :
    p.scanInFlight = true ∨ p.nextScanAt.isSome ∨ p.dialing.isSome :=
  (inv_of_reach sane r).search looking

theorem tick_leaves_well_alone {c : Config} {p : Policy} {now : Nat} (h : Inv c p now)
    (alive : p.alive = true) (well : p.silentSince = none) :
    (p.tick c now).2 = [] ∧ (p.tick c now).1.alive = true := by
  have quiet := h.well alive well
  have budget : p.establishBy = none := by
    cases e : p.establishBy with
    | none => rfl
    | some _ => simp [h.budget (by simp [e])] at alive
  have g : (p.tickGrace c now).2 = [] ∧ (p.tickGrace c now).1.alive = true ∧
      (p.tickGrace c now).1.silentSince = none ∧ (p.tickGrace c now).1.scanning = false := by
    unfold Policy.tickGrace
    (repeat' split) <;> simp_all
  unfold Policy.tick
  rw [ite_eq_right (by simp [Policy.outOfTime, budget])]
  simp only
  generalize p.tickGrace c now = G at *
  obtain ⟨g1, g2, g3, g4⟩ := g
  have s : G.1.tickSilence c now = (G.1, []) := by simp [Policy.tickSilence, g3]
  have r : G.1.tickRedial c now = (G.1, []) := by
    have : G.1.redialAt c = none := by simp [Policy.redialAt, g3]
    unfold Policy.tickRedial; rw [this]
  have d : G.1.tickProbe now = (G.1, []) := by
    simp [Policy.tickProbe, Policy.probing, g2]
  have f : ∀ b, G.1.tickScan b now = (G.1, []) := by
    intro b; unfold Policy.tickScan; split <;> simp [g4]
  simp [s, r, d, f, g1, g2]

/-- Whatever scans, timers, and network changes bring, a session that is not silent is
never given up for a new dial. Only its own end or the user's Reconnect does that. -/
theorem healthy_session_is_kept {c : Config} {first : Nat} {p : Policy} {now : Nat}
    (sane : c.Sane) (r : Reach c first p now) (alive : p.alive = true)
    (well : p.silentSince = none) (i : Input)
    (other : i ≠ .closed ∧ i ≠ .reconnect ∧ i ≠ .connect ∧ i ≠ .wentSilent) :
    (p.apply c i now).2 = [] ∧ (p.apply c i now).1.alive = true := by
  have h := inv_of_reach sane r
  have quiet := h.well alive well
  have idle := h.one alive
  cases i <;> simp_all [Policy.apply, Policy.scanned, Policy.dialFailed, Policy.new]
  exact tick_leaves_well_alone h alive well

/-- A network change dials a host already in sight at once: nothing waits for the next
scan. -/
theorem path_change_dials_sighting {c : Config} {p : Policy} {now s a : Nat}
    (h : Inv c p now) (alive : p.alive = true) (dark : p.silentSince = some s)
    (past : s ≤ now) (sight : p.pending = some a) :
    Act.dial a true ∈ (p.apply c .pathChanged now).2 := by
  have idle := h.one alive
  have budget : p.establishBy = none := by
    cases e : p.establishBy with
    | none => rfl
    | some _ => simp [h.budget (by simp [e])] at alive
  have step : p.apply c .pathChanged now = Policy.thenTick c
      (Policy.beginScanning c { p with waived := true, graceUntil := none }) now := by
    simp [Policy.apply, alive, dark]
  rw [step]
  obtain ⟨⟨a1, a2, a3, a4, _, _, a7, _⟩, b, d, e⟩ :=
    beginScanning_kept c { p with waived := true, graceUntil := none }
  generalize Policy.beginScanning c { p with waived := true, graceUntil := none } = B at *
  simp only at a1 a2 a3 a4 a7 b e
  have g : B.1.tickGrace c now = (B.1, []) := by simp [Policy.tickGrace, b]
  have q : B.1.tickSilence c now = (B.1, []) := by simp [Policy.tickSilence, a3, dark, d]
  have t : B.1.redialAt c = some s := by simp [Policy.redialAt, a1, alive, a7, sight, a3, dark, e]
  have r : Act.dial a true ∈ (B.1.tickRedial c now).2 := by
    simp [Policy.tickRedial, t, a7, sight, past, a2, idle, Policy.dial]
  simp only [Policy.thenTick, Policy.tick, Policy.outOfTime, a4, budget, g, q]
  simp [r]

end Lyte.Roam
