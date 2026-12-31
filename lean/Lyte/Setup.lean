/-!
# Session setup

The model of the handshake around Noise: the host's `HandshakeGate`,
`HandshakeAcceptor`, and the unconfirmed half of `Session`, and the client's
`ClientHandshakeInitiator`. Times are nanoseconds.

A dial is one run of the initiator, known by its fresh ephemeral key, and a session is
one answer, known by the host's. The cryptography is assumed: only the client that made
a dial can read an answer to it, only that client and the host hold the session's keys,
and only the host can make a cookie that verifies.

The network may lose, delay, repeat, and reorder everything, and anyone may resend a
first message from any address.
-/

namespace Lyte.Setup

/-! ## Bounded memories -/

/-- `BoundedFifoMap`, oldest key first. -/
abbrev Fifo (α β : Type) := List (α × β)

section Fifo
variable {α β : Type} [BEq α] [LawfulBEq α]

def Fifo.get (m : Fifo α β) (k : α) : Option β := (m.find? (·.1 == k)).map (·.2)

def Fifo.has (m : Fifo α β) (k : α) : Bool := m.any (·.1 == k)

/-- A known key keeps its age; a new one past `capacity` pushes out the oldest. -/
def Fifo.set (capacity : Nat) (m : Fifo α β) (k : α) (v : β) : Fifo α β :=
  if m.has k then m.map fun e => if e.1 == k then (k, v) else e
  else (m ++ [(k, v)]).drop (m.length + 1 - capacity)

/-- `k` is there with at most `n` younger keys. -/
def Fifo.Recent (m : Fifo α β) (k : α) (n : Nat) : Prop :=
  ∃ old e young, m = old ++ e :: young ∧ e.1 = k ∧ young.length ≤ n

theorem Fifo.Recent.has {m : Fifo α β} {k : α} {n : Nat} (h : m.Recent k n) :
    m.has k = true := by
  obtain ⟨old, e, young, rfl, rfl, -⟩ := h
  simp [Fifo.has]

omit [LawfulBEq α] in
theorem Fifo.set_recent {capacity : Nat} {m : Fifo α β} {k : α} {v : β}
    (new : m.has k = false) (room : 0 < capacity) : (m.set capacity k v).Recent k 0 := by
  unfold Fifo.set
  rw [new]
  simp only [Bool.false_eq_true, ite_false]
  rw [List.drop_append_of_le_length (by omega)]
  exact ⟨_, (k, v), [], rfl, rfl, Nat.le_refl _⟩

theorem Fifo.Recent.set {capacity : Nat} {m : Fifo α β} {k j : α} {v : β} {n : Nat}
    (h : m.Recent k n) (room : n + 1 < capacity) : (m.set capacity j v).Recent k (n + 1) := by
  obtain ⟨old, e, young, rfl, rfl, few⟩ := h
  unfold Fifo.set
  split
  · refine ⟨old.map _, _, young.map _, by rw [List.map_append, List.map_cons], ?_, by simpa using by omega⟩
    split
    · rename_i same; exact (eq_of_beq same).symm
    · rfl
  · have : (old ++ e :: young).length + 1 - capacity ≤ old.length := by
      simp only [List.length_append, List.length_cons]; omega
    refine ⟨old.drop ((old ++ e :: young).length + 1 - capacity), e, young ++ [(j, v)], ?_, rfl, ?_⟩
    · rw [List.append_assoc, List.drop_append_of_le_length this]; rfl
    · simp only [List.length_append, List.length_cons, List.length_nil]; omega

end Fifo

/-- `AnsweredHandshakeMemory`'s capacity, and the gate's two. -/
def answeredCapacity : Nat := 1024
def gateCapacity : Nat := 256

/-! ## The gate -/

/-- `TokenBucket`: credit in nanoseconds. -/
structure Bucket where
  cost : Nat
  cap : Nat
  credit : Nat
  last : Option Nat := none
  deriving Repr, Inhabited

def Bucket.make (rate burst : Nat) : Bucket :=
  let cost := 1000000000 / max rate 1
  { cost, cap := burst * cost, credit := burst * cost }

def Bucket.refill (b : Bucket) (now : Nat) : Bucket :=
  { b with
    credit := match b.last with
      | some l => if l < now then min b.cap (b.credit + (now - l)) else b.credit
      | none => b.credit
    last := some now }

def Bucket.ready (b : Bucket) : Bool := b.cost ≤ b.credit

def Bucket.spend (b : Bucket) : Bucket := { b with credit := b.credit - b.cost }

/-- After waiting one admission's worth, one admission is there, whatever came before. -/
theorem waiting_earns_admission {b : Bucket} {l now : Nat} (hl : b.last = some l)
    (deep : b.cost ≤ b.cap) (waited : l + b.cost ≤ now) (some_cost : 0 < b.cost) :
    (b.refill now).ready = true := by
  have : l < now := by omega
  simp only [Bucket.ready, Bucket.refill, hl, this, ite_true, decide_eq_true_eq]
  omega

structure Tuple where
  address : Nat
  port : Nat
  deriving DecidableEq, Repr, Inhabited

/-- A first message. One that is not genuine (junk, or altered on the way) carries some
dial's ephemeral and fails to authenticate. -/
structure First where
  dial : Nat
  genuine : Bool := true
  deriving DecidableEq, Repr, Inhabited

/-- `RetryCookie`, by what its proof covers. -/
structure Cookie where
  mintedAt : Nat
  tuple : Tuple
  first : First
  /-- Whether this host made it. -/
  proof : Bool := true
  deriving DecidableEq, Repr, Inhabited

def cookieLifetime : Nat := 30000000000

/-- `RetryCookie.verify`. -/
def Cookie.verifies (c : Cookie) (now : Nat) (tuple : Tuple) (first : First) : Bool :=
  c.proof && c.tuple == tuple && c.first == first && decide (c.mintedAt ≤ now) &&
    decide (now ≤ c.mintedAt + cookieLifetime)

/-- `HandshakeGate.Config`, as its initializer leaves it. -/
structure GateConfig where
  rate : Nat := 10
  burst : Nat := 10
  secret : Bool := true
  enter : Nat := 20
  leave : Nat := 5
  window : Nat := 1000000000
  cookieRate : Nat := 50
  cookieBurst : Nat := 50
  addressRate : Nat := 2
  deriving Repr, Inhabited

/-- `HandshakeGate`. -/
structure Gate where
  config : GateConfig
  bucket : Bucket
  cookieBucket : Bucket
  arrivals : List Nat := []
  cookieMode : Bool := false
  admitted : Fifo Cookie Unit := []
  shares : Fifo Nat Bucket := []
  deriving Repr, Inhabited

def Gate.fresh (config : GateConfig) : Gate :=
  { config
    bucket := .make config.rate config.burst
    cookieBucket := .make config.cookieRate config.cookieBurst }

inductive Admission where
  | admit
  | challenge (c : Cookie)
  | throttled
  | invalid
  deriving DecidableEq, Repr, Inhabited

/-- `noteArrival` and `updateCookieMode`. -/
def Gate.note (g : Gate) (now : Nat) : Gate :=
  let recent := (g.arrivals ++ [now]).dropWhile fun t => decide (t + g.config.window < now)
  let arrivals := recent.drop (recent.length - max (g.config.enter * 2) 1024)
  let mode :=
    if !g.config.secret then g.cookieMode
    else if !g.cookieMode && decide (g.config.enter ≤ arrivals.length) then true
    else if g.cookieMode && decide (arrivals.length ≤ g.config.leave) then false
    else g.cookieMode
  { g with
    bucket := g.bucket.refill now
    cookieBucket := g.cookieBucket.refill now
    arrivals, cookieMode := mode }

def Gate.share (g : Gate) (address now : Nat) : Bucket :=
  ((g.shares.get address).getD
    (.make g.config.addressRate g.config.addressRate)).refill now

/-- `admitMessage1` for a presented cookie. -/
def Gate.judgeCookie (g : Gate) (now : Nat) (tuple : Tuple) (first : First) (c : Cookie) :
    Gate × Admission :=
  if g.config.secret && c.verifies now tuple first then
    let share := g.share tuple.address now
    if !g.admitted.has c && share.ready && g.cookieBucket.ready then
      ({ g with
          cookieBucket := g.cookieBucket.spend
          shares := g.shares.set gateCapacity tuple.address share.spend
          admitted := g.admitted.set gateCapacity c () }, .admit)
    else
      ({ g with shares := g.shares.set gateCapacity tuple.address share }, .throttled)
  else (g, .invalid)

/-- `admitMessage1` without one. A challenge changes no state. -/
def Gate.judgeBare (g : Gate) (now : Nat) (tuple : Tuple) (first : First) :
    Gate × Admission :=
  if !g.cookieMode && g.bucket.ready then ({ g with bucket := g.bucket.spend }, .admit)
  else if g.config.secret then (g, .challenge { mintedAt := now, tuple, first })
  else (g, .throttled)

/-- `admitMessage1`. -/
def Gate.judge (g : Gate) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) : Gate × Admission :=
  match presented with
  | some c => (g.note now).judgeCookie now tuple first c
  | none => (g.note now).judgeBare now tuple first

/-- One first message reaching the gate. -/
structure Arrival where
  now : Nat
  tuple : Tuple
  first : First
  presented : Option Cookie

/-- Runs the gate over arrivals, counting the bare and the cookied admissions. -/
def Gate.run : Gate → List Arrival → Nat × Nat
  | _, [] => (0, 0)
  | g, a :: rest =>
    let (g', verdict) := g.judge a.now a.tuple a.first a.presented
    let (bare, cookied) := Gate.run g' rest
    if verdict = .admit then
      if a.presented.isSome then (bare, cookied + 1) else (bare + 1, cookied)
    else (bare, cookied)

theorem Bucket.refill_le {b : Bucket} {l now : Nat} (hl : b.last = some l) :
    (b.refill now).credit ≤ b.credit + (now - l) := by
  simp only [Bucket.refill, hl]
  split <;> omega

/-- Judging one arrival either leaves a bucket as refilled, or spends one admission
from the one it charges. -/
theorem judge_buckets (g : Gate) (a : Arrival) :
    let r := g.judge a.now a.tuple a.first a.presented
    let bare := g.bucket.refill a.now
    let cookied := g.cookieBucket.refill a.now
    (r.2 ≠ .admit ∧ r.1.bucket = bare ∧ r.1.cookieBucket = cookied) ∨
    (r.2 = .admit ∧ a.presented.isSome = false ∧ bare.ready = true ∧
      r.1.bucket = bare.spend ∧ r.1.cookieBucket = cookied) ∨
    (r.2 = .admit ∧ a.presented.isSome = true ∧ cookied.ready = true ∧
      r.1.bucket = bare ∧ r.1.cookieBucket = cookied.spend) := by
  cases h : a.presented with
  | none =>
    simp only [Gate.judge, Gate.judgeBare]
    split
    · rename_i ok
      simp only [Bool.and_eq_true] at ok
      exact .inr (.inl ⟨rfl, rfl, ok.2, rfl, rfl⟩)
    · split <;> exact .inl ⟨by simp, rfl, rfl⟩
  | some c =>
    simp only [Gate.judge, Gate.judgeCookie]
    split
    · split
      · rename_i ok
        simp only [Bool.and_eq_true] at ok
        exact .inr (.inr ⟨rfl, rfl, ok.2, rfl, rfl⟩)
      · exact .inl ⟨by simp, rfl, rfl⟩
    · exact .inl ⟨by simp, rfl, rfl⟩

theorem run_bounded (arrivals : List Arrival) (g : Gate) (seen until_ : Nat)
    (hb : g.bucket.last = some seen) (hc : g.cookieBucket.last = some seen)
    (ordered : arrivals.Pairwise fun x y => x.now ≤ y.now)
    (after : ∀ a ∈ arrivals, seen ≤ a.now ∧ a.now ≤ until_) :
    (g.run arrivals).1 * g.bucket.cost ≤ g.bucket.credit + (until_ - seen) ∧
      (g.run arrivals).2 * g.cookieBucket.cost ≤ g.cookieBucket.credit + (until_ - seen) := by
  induction arrivals generalizing g seen with
  | nil => simp [Gate.run]
  | cons a rest ih =>
    obtain ⟨first, later⟩ := List.pairwise_cons.1 ordered
    have here := after a (by simp)
    have more := Bucket.refill_le (now := a.now) hb
    have more' := Bucket.refill_le (now := a.now) hc
    have key := judge_buckets g a
    simp only [Gate.run]
    generalize g.judge a.now a.tuple a.first a.presented = r at key ⊢
    have go : r.1.bucket.last = some a.now → r.1.cookieBucket.last = some a.now → _ :=
      fun h h' => ih r.1 a.now h h' later
        fun x m => ⟨first x m, (after x (by simp [m])).2⟩
    rcases key with ⟨v, b, c⟩ | ⟨v, p, ready, b, c⟩ | ⟨v, p, ready, b, c⟩
    · have := go (by rw [b]; rfl) (by rw [c]; rfl)
      rw [b, c] at this
      simp only [v, ite_false]
      simp only [show (g.bucket.refill a.now).cost = g.bucket.cost from rfl,
        show (g.cookieBucket.refill a.now).cost = g.cookieBucket.cost from rfl] at this
      omega
    · have := go (by rw [b]; rfl) (by rw [c]; rfl)
      rw [b, c] at this
      simp only [Bucket.ready, decide_eq_true_eq] at ready
      simp only [v, p, ite_true, Bool.false_eq_true, ite_false, Nat.add_mul, Nat.one_mul]
      simp only [Bucket.spend, show (g.bucket.refill a.now).cost = g.bucket.cost from rfl,
        show (g.cookieBucket.refill a.now).cost = g.cookieBucket.cost from rfl] at this ready
      omega
    · have := go (by rw [b]; rfl) (by rw [c]; rfl)
      rw [b, c] at this
      simp only [Bucket.ready, decide_eq_true_eq] at ready
      simp only [v, p, ite_true, Nat.add_mul, Nat.one_mul]
      simp only [Bucket.spend, show (g.bucket.refill a.now).cost = g.bucket.cost from rfl,
        show (g.cookieBucket.refill a.now).cost = g.cookieBucket.cost from rfl] at this ready
      omega

/-- However many first messages arrive, with or without cookies, and whatever the full
memories have forgotten, the key exchanges they buy stay within the burst plus the rate. -/
theorem work_is_bounded (config : GateConfig) (first : Arrival) (rest : List Arrival)
    (until_ : Nat)
    (ordered : (first :: rest).Pairwise fun x y => x.now ≤ y.now)
    (before : ∀ a ∈ first :: rest, a.now ≤ until_) :
    let g := Gate.fresh config
    let n := g.run (first :: rest)
    n.1 * g.bucket.cost ≤ config.burst * g.bucket.cost + (until_ - first.now) ∧
      n.2 * g.cookieBucket.cost ≤
        config.cookieBurst * g.cookieBucket.cost + (until_ - first.now) := by
  -- Starting the clocks at the first arrival changes nothing: both buckets are full.
  let g := Gate.fresh config
  let started : Gate := { g with
    bucket := { g.bucket with last := some first.now }
    cookieBucket := { g.cookieBucket with last := some first.now } }
  have same : g.note first.now = started.note first.now := by
    simp [g, started, Gate.note, Bucket.refill, Gate.fresh, Bucket.make]
  have run : g.run (first :: rest) = started.run (first :: rest) := by
    simp only [Gate.run, Gate.judge, same]
    rfl
  have := run_bounded (first :: rest) started first.now until_ rfl rfl ordered
    (fun a m => ⟨by
      rcases List.mem_cons.1 m with rfl | m
      · exact Nat.le_refl _
      · exact (List.pairwise_cons.1 ordered).1 a m, before a m⟩)
  rw [← run] at this
  exact this

/-- The gate after `arrivals`. -/
def Gate.after (g : Gate) (arrivals : List Arrival) : Gate :=
  arrivals.foldl (fun g a => (g.judge a.now a.tuple a.first a.presented).1) g

/-- What one arrival does to the memory of spent cookies. -/
theorem judge_admitted (g : Gate) (a : Arrival) :
    let r := g.judge a.now a.tuple a.first a.presented
    (∃ c, a.presented = some c ∧ r.2 = .admit ∧ g.admitted.has c = false ∧
      r.1.admitted = g.admitted.set gateCapacity c ()) ∨
    ((r.2 ≠ .admit ∨ a.presented = none) ∧ r.1.admitted = g.admitted) := by
  cases h : a.presented with
  | none =>
    refine .inr ⟨.inr rfl, ?_⟩
    simp only [Gate.judge, Gate.judgeBare]
    split
    · rfl
    · split <;> rfl
  | some c =>
    simp only [Gate.judge, Gate.judgeCookie]
    split
    · split
      · rename_i ok
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at ok
        exact .inl ⟨c, rfl, rfl, ok.1.1, rfl⟩
      · exact .inr ⟨.inl (by simp), rfl⟩
    · exact .inr ⟨.inl (by simp), rfl⟩

/-- A cookie buys one key exchange: it is refused from then on, until 256 others have
been admitted. -/
theorem spent_cookie_refused {g : Gate} {now : Nat} {tuple : Tuple} {first : First}
    {c : Cookie} (spent : (g.judge now tuple first (some c)).2 = .admit)
    (arrivals : List Arrival)
    (few : ((g.judge now tuple first (some c)).1.run arrivals).2 < gateCapacity)
    (now' : Nat) (tuple' : Tuple) (first' : First) :
    (((g.judge now tuple first (some c)).1.after arrivals).judge now' tuple' first'
      (some c)).2 ≠ .admit := by
  have fresh : (g.judge now tuple first (some c)).1.admitted.Recent c 0 := by
    rcases judge_admitted g ⟨now, tuple, first, some c⟩ with ⟨d, e, _, new, set⟩ | ⟨no, _⟩
    · cases e
      simp only at set
      rw [set]
      exact Fifo.set_recent new (by decide)
    · simp [spent] at no
  generalize (g.judge now tuple first (some c)).1 = h at few fresh ⊢
  suffices ∀ (n : Nat) (h : Gate), h.admitted.Recent c n →
      n + (h.run arrivals).2 < gateCapacity → (h.after arrivals).admitted.has c = true by
    have has := this 0 h fresh (by omega)
    rcases judge_admitted (h.after arrivals) ⟨now', tuple', first', some c⟩ with
      ⟨d, e, _, new, _⟩ | ⟨no, _⟩
    · cases e; rw [has] at new; simp at new
    · simpa using no
  clear few fresh h
  induction arrivals with
  | nil => exact fun n h r _ => r.has
  | cons a rest ih =>
    intro n h r few
    simp only [Gate.run] at few
    show (Gate.after (h.judge a.now a.tuple a.first a.presented).1 rest).admitted.has c = true
    rcases judge_admitted h a with ⟨d, e, v, _, set⟩ | ⟨_, same⟩
    · rw [e] at v few set ⊢
      simp only [v, ite_true, Option.isSome_some] at few
      refine ih (n + 1) _ ?_ (by omega)
      rw [set]
      exact r.set (by omega)
    · refine ih n _ (by rw [same]; exact r) ?_
      split at few
      · split at few <;> simp only at few <;> omega
      · exact few

theorem Bucket.refill_ready {b : Bucket} {now : Nat} (ready : b.ready = true)
    (deep : b.cost ≤ b.cap) : (b.refill now).ready = true := by
  have := of_decide_eq_true ready
  refine decide_eq_true ?_
  simp only [Bucket.refill]
  split
  · split <;> omega
  · exact this

/-- `b` has been left alone long enough to admit one. -/
def Bucket.Rested (b : Bucket) (now : Nat) : Prop :=
  0 < b.cost ∧ b.cost ≤ b.cap ∧ ∃ l, b.last = some l ∧ l + b.cost ≤ now

/-- However an earlier flood left the gate, once the cookie budget and the client's own
share have rested for one admission each, a new dial is admitted: at once, or with the
cookie it is sent, whenever in the next 30 seconds that comes back. -/
theorem rested_gate_admits {g : Gate} {now : Nat} {tuple : Tuple} {first : First}
    (secret : g.config.secret = true) (rate : 1 ≤ g.config.addressRate)
    (budget : g.cookieBucket.Rested now)
    (share : ∀ b, g.shares.get tuple.address = some b → b.Rested now)
    (new : g.admitted.has { mintedAt := now, tuple, first } = false) :
    (g.judge now tuple first none).2 = .admit ∨
    ∃ c, (g.judge now tuple first none).2 = .challenge c ∧
      ∀ now', now ≤ now' → now' ≤ now + cookieLifetime →
        ((g.judge now tuple first none).1.judge now' tuple first (some c)).2 = .admit := by
  simp only [Gate.judge, Gate.judgeBare]
  split
  · exact .inl rfl
  · have s : (g.note now).config.secret = true := secret
    simp only [s, ite_true]
    refine .inr ⟨_, rfl, fun now' after soon => ?_⟩
    obtain ⟨pos, deep, l, last, waited⟩ := budget
    have ready : ((g.cookieBucket.refill now).refill now').ready = true :=
      Bucket.refill_ready (waiting_earns_admission last deep waited pos) deep
    have mine : (((g.note now).note now').share tuple.address now').ready = true := by
      show (((g.shares.get tuple.address).getD _).refill now').ready = true
      cases h : g.shares.get tuple.address with
      | some b =>
        obtain ⟨pos, deep, l, last, waited⟩ := share b h
        exact waiting_earns_admission last deep (Nat.le_trans waited after) pos
      | none =>
        have : 1000000000 / max g.config.addressRate 1 ≤
            g.config.addressRate * (1000000000 / max g.config.addressRate 1) :=
          Nat.le_mul_of_pos_left _ rate
        exact Bucket.refill_ready (decide_eq_true this) this
    have good : ({ mintedAt := now, tuple, first } : Cookie).verifies now' tuple first = true := by
      simp [Cookie.verifies, after, soon]
    have s' : ((g.note now).note now').config.secret = true := secret
    have new' : ((g.note now).note now').admitted.has { mintedAt := now, tuple, first } = false :=
      new
    have ready' : ((g.note now).note now').cookieBucket.ready = true := ready
    simp [Gate.judgeCookie, good, s', new', mine, ready']

/-! ## The host -/

/-- `HandshakeAcceptor`. Memory of answered dials is by ephemeral alone. -/
structure Acceptor where
  gate : Gate
  answered : Fifo Nat Unit := []
  deriving Repr, Inhabited

inductive Verdict where
  | authenticated
  /-- `answeredBefore`. -/
  | known
  | challenge (c : Cookie)
  | throttled
  | invalid
  /-- `handshakeFailed`. -/
  | failed
  deriving DecidableEq, Repr, Inhabited

def Acceptor.accept (a : Acceptor) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) : Acceptor × Verdict :=
  if a.answered.has first.dial then (a, .known)
  else
    let (gate, admission) := a.gate.judge now tuple first presented
    match admission with
    | .admit =>
      if first.genuine then
        ({ gate, answered := a.answered.set answeredCapacity first.dial () }, .authenticated)
      else ({ a with gate }, .failed)
    | .challenge c => ({ a with gate }, .challenge c)
    | .throttled => ({ a with gate }, .throttled)
    | .invalid => ({ a with gate }, .invalid)

/-- A `Session` from its answer on. -/
structure Answer where
  dial : Nat
  session : Nat
  tuple : Tuple
  madeAt : Nat
  /-- When message 2 last left. -/
  lastAt : Nat
  /-- `isPeerConfirmed`. -/
  confirmed : Bool := false
  deriving DecidableEq, Repr, Inhabited

/-- The listening shell: one acceptor, and at most one session. -/
structure Host where
  acceptor : Acceptor
  live : Option Answer := none
  /-- Sessions made so far. -/
  next : Nat := 0
  deriving Repr, Inhabited

def Host.fresh (config : GateConfig) : Host := { acceptor := { gate := .fresh config } }

inductive Reply where
  /-- Message 2, which only the dial's client can read. -/
  | message2 (dial session : Nat)
  /-- A repeat of the live dial from another address. -/
  | offPath
  /-- A confirmed session reads no first messages. -/
  | busy
  | refused (v : Verdict)
  deriving DecidableEq, Repr, Inhabited

/-- What the acceptor makes of a first message no session claimed. -/
def Host.admit (h : Host) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) : Host × Reply :=
  let (acceptor, verdict) := h.acceptor.accept now tuple first presented
  if verdict = .authenticated then
    ({ acceptor, next := h.next + 1,
       live := some { dial := first.dial, session := h.next, tuple, madeAt := now,
                      lastAt := now } },
      .message2 first.dial h.next)
  else ({ h with acceptor }, .refused verdict)

/-- A first message arrives: `receiveInitiationWhileUnconfirmed`, then the acceptor. -/
def Host.initiation (h : Host) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) : Host × Reply :=
  match h.live with
  | none => h.admit now tuple first presented
  | some a =>
    if a.confirmed then (h, .busy)
    else if first.genuine = true ∧ first.dial = a.dial then
      if tuple = a.tuple then
        ({ h with live := some { a with lastAt := now } }, .message2 a.dial a.session)
      else (h, .offPath)
    else h.admit now tuple first presented

/-- A datagram sealed under `session`'s keys arrives. True when it opens. -/
def Host.sealed (h : Host) (session : Nat) : Host × Bool :=
  match h.live with
  | some a =>
    if a.session = session then ({ h with live := some { a with confirmed := true } }, true)
    else (h, false)
  | none => (h, false)

/-- `unconfirmedAnswerLifetimeNS`, and the machine's liveness timeout. -/
def answerLifetime : Nat := 12000000000
def livenessTimeout : Nat := 30000000000

/-- The shell drops an unconfirmed answer that has gone unclaimed too long. -/
def Host.expire (h : Host) (now : Nat) : Host :=
  match h.live with
  | some a =>
    if !a.confirmed && (decide (a.lastAt + answerLifetime ≤ now) ||
        decide (a.madeAt + livenessTimeout ≤ now)) then { h with live := none }
    else h
  | none => h

/-- A session ends, for whatever reason, and the shell awaits the next client. -/
def Host.close (h : Host) : Host := { h with live := none }

/-! ## The client -/

/-- `ClientHandshakeInitiator`, after `begin`. -/
structure Dial where
  attempts : Nat
  interval : Nat
  sends : Nat := 1
  sentAt : Nat
  /-- `challengeAnsweredFor`. -/
  answeredFor : Option Nat := none
  replies : Nat := 0
  finished : Bool := false
  deriving Repr, Inhabited

inductive Tick where
  | wait
  | retransmit
  | exhausted
  deriving DecidableEq, Repr, Inhabited

def Dial.tick (d : Dial) (now : Nat) : Dial × Tick :=
  if d.finished || decide (now < d.sentAt + d.interval) then (d, .wait)
  else if d.sends < d.attempts then
    ({ d with sends := d.sends + 1, sentAt := now }, .retransmit)
  else (d, .exhausted)

/-- A well-formed challenge arrives. True when it is answered. -/
def Dial.challenge (d : Dial) : Dial × Bool :=
  if d.finished || d.answeredFor == some d.sends then (d, false)
  else ({ d with answeredFor := some d.sends, replies := d.replies + 1 }, true)

inductive Reading where
  | ignored
  | rejected
  | established
  deriving DecidableEq, Repr, Inhabited

/-- Message 2 arrives; `mine` when it answers this dial. -/
def Dial.message2 (d : Dial) (mine : Bool) : Dial × Reading :=
  if d.finished then (d, .ignored)
  else if mine then ({ d with finished := true }, .established)
  else (d, .rejected)

inductive Heard where
  | tick (now : Nat)
  | challenge
  | message2 (mine : Bool)

def Dial.hear (d : Dial) : Heard → Dial
  | .tick now => (d.tick now).1
  | .challenge => d.challenge.1
  | .message2 mine => (d.message2 mine).1

/-- However many challenges anyone sends it, a dial sends at most its attempts, and at
most one cookie for each. -/
theorem quiet_client (attempts interval start : Nat) (some_attempt : 1 ≤ attempts)
    (l : List Heard) :
    let d := l.foldl Dial.hear { attempts, interval, sentAt := start }
    d.replies ≤ d.sends ∧ d.sends ≤ attempts := by
  suffices ∀ d : Dial, d.attempts = attempts → d.sends ≤ attempts → d.replies ≤ d.sends →
      (d.answeredFor ≠ some d.sends → d.replies + 1 ≤ d.sends) →
      let e := l.foldl Dial.hear d
      e.replies ≤ e.sends ∧ e.sends ≤ attempts from
    this _ rfl some_attempt (Nat.zero_le _) fun _ => Nat.le_refl _
  induction l with
  | nil => exact fun d _ hs hr _ => ⟨hr, hs⟩
  | cons x l ih =>
    intro d ha hs hr unspent
    refine ih (d.hear x) ?_ ?_ ?_ ?_ <;> cases x <;>
      simp only [Dial.hear, Dial.tick, Dial.challenge, Dial.message2] <;>
      (repeat' split) <;> simp_all <;> omega

/-! ## Everything together -/

/-- The host, every answer ever sent (dial, session), and which session each dial's
client believes it is in. -/
structure Net where
  host : Host
  answers : List (Nat × Nat) := []
  joined : Nat → Option Nat := fun _ => none

def Reply.answers : Reply → List (Nat × Nat)
  | .message2 d s => [(d, s)]
  | _ => []

/-- What can happen next. First messages arrive from anyone, at any time, any number of
times, altered or not; answers and sealed datagrams arrive in any order or never. -/
inductive Step (n : Net) : Net → Prop
  | initiation (now : Nat) (tuple : Tuple) (first : First) (presented : Option Cookie) :
    Step n { n with
      host := (n.host.initiation now tuple first presented).1
      answers := (n.host.initiation now tuple first presented).2.answers ++ n.answers }
  | join (d s : Nat) (sent : (d, s) ∈ n.answers) (waiting : n.joined d = none) :
    Step n { n with joined := fun x => if x = d then some s else n.joined x }
  | sealed (d s : Nat) (holds : n.joined d = some s) :
    Step n { n with host := (n.host.sealed s).1 }
  | expire (now : Nat) : Step n { n with host := n.host.expire now }
  | close : Step n { n with host := n.host.close }

inductive Leads (a : Net) : Net → Prop
  | refl : Leads a a
  | step {b c : Net} : Leads a b → Step b c → Leads a c

def Reachable (config : GateConfig) (n : Net) : Prop :=
  Leads { host := .fresh config } n

structure Sound (n : Net) : Prop where
  live : ∀ a, n.host.live = some a → (a.dial, a.session) ∈ n.answers ∧
    (a.confirmed = true → n.joined a.dial = some a.session)
  numbered : ∀ p ∈ n.answers, p.2 < n.host.next
  one_dial : ∀ p ∈ n.answers, ∀ q ∈ n.answers, p.2 = q.2 → p.1 = q.1
  joined : ∀ d s, n.joined d = some s → (d, s) ∈ n.answers
  few : n.host.acceptor.answered.length ≤ n.host.next
  remembered : n.host.next ≤ answeredCapacity →
    (∀ p ∈ n.answers, n.host.acceptor.answered.has p.1 = true) ∧
    ∀ p ∈ n.answers, ∀ q ∈ n.answers, p.1 = q.1 → p.2 = q.2

/-- The acceptor's answer: refused, or a dial it did not remember. -/
theorem accept_cases (a : Acceptor) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) :
    let r := a.accept now tuple first presented
    (r.2 ≠ .authenticated ∧ r.1.answered = a.answered) ∨
    (r.2 = .authenticated ∧ a.answered.has first.dial = false ∧ first.genuine = true ∧
      r.1.answered = a.answered.set answeredCapacity first.dial ()) := by
  simp only [Acceptor.accept]
  split
  · exact .inl ⟨by simp, rfl⟩
  · rename_i new
    split
    · split
      · rename_i g
        exact .inr ⟨rfl, by simpa using new, g, rfl⟩
      · exact .inl ⟨by simp, rfl⟩
    all_goals exact .inl ⟨by simp, rfl⟩

/-- What a first message can do to the host. -/
theorem initiation_cases (h : Host) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) :
    let r := h.initiation now tuple first presented
    -- nothing but the gate's books
    (r.2.answers = [] ∧ r.1.live = h.live ∧ r.1.next = h.next ∧
      r.1.acceptor.answered = h.acceptor.answered) ∨
    -- the same answer again
    (∃ a, h.live = some a ∧ a.confirmed = false ∧ r.2 = .message2 a.dial a.session ∧
      r.1 = { h with live := some { a with lastAt := now } }) ∨
    -- a new session
    ((∀ a, h.live = some a → a.confirmed = false) ∧
      h.acceptor.answered.has first.dial = false ∧
      r.2 = .message2 first.dial h.next ∧ r.1.next = h.next + 1 ∧
      r.1.live = some { dial := first.dial, session := h.next, tuple, madeAt := now, lastAt := now } ∧
      r.1.acceptor.answered = h.acceptor.answered.set answeredCapacity first.dial ()) := by
  have admitted : (∀ a, h.live = some a → a.confirmed = false) →
      let r := h.admit now tuple first presented
      (r.2.answers = [] ∧ r.1.live = h.live ∧ r.1.next = h.next ∧
        r.1.acceptor.answered = h.acceptor.answered) ∨
      ((∀ a, h.live = some a → a.confirmed = false) ∧
        h.acceptor.answered.has first.dial = false ∧
        r.2 = .message2 first.dial h.next ∧ r.1.next = h.next + 1 ∧
        r.1.live = some { dial := first.dial, session := h.next, tuple, madeAt := now, lastAt := now } ∧
        r.1.acceptor.answered = h.acceptor.answered.set answeredCapacity first.dial ()) := by
    intro free
    have := accept_cases h.acceptor now tuple first presented
    simp only [Host.admit]
    generalize h.acceptor.accept now tuple first presented = r at this ⊢
    rcases this with ⟨v, same⟩ | ⟨v, new, -, set⟩
    · simp only [v, ite_false]
      exact .inl ⟨rfl, trivial, trivial, same⟩
    · simp only [v, ite_true]
      exact .inr ⟨free, new, trivial, trivial, trivial, set⟩
  simp only [Host.initiation]
  split
  · rename_i none
    rcases admitted (fun a e => by rw [none] at e; simp at e) with h | h
    · exact .inl h
    · exact .inr (.inr h)
  · rename_i a live
    split
    · exact .inl ⟨rfl, rfl, rfl, rfl⟩
    · rename_i free
      have free : a.confirmed = false := by simpa using free
      split
      · split
        · exact .inr (.inl ⟨a, live, free, rfl, rfl⟩)
        · exact .inl ⟨rfl, rfl, rfl, rfl⟩
      · rcases admitted (fun b e => by rw [live] at e; cases e; exact free) with h | h
        · exact .inl h
        · exact .inr (.inr h)

theorem step_sound {n n' : Net} (h : Sound n) (st : Step n n') : Sound n' := by
  cases st with
  | initiation now tuple first presented =>
    have key := initiation_cases n.host now tuple first presented
    generalize n.host.initiation now tuple first presented = r at key ⊢
    rcases key with ⟨e, l, x, m⟩ | ⟨a, live, free, e, r1⟩ | ⟨free, new, e, x, l, m⟩
    · constructor <;> simp only [e, l, x, m, List.nil_append]
      · exact h.live
      · exact h.numbered
      · exact h.one_dial
      · exact h.joined
      · exact h.few
      · exact h.remembered
    · have mem := (h.live a live).1
      have sub : ∀ p ∈ [(a.dial, a.session)] ++ n.answers, p ∈ n.answers := by
        intro p m
        rcases List.mem_append.1 m with m | m
        · rw [List.mem_singleton.1 m]; exact mem
        · exact m
      constructor <;> simp only [e, r1, Reply.answers]
      · intro b eq
        cases eq
        exact ⟨by simp, fun c => by simp [free] at c⟩
      · exact fun p m => h.numbered p (sub p m)
      · exact fun p m q m' => h.one_dial p (sub p m) q (sub q m')
      · exact fun d s j => List.mem_append_right _ (h.joined d s j)
      · exact h.few
      · exact fun le => ⟨fun p m => (h.remembered le).1 p (sub p m),
          fun p m q m' => (h.remembered le).2 p (sub p m) q (sub q m')⟩
    · have old : ∀ p ∈ n.answers, p.2 ≠ n.host.next := fun p m e =>
        absurd (h.numbered p m) (by omega)
      constructor <;> simp only [e, x, l, m, Reply.answers, List.singleton_append]
      · intro b eq
        cases eq
        exact ⟨by simp, fun c => by simp at c⟩
      · intro p m
        rcases List.mem_cons.1 m with rfl | m
        · exact Nat.lt_succ_self _
        · exact Nat.lt_succ_of_lt (h.numbered p m)
      · intro p m q m' same
        rcases List.mem_cons.1 m with rfl | m <;> rcases List.mem_cons.1 m' with rfl | m'
        · rfl
        · exact absurd same.symm (old q m')
        · exact absurd same (old p m)
        · exact h.one_dial p m q m' same
      · exact fun d s j => List.mem_cons_of_mem _ (h.joined d s j)
      · have := h.few
        unfold Fifo.set
        rw [new]
        simp only [Bool.false_eq_true, ite_false, List.length_drop, List.length_append,
          List.length_cons, List.length_nil]
        omega
      · intro le
        have few := h.few
        obtain ⟨has, one⟩ := h.remembered (by omega)
        have all : n.host.acceptor.answered.set answeredCapacity first.dial () =
            n.host.acceptor.answered ++ [(first.dial, ())] := by
          unfold Fifo.set
          rw [new]
          simp only [Bool.false_eq_true, ite_false]
          rw [show n.host.acceptor.answered.length + 1 - answeredCapacity = 0 by omega]
          rfl
        have fresh : ∀ p ∈ n.answers, p.1 ≠ first.dial := fun p m e => by
          have := has p m
          rw [e, new] at this
          simp at this
        refine ⟨fun p m => ?_, fun p m q m' same => ?_⟩
        · rw [all]
          rcases List.mem_cons.1 m with rfl | m
          · simp [Fifo.has]
          · have := has p m
            simp only [Fifo.has, List.any_append, Bool.or_eq_true] at this ⊢
            exact .inl this
        · rcases List.mem_cons.1 m with rfl | m <;> rcases List.mem_cons.1 m' with rfl | m'
          · rfl
          · exact absurd same.symm (fresh q m')
          · exact absurd same (fresh p m)
          · exact one p m q m' same
  | join d s sent waiting =>
    constructor
    · intro a live
      obtain ⟨m, c⟩ := h.live a live
      refine ⟨m, fun conf => ?_⟩
      have := c conf
      have ne : a.dial ≠ d := fun e => by rw [e, waiting] at this; simp at this
      simpa [ne] using this
    · exact h.numbered
    · exact h.one_dial
    · intro x y j
      by_cases e : x = d
      · subst e
        simp only [ite_true, Option.some.injEq] at j
        exact j ▸ sent
      · simp only [e, ite_false] at j
        exact h.joined x y j
    · exact h.few
    · exact h.remembered
  | sealed d s holds =>
    simp only [Host.sealed]
    split
    · rename_i a live
      split
      · rename_i same
        obtain ⟨m, _⟩ := h.live a live
        have who : d = a.dial := h.one_dial _ (h.joined d s holds) _ m same.symm
        refine ⟨fun b eq => ?_, h.numbered, h.one_dial, h.joined, h.few, h.remembered⟩
        cases eq
        exact ⟨m, fun _ => by simp only; rw [← who, same]; exact holds⟩
      · exact h
    · exact h
  | expire now =>
    simp only [Host.expire]
    split
    · split
      · exact ⟨fun _ e => by simp at e, h.numbered, h.one_dial, h.joined, h.few, h.remembered⟩
      · exact h
    · exact h
  | close =>
    exact ⟨fun _ e => by simp [Host.close] at e, h.numbered, h.one_dial, h.joined, h.few,
      h.remembered⟩

theorem leads_sound {n n' : Net} (h : Sound n) (l : Leads n n') : Sound n' := by
  induction l with
  | refl => exact h
  | step _ st ih => exact step_sound ih st

theorem reachable_sound {config : GateConfig} {n : Net} (h : Reachable config n) : Sound n :=
  leads_sound (by constructor <;> simp [Host.fresh]) h

/-- The host commits only to a session its dial's own client has joined. So a replayed,
altered, or abandoned first message never gets a confirmed session. -/
theorem confirmed_is_joined {config : GateConfig} {n : Net} (h : Reachable config n)
    {a : Answer} (live : n.host.live = some a) (confirmed : a.confirmed = true) :
    n.joined a.dial = some a.session :=
  ((reachable_sound h).live a live).2 confirmed

/-- A client only ever joins a session the host made for that very dial, and no session
is ever joined by two dials. -/
theorem joined_is_real {config : GateConfig} {n : Net} (h : Reachable config n)
    {d s : Nat} (j : n.joined d = some s) :
    s < n.host.next ∧ ∀ d', n.joined d' = some s → d' = d := by
  have k := reachable_sound h
  exact ⟨k.numbered _ (k.joined d s j),
    fun d' j' => k.one_dial _ (k.joined d' s j') _ (k.joined d s j) rfl⟩

/-- While the host has answered at most 1,024 dials, each got one session, whichever
copy of its first message was answered. -/
theorem one_session_per_dial {config : GateConfig} {n : Net} (h : Reachable config n)
    (few : n.host.next ≤ answeredCapacity) {d s s' : Nat}
    (a : (d, s) ∈ n.answers) (a' : (d, s') ∈ n.answers) : s = s' :=
  ((reachable_sound h).remembered few).2 _ a _ a' rfl

/-- Nothing that looks like a first message, old or new, touches a confirmed session. -/
theorem confirmed_is_safe {h : Host} {a : Answer} (live : h.live = some a)
    (confirmed : a.confirmed = true) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) :
    h.initiation now tuple first presented = (h, .busy) := by
  simp [Host.initiation, live, confirmed]

/-- A repeat from the same address gets the same session's answer again, however many
come. -/
theorem repeat_same_answer {h : Host} {a : Answer} (live : h.live = some a)
    (waiting : a.confirmed = false) (now : Nat) (presented : Option Cookie) :
    h.initiation now a.tuple { dial := a.dial } presented =
      ({ h with live := some { a with lastAt := now } }, .message2 a.dial a.session) := by
  simp [Host.initiation, live, waiting]

/-- An altered or unauthentic first message never displaces an answer. -/
theorem only_genuine_displaces (h : Host) (now : Nat) (tuple : Tuple) (first : First)
    (presented : Option Cookie) (junk : first.genuine = false) :
    (h.initiation now tuple first presented).1.live = h.live := by
  have admit : (h.admit now tuple first presented).1.live = h.live := by
    have := accept_cases h.acceptor now tuple first presented
    simp only [Host.admit]
    generalize h.acceptor.accept now tuple first presented = r at this ⊢
    rcases this with ⟨v, -⟩ | ⟨-, -, g, -⟩
    · simp [v]
    · simp [junk] at g
  simp only [Host.initiation, junk, Bool.false_eq_true, false_and, ite_false]
  split
  · exact admit
  · split
    · rfl
    · exact admit

/-! ### When the network starts working -/

/-- With no confirmed session in the way, a dial the acceptor admits and one round trip
that gets through put both ends in the same session. -/
theorem fresh_dial_connects {h : Host} {d : Nat}
    (free : ∀ a, h.live = some a → a.confirmed = false ∧ a.dial ≠ d)
    {now : Nat} {tuple : Tuple} {presented : Option Cookie}
    (admitted : (h.acceptor.accept now tuple { dial := d } presented).2 = .authenticated) :
    let r := h.initiation now tuple { dial := d } presented
    r.2 = .message2 d h.next ∧
      ∃ a, (r.1.sealed h.next).1.live = some a ∧ a.dial = d ∧ a.session = h.next ∧
        a.confirmed = true := by
  have go : h.initiation now tuple { dial := d } presented =
      h.admit now tuple { dial := d } presented := by
    simp only [Host.initiation]
    split
    · rfl
    · rename_i a live
      have := free a live
      simp [this.1, this.2.symm]
  simp only [go, Host.admit, admitted, ite_true, Host.sealed]
  exact ⟨trivial, _, rfl, rfl, rfl, rfl⟩

/-- A client whose answer was lost needs one resend that gets through. -/
theorem resend_connects {h : Host} {a : Answer} (live : h.live = some a)
    (waiting : a.confirmed = false) (now : Nat) :
    let r := h.initiation now a.tuple { dial := a.dial } none
    r.2 = .message2 a.dial a.session ∧
      ∃ b, (r.1.sealed a.session).1.live = some b ∧ b.dial = a.dial ∧
        b.session = a.session ∧ b.confirmed = true := by
  rw [repeat_same_answer live waiting now none]
  exact ⟨rfl, { a with lastAt := now, confirmed := true }, by simp [Host.sealed]⟩

/-- An answer lives for 12 seconds past the dial's first send, or more. Every schedule a
client uses ends at least 2 seconds sooner, which leaves that long for the confirming datagram. -/
theorem answer_outlives_dial {h : Host} {a : Answer} (live : h.live = some a)
    {start now : Nat} (made : start ≤ a.madeAt) (sent : a.madeAt ≤ a.lastAt)
    (soon : now < start + answerLifetime) : h.expire now = h := by
  simp only [Host.expire, live]
  rw [ite_eq_right]
  unfold answerLifetime at soon
  intro late
  simp only [Bool.and_eq_true, Bool.or_eq_true] at late
  rcases late with ⟨-, late | late⟩ <;> have := of_decide_eq_true late <;>
    simp only [answerLifetime, livenessTimeout] at this <;> omega

/-! ### Where it can go wrong -/

theorem step_next {n n' : Net} (st : Step n n') : n.host.next ≤ n'.host.next := by
  cases st with
  | initiation now tuple first presented =>
    have key := initiation_cases n.host now tuple first presented
    generalize n.host.initiation now tuple first presented = r at key ⊢
    rcases key with ⟨-, -, x, -⟩ | ⟨_, _, _, _, r1⟩ | ⟨-, -, -, x, -, -⟩
    · simp [x]
    · simp [r1]
    · simp [x]
  | join => exact Nat.le_refl _
  | sealed d s _ =>
    simp only [Host.sealed]; split
    · split <;> exact Nat.le_refl _
    · exact Nat.le_refl _
  | expire now =>
    simp only [Host.expire]; split
    · split <;> exact Nat.le_refl _
    · exact Nat.le_refl _
  | close => exact Nat.le_refl _

/-- The host does not have session `s`. -/
def Gone (n : Net) (s : Nat) : Prop :=
  s < n.host.next ∧ ∀ a, n.host.live = some a → a.session ≠ s

/-- A session the host has replaced or dropped never comes back. -/
theorem gone_stays_gone {n n' : Net} {s : Nat} (g : Gone n s) (l : Leads n n') : Gone n' s := by
  induction l with
  | refl => exact g
  | step _ st ih =>
    refine ⟨Nat.lt_of_lt_of_le ih.1 (step_next st), ?_⟩
    rename_i m m' _
    cases st with
    | initiation now tuple first presented =>
      have key := initiation_cases m.host now tuple first presented
      generalize m.host.initiation now tuple first presented = r at key ⊢
      rcases key with ⟨-, l, -, -⟩ | ⟨a, live, _, _, r1⟩ | ⟨-, -, -, -, l, -⟩
      · simp only [l]; exact ih.2
      · simp only [r1]; intro b e; cases e; exact ih.2 a live
      · simp only [l]; intro b e; cases e; exact Nat.ne_of_gt ih.1
    | join => exact ih.2
    | sealed d x _ =>
      simp only [Host.sealed]
      split
      · rename_i a live
        split
        · intro b e; cases e; exact ih.2 a live
        · exact ih.2
      · exact ih.2
    | expire now =>
      simp only [Host.expire]
      split
      · split
        · exact fun _ e => by simp at e
        · exact ih.2
      · exact ih.2
    | close => exact fun _ e => by simp [Host.close] at e

/-- So a client in such a session is stranded: nothing it ever seals opens, and it must
notice the silence and dial again. -/
theorem stranded {n n' : Net} {s : Nat} (g : Gone n s) (l : Leads n n') :
    n'.host.sealed s = (n'.host, false) := by
  have := (gone_stays_gone g l).2
  simp only [Host.sealed]
  split
  · rename_i a live
    simp [this a live]
  · rfl

/-- And it happens. A client gives up on dial 0, whose first message is still under way,
and dials again. The host answers dial 1, then the old message arrives and replaces that
answer. The client joins session 0, which is already gone. -/
theorem delayed_dial_strands_the_next :
    ∃ n, Reachable {} n ∧ n.joined 1 = some 0 ∧ Gone n 0 := by
  obtain ⟨first, hf⟩ : ∃ r, r = (Host.fresh {}).initiation 0 ⟨1, 1⟩ ⟨1, true⟩ none := ⟨_, rfl⟩
  obtain ⟨second, hs⟩ : ∃ r, r = first.1.initiation 1000 ⟨1, 1⟩ ⟨0, true⟩ none := ⟨_, rfl⟩
  have replies : first.2 = .message2 1 0 := by rw [hf]; decide +kernel
  have next : second.1.next = 2 := by rw [hs, hf]; decide +kernel
  have live : second.1.live.map (·.session) = some 1 := by rw [hs, hf]; decide +kernel
  have one : Leads { host := .fresh {} } { host := first.1, answers := first.2.answers ++ [] } := by
    rw [hf]; exact Leads.refl.step (.initiation 0 _ _ _)
  have two : Leads { host := .fresh {} }
      { host := second.1, answers := second.2.answers ++ (first.2.answers ++ []) } := by
    rw [hs]; exact one.step (.initiation 1000 _ _ _)
  refine ⟨_, two.step (.join 1 0 (by simp [replies, Reply.answers]) rfl), rfl, ?_, ?_⟩
  · simp [next]
  · intro a here
    simp only at here
    simp only [here, Option.map_some, Option.some.injEq] at live
    omega

/-- A dial whose answer was displaced before its client read it cannot connect, however
well the network then works: the host remembers the dial and refuses every resend. The
client's next dial has a fresh key. -/
theorem displaced_dial_is_refused {h : Host} {d : Nat}
    (known : h.acceptor.answered.has d = true)
    (elsewhere : ∀ a, h.live = some a → a.dial ≠ d) (now : Nat) (tuple : Tuple)
    (presented : Option Cookie) :
    (h.initiation now tuple { dial := d } presented).1 = h ∧
      (h.initiation now tuple { dial := d } presented).2.answers = [] := by
  have admit : h.admit now tuple { dial := d } presented = (h, .refused .known) := by
    simp [Host.admit, Acceptor.accept, known]
  simp only [Host.initiation]
  split
  · simp [admit, Reply.answers]
  · rename_i a live
    split
    · exact ⟨rfl, rfl⟩
    · simp [(elsewhere a live).symm, admit, Reply.answers]

end Lyte.Setup
