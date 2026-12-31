/-!
# Putting frames back together

`VideoAssembler` in `Wire/Sources/LyteWire/Video/VideoAssembler.swift`: shards arrive in
any order, any number of times, or not at all, and whole frames leave in order.

Groups are a list in frame order; the Swift keeps a dictionary and takes its least key.
Loss presumption, which asks for repairs and never touches what is released, is left out,
and so is `repairShardAccepted`, a note about a shard that is used like any other. Frame
numbers are natural numbers: the Swift's 32 bits last over two years at 60 a second.
-/

namespace Lyte.Assembly

structure Geometry where
  /-- Data shards: any `k` of the `n` rebuild the frame. -/
  k : Nat
  n : Nat
  deriving Repr, DecidableEq, Inhabited

/-- The erasure code and the Annex-B check, over payloads `P` and frames `B`. -/
structure Code (P B : Type) where
  decode : Geometry → List (Nat × P) → Option B
  shaped : B → Bool

structure Config where
  /-- `holdbackFrameCount`. -/
  hold : Nat
  /-- `staleAfterMicroseconds`. -/
  stale : Nat
  /-- `maxTrackedGroups`. -/
  cap : Nat

structure Group (P B : Type) where
  number : Nat
  geo : Geometry
  first : Nat
  slots : List (Nat × P) := []
  whole : Option B := none
  corrupt : Bool := false

inductive Why
  | holdback
  | gaveUp
  | corrupt
  | stale
  | capacity
  deriving Repr, DecidableEq

inductive Out (B : Type)
  | frame (n : Nat) (b : B)
  | skipped (first last : Nat) (why : Why)
  | evicted (n : Nat) (why : Why)
  | late (n : Nat)
  | mismatched (n : Nat)
  | duplicate (n i : Nat)

structure State (P B : Type) where
  /-- One past `lastEmitted`. -/
  next : Option Nat := none
  groups : List (Group P B) := []

structure Shard (P : Type) where
  frame : Nat
  geo : Geometry
  index : Nat
  payload : P

variable {P B : Type}

/-- `fill` and `attemptDecode`. -/
def Group.fill (code : Code P B) (g : Group P B) (i : Nat) (p : P) : Group P B :=
  let g := { g with slots := (i, p) :: g.slots }
  if g.corrupt || g.slots.length < g.geo.k then g
  else match code.decode g.geo g.slots with
    | none => g
    | some b => if code.shaped b then { g with whole := some b } else { g with corrupt := true }

/-- `holdbackExpiry`. -/
def expiry (cfg : Config) (now : Nat) (gs : List (Group P B)) : Option Why :=
  let held := gs.filter (·.whole.isSome)
  if held.isEmpty then none
  else if cfg.hold ≤ held.length then some .holdback
  else if held.any (fun g => g.first + cfg.stale ≤ now) then some .gaveUp
  else none

/-- `drain`. -/
def drain (cfg : Config) (now : Nat) (next : Option Nat) :
    List (Group P B) → List (Out B) × State P B
  | [] => ([], { next })
  | g :: rest =>
    let want := next.getD g.number
    let late := expiry cfg now (g :: rest)
    if g.number < want || (want < g.number && late.isNone) then ([], { next, groups := g :: rest })
    else
      let gap := match late with
        | some why => if want < g.number then [.skipped want (g.number - 1) why] else []
        | none => []
      let after := drain cfg now (some (g.number + 1)) rest
      let go (o : Out B) := (gap ++ o :: after.1, after.2)
      match g.whole with
      | some b => go (.frame g.number b)
      | none =>
        if g.corrupt then go (.skipped g.number g.number .corrupt)
        else match late with
          | some why => go (.skipped g.number g.number why)
          | none => ([], { next, groups := g :: rest })

def Group.isStale (cfg : Config) (now : Nat) (g : Group P B) : Bool :=
  g.whole.isNone && g.first + cfg.stale ≤ now

/-- `evictStale`, which every ingest ends with too. -/
def State.tick (cfg : Config) (now : Nat) (s : State P B) : List (Out B) × State P B :=
  let old := (s.groups.filter (·.isStale cfg now)).map fun g => Out.evicted g.number .stale
  let r := drain cfg now s.next (s.groups.filter fun g => !g.isStale cfg now)
  (old ++ r.1, r.2)

def insert (g : Group P B) : List (Group P B) → List (Group P B)
  | [] => [g]
  | h :: rest => if g.number < h.number then g :: h :: rest else h :: insert g rest

/-- `ingest`. -/
def State.ingest (code : Code P B) (cfg : Config) (now : Nat) (a : Shard P) (s : State P B) :
    List (Out B) × State P B :=
  match s.groups.find? (·.number == a.frame) with
  | some g =>
    if g.geo ≠ a.geo then ([.mismatched a.frame], s)
    else if g.whole.isSome || g.slots.any (·.1 == a.index) then
      let r := s.tick cfg now
      (.duplicate a.frame a.index :: r.1, r.2)
    else State.tick cfg now { s with
      groups := s.groups.map fun g =>
        if g.number = a.frame then g.fill code a.index a.payload else g }
  | none =>
    if s.next.any (a.frame < ·) then ([.late a.frame], s)
    else
      let fresh := Group.fill code { number := a.frame, geo := a.geo, first := now } a.index a.payload
      if s.groups.length < cfg.cap then
        State.tick cfg now { s with groups := insert fresh s.groups }
      else match s.groups with
        | [] => State.tick cfg now { s with groups := [fresh] }
        | low :: rest =>
          if a.frame ≤ low.number then ([.late a.frame], s)
          else
            let r := State.tick cfg now { s with groups := insert fresh rest }
            (.evicted low.number .capacity :: r.1, r.2)

/-- What the assembler can be handed, and when. The clock may do anything. -/
inductive Input (P : Type)
  | shard (now : Nat) (a : Shard P)
  | tick (now : Nat)

def State.step (code : Code P B) (cfg : Config) (s : State P B) : Input P → List (Out B) × State P B
  | .shard now a => s.ingest code cfg now a
  | .tick now => s.tick cfg now

/-- Every event of a run, and where it ends. -/
def run (code : Code P B) (cfg : Config) : State P B → List (Input P) → List (Out B) × State P B
  | s, [] => ([], s)
  | s, i :: rest =>
    let one := s.step code cfg i
    let more := run code cfg one.2 rest
    (one.1 ++ more.1, more.2)

/-! ## In order, each number once -/

/-- The frame numbers an event settles for good. -/
def Out.numbers : Out B → List Nat
  | .frame n _ => [n]
  | .skipped a b _ => List.range' a (b + 1 - a)
  | _ => []

def settled (outs : List (Out B)) : List Nat := outs.flatMap Out.numbers

/-- Groups in frame order, none of them behind the stream. -/
structure Ordered (s : State P B) : Prop where
  sorted : s.groups.Pairwise (·.number < ·.number)
  ahead : ∀ m, s.next = some m → ∀ g ∈ s.groups, m ≤ g.number

/-- `outs` settles every number from where `before` stood to where `after` stands. -/
def Settles (before after : Option Nat) (outs : List (Out B)) : Prop :=
  match before, after with
  | none, none => settled outs = []
  | some a, some b => a ≤ b ∧ settled outs = List.range' a (b - a)
  | none, some b => ∃ a, a ≤ b ∧ settled outs = List.range' a (b - a)
  | some _, none => False

theorem Settles.append {a b c : Option Nat} {x y : List (Out B)}
    (h : Settles a b x) (h' : Settles b c y) : Settles a c (x ++ y) := by
  have join : ∀ p q r : Nat, p ≤ q → q ≤ r →
      List.range' p (q - p) ++ List.range' q (r - q) = List.range' p (r - p) := by
    intro p q r pq qr
    have := List.range'_append_1 (s := p) (m := q - p) (n := r - q)
    rw [show p + (q - p) = q by omega, show q - p + (r - q) = r - p by omega] at this
    exact this
  simp only [Settles, settled, List.flatMap_append] at *
  cases a <;> cases b <;> cases c <;> simp only at *
  · rw [h, h']; rfl
  · rw [h]; exact h'
  · obtain ⟨p, pq, e⟩ := h
    exact ⟨p, by omega, by rw [e, h'.2]; exact join _ _ _ pq h'.1⟩
  · exact ⟨by omega, by rw [h.2, h'.2]; exact join _ _ _ h.1 h'.1⟩

theorem Settles.nothing (a : Option Nat) : Settles (B := B) a a [] := by
  cases a <;> simp [Settles, settled]

theorem drain_spec (cfg : Config) (now : Nat) (gs : List (Group P B)) : ∀ (next : Option Nat),
    Ordered { next, groups := gs } →
    Settles next (drain cfg now next gs).2.next (drain cfg now next gs).1 ∧
      Ordered (drain cfg now next gs).2 := by
  induction gs with
  | nil => intro next h; exact ⟨Settles.nothing _, h⟩
  | cons g rest ih =>
    intro next h
    have sorted := List.pairwise_cons.1 h.sorted
    obtain ⟨steps, ordered⟩ := ih (some (g.number + 1))
      ⟨sorted.2, fun m e x hx => by cases e; exact sorted.1 x hx⟩
    have ahead : next.getD g.number ≤ g.number := by
      cases next with
      | none => exact Nat.le_refl _
      | some m => exact h.ahead m rfl g (by simp)
    -- One event for `g`, after the gap before it.
    have one : ∀ (gap : List (Out B)) (o : Out B), o.numbers = [g.number] →
        settled gap = List.range' (next.getD g.number) (g.number - next.getD g.number) →
        Settles next (some (g.number + 1)) (gap ++ [o]) := by
      intro gap o ho hg
      have : settled (gap ++ [o]) =
          List.range' (next.getD g.number) (g.number + 1 - next.getD g.number) := by
        rw [show g.number + 1 - next.getD g.number = g.number - next.getD g.number + 1 by omega,
          List.range'_concat]
        simp only [settled, List.flatMap_append] at hg ⊢
        rw [hg]
        simp [ho]; omega
      cases next with
      | none => exact ⟨g.number, by omega, by simpa using this⟩
      | some m => exact ⟨by simp at ahead; omega, by simpa using this⟩
    have go : ∀ (gap : List (Out B)) (o : Out B), o.numbers = [g.number] →
        settled gap = List.range' (next.getD g.number) (g.number - next.getD g.number) →
        Settles next (drain cfg now (some (g.number + 1)) rest).2.next
          (gap ++ o :: (drain cfg now (some (g.number + 1)) rest).1) := by
      intro gap o ho hg
      simpa using (one gap o ho hg).append steps
    unfold drain
    by_cases stop : (decide (g.number < next.getD g.number) ||
        (decide (next.getD g.number < g.number) && (expiry cfg now (g :: rest)).isNone)) = true
    · simp only [stop, ↓reduceIte]; exact ⟨Settles.nothing _, h⟩
    simp only [stop]
    have hgap : settled (match expiry cfg now (g :: rest) with
        | some why => if next.getD g.number < g.number
            then [Out.skipped (B := B) (next.getD g.number) (g.number - 1) why] else []
        | none => []) =
        List.range' (next.getD g.number) (g.number - next.getD g.number) := by
      cases e : expiry cfg now (g :: rest) with
      | none =>
        have : ¬ next.getD g.number < g.number := by simp [e] at stop; omega
        simp [settled, show g.number - next.getD g.number = 0 by omega]
      | some why =>
        by_cases l : next.getD g.number < g.number
        · simp [l, settled, Out.numbers, show g.number - 1 + 1 = g.number by omega]
        · simp [l, settled, show g.number - next.getD g.number = 0 by omega]
    cases g.whole with
    | some b => exact ⟨go _ _ rfl hgap, ordered⟩
    | none =>
      by_cases c : g.corrupt = true
      · simp only [c, ↓reduceIte]
        exact ⟨go _ _ (by simp [Out.numbers]) hgap, ordered⟩
      · simp only [c]
        cases e : expiry cfg now (g :: rest) with
        | none => exact ⟨Settles.nothing _, h⟩
        | some why =>
          simp only [e] at hgap
          exact ⟨go _ _ (by simp [Out.numbers]) hgap, ordered⟩

theorem tick_spec (cfg : Config) (now : Nat) (s : State P B) (h : Ordered s) :
    Settles s.next (s.tick cfg now).2.next (s.tick cfg now).1 ∧ Ordered (s.tick cfg now).2 := by
  have := drain_spec cfg now (s.groups.filter fun g => !g.isStale cfg now) s.next
    ⟨h.sorted.filter _, fun m e g hg => h.ahead m e g (List.mem_filter.1 hg).1⟩
  refine ⟨?_, this.2⟩
  have quiet : ∀ l : List (Group P B),
      settled (l.map fun g => Out.evicted (B := B) g.number .stale) = [] := by
    intro l; simp [settled, Out.numbers, List.flatMap_map]
  have gone : Settles (B := B) s.next s.next
      ((s.groups.filter (·.isStale cfg now)).map fun g => .evicted g.number .stale) := by
    cases e : s.next <;> simp [Settles, quiet]
  exact gone.append this.1

theorem mem_insert {g x : Group P B} {l : List (Group P B)} :
    x ∈ insert g l ↔ x = g ∨ x ∈ l := by
  induction l with
  | nil => simp [insert]
  | cons h rest ih =>
    simp only [insert]
    split
    · simp
    · simp only [List.mem_cons, ih]; constructor <;> rintro (a | a | a) <;> simp [a]

theorem insert_sorted {g : Group P B} {l : List (Group P B)}
    (h : l.Pairwise (·.number < ·.number)) (new : ∀ x ∈ l, x.number ≠ g.number) :
    (insert g l).Pairwise (·.number < ·.number) := by
  induction l with
  | nil => simp [insert]
  | cons x rest ih =>
    have c := List.pairwise_cons.1 h
    simp only [insert]
    split
    · next lt =>
      refine List.pairwise_cons.2 ⟨fun y hy => ?_, h⟩
      rcases List.mem_cons.1 hy with rfl | hy
      · exact lt
      · exact Nat.lt_trans lt (c.1 y hy)
    · next ge =>
      refine List.pairwise_cons.2 ⟨fun y hy => ?_, ih c.2 fun y hy => new y (by simp [hy])⟩
      rcases mem_insert.1 hy with rfl | hy
      · have := new x (by simp); omega
      · exact c.1 y hy

theorem fill_number (code : Code P B) (g : Group P B) (i : Nat) (p : P) :
    (g.fill code i p).number = g.number := by
  unfold Group.fill
  dsimp only
  split
  · rfl
  · split
    · rfl
    · split <;> rfl

theorem step_spec (code : Code P B) (cfg : Config) (s : State P B) (i : Input P)
    (h : Ordered s) :
    Settles s.next (s.step code cfg i).2.next (s.step code cfg i).1 ∧
      Ordered (s.step code cfg i).2 := by
  cases i with
  | tick now => exact tick_spec cfg now s h
  | shard now a =>
    -- An event that settles nothing.
    have note : ∀ (o : Out B) (t : State P B) (r : List (Out B)), o.numbers = [] →
        Settles s.next t.next r → Settles s.next t.next (o :: r) := by
      intro o t r e hr
      have : Settles (B := B) s.next s.next [o] := by
        cases s.next <;> simp [Settles, settled, e]
      exact this.append hr
    simp only [State.step, State.ingest]
    split
    · next g found =>
      split
      · exact ⟨note _ s [] rfl (Settles.nothing _), h⟩
      split
      · have := tick_spec cfg now s h
        exact ⟨note _ _ _ rfl this.1, this.2⟩
      · have key : ∀ x : Group P B, (if x.number = a.frame then x.fill code a.index a.payload
            else x).number = x.number := by
          intro x; split
          · exact fill_number ..
          · rfl
        have : Ordered { s with groups := s.groups.map fun g =>
            if g.number = a.frame then g.fill code a.index a.payload else g } := by
          refine ⟨?_, fun m e x hx => ?_⟩
          · exact List.pairwise_map.2 (h.sorted.imp fun {x y} l => by rw [key, key]; exact l)
          · obtain ⟨y, hy, rfl⟩ := List.mem_map.1 hx
            rw [key]; exact h.ahead m e y hy
        exact tick_spec cfg now _ this
    · next missing =>
      have new : ∀ x ∈ s.groups, x.number ≠ a.frame := by simpa using missing
      split
      · exact ⟨note _ s [] rfl (Settles.nothing _), h⟩
      · next fresh =>
        have front : ∀ m, s.next = some m → m ≤ a.frame := by
          intro m e; simpa [e] using fresh
        have room : ∀ l : List (Group P B), l.Pairwise (·.number < ·.number) →
            (∀ x ∈ l, x ∈ s.groups) →
            Ordered { s with groups := insert (Group.fill code
              { number := a.frame, geo := a.geo, first := now } a.index a.payload) l } := by
          intro l sorted sub
          refine ⟨insert_sorted sorted fun x hx => by rw [fill_number]; exact new x (sub x hx),
            fun m e x hx => ?_⟩
          rcases mem_insert.1 hx with rfl | hx
          · rw [fill_number]; exact front m e
          · exact h.ahead m e x (sub x hx)
        split
        · exact tick_spec cfg now _ (room _ h.sorted fun _ hx => hx)
        · split
          · exact tick_spec cfg now _ (room [] .nil fun _ hx => by cases hx)
          · next low rest e =>
            split
            · exact ⟨note _ s [] rfl (Settles.nothing _), h⟩
            · have := tick_spec cfg now _ (room rest (List.pairwise_cons.1 (e ▸ h.sorted)).2
                fun x hx => by rw [e]; exact List.mem_cons_of_mem _ hx)
              exact ⟨note _ _ _ rfl this.1, this.2⟩

theorem run_spec (code : Code P B) (cfg : Config) (inputs : List (Input P)) : ∀ s : State P B,
    Ordered s → Settles s.next (run code cfg s inputs).2.next (run code cfg s inputs).1 ∧
      Ordered (run code cfg s inputs).2 := by
  induction inputs with
  | nil => intro s h; exact ⟨Settles.nothing _, h⟩
  | cons i rest ih =>
    intro s h
    have one := step_spec code cfg s i h
    have more := ih _ one.2
    exact ⟨one.1.append more.1, more.2⟩

/-- Whatever arrives, at whatever times: from the first number settled on, every frame number
is released or reported skipped, exactly once and in order. -/
theorem every_number_once (code : Code P B) (cfg : Config) (inputs : List (Input P)) :
    ∃ first count, settled (run code cfg {} inputs).1 = List.range' first count := by
  have h := (run_spec code cfg inputs {} ⟨.nil, fun _ e => by cases e⟩).1
  cases e : (run code cfg {} inputs).2.next with
  | none => rw [e] at h; exact ⟨0, 0, h⟩
  | some b => rw [e] at h; obtain ⟨a, _, h⟩ := h; exact ⟨a, _, h⟩

/-! ## Nothing waits for long -/

theorem expiry_none {cfg : Config} {now : Nat} {gs : List (Group P B)}
    (h : expiry cfg now gs = none) :
    (gs.filter (·.whole.isSome)).length ≤ cfg.hold - 1 ∧
      ∀ g ∈ gs, g.whole.isSome → now < g.first + cfg.stale := by
  unfold expiry at h
  dsimp only at h
  split at h
  · next e =>
    have e := List.isEmpty_iff.1 e
    refine ⟨by simp [e], fun g hg w => ?_⟩
    have : g ∈ gs.filter (·.whole.isSome) := List.mem_filter.2 ⟨hg, w⟩
    rw [e] at this; cases this
  · split at h
    · cases h
    · split at h
      · cases h
      · next few young =>
        refine ⟨by omega, fun g hg w => ?_⟩
        have := young
        simp only [List.any_eq_true, not_exists, not_and, decide_eq_true_eq] at this
        have := this g (List.mem_filter.2 ⟨hg, w⟩)
        omega

/-- What `drain` keeps was there before, and is not kept past its time or its turn; what it
releases was whole. -/
theorem drain_rest (cfg : Config) (now : Nat) (gs : List (Group P B)) : ∀ (next : Option Nat),
    Ordered { next, groups := gs } →
    (∀ g ∈ (drain cfg now next gs).2.groups, g ∈ gs) ∧
    expiry cfg now (drain cfg now next gs).2.groups = none ∧
    (∀ g ∈ (drain cfg now next gs).2.groups, g.whole.isSome →
      (drain cfg now next gs).2.next ≠ some g.number) ∧
    ∀ n b, .frame n b ∈ (drain cfg now next gs).1 → ∃ g ∈ gs, g.number = n ∧ g.whole = some b := by
  induction gs with
  | nil => intro next _; simp [drain, expiry]
  | cons g rest ih =>
    intro next h
    have sorted := List.pairwise_cons.1 h.sorted
    obtain ⟨sub, none_, turn, out⟩ := ih (some (g.number + 1))
      ⟨sorted.2, fun m e x hx => by cases e; exact sorted.1 x hx⟩
    have ahead : next.getD g.number ≤ g.number := by
      cases next with
      | none => exact Nat.le_refl _
      | some m => exact h.ahead m rfl g (by simp)
    have sub' : ∀ x ∈ (drain cfg now (some (g.number + 1)) rest).2.groups, x ∈ g :: rest :=
      fun x hx => List.mem_cons_of_mem _ (sub x hx)
    have out' : ∀ (gap : List (Out B)) (o : Out B), (∀ n b, .frame n b ∉ gap) →
        (∀ n b, o = .frame n b → n = g.number ∧ g.whole = some b) → ∀ n b,
        .frame n b ∈ gap ++ o :: (drain cfg now (some (g.number + 1)) rest).1 →
        ∃ x ∈ g :: rest, x.number = n ∧ x.whole = some b := by
      intro gap o hgap ho n b hm
      rcases List.mem_append.1 hm with a | a
      · exact absurd a (hgap n b)
      rcases List.mem_cons.1 a with a | a
      · obtain ⟨e, w⟩ := ho n b a.symm; exact ⟨g, by simp, e.symm, w⟩
      · obtain ⟨x, hx, e⟩ := out n b a; exact ⟨x, by simp [hx], e⟩
    -- Nothing moves: the head is not whole, or the stream has not reached it.
    have stuck : expiry cfg now (g :: rest) = none →
        (g.whole.isSome → next.getD g.number < g.number) →
        ∀ x ∈ g :: rest, x.whole.isSome → next ≠ some x.number := by
      intro _ hw x hx w e
      cases e
      rcases List.mem_cons.1 hx with rfl | hx
      · have := hw w; simp at this
      · have := h.ahead _ rfl g (by simp); have := sorted.1 x hx; omega
    unfold drain
    dsimp only
    by_cases stop : (decide (g.number < next.getD g.number) ||
        (decide (next.getD g.number < g.number) && (expiry cfg now (g :: rest)).isNone)) = true
    · simp only [stop, ↓reduceIte]
      have stop : next.getD g.number < g.number ∧ expiry cfg now (g :: rest) = none := by
        simp at stop
        rcases stop with a | a
        · omega
        · exact a
      exact ⟨fun _ hx => hx, stop.2, stuck stop.2 fun _ => stop.1, by simp⟩
    simp only [stop]
    have hgap : ∀ n b, Out.frame n b ∉ (match expiry cfg now (g :: rest) with
        | some why => if next.getD g.number < g.number
            then [Out.skipped (B := B) (next.getD g.number) (g.number - 1) why] else []
        | none => []) := by
      intro n b
      split
      · split <;> simp
      · simp
    cases w : g.whole with
    | some b =>
      have k := out' _ (.frame g.number b) hgap fun n b' e => by cases e; exact ⟨rfl, w⟩
      exact ⟨sub', none_, turn, k⟩
    | none =>
      by_cases c : g.corrupt = true
      · simp only [c, ↓reduceIte]
        exact ⟨sub', none_, turn, out' _ _ hgap fun _ _ e => by cases e⟩
      · simp only [c]
        cases e : expiry cfg now (g :: rest) with
        | none =>
          exact ⟨fun _ hx => hx, e, stuck e fun x => by simp [w] at x, by simp⟩
        | some why =>
          simp only [e] at hgap
          exact ⟨sub', none_, turn, out' _ _ hgap fun _ _ e => by cases e⟩

/-- After any tick, and every shard that is taken ends with one: fewer than `hold` whole
frames wait, a whole frame waits only for one before it, and nothing at all is held past
`stale`. -/
theorem nothing_waits_long (cfg : Config) (now : Nat) (s : State P B) (h : Ordered s) :
    ((s.tick cfg now).2.groups.filter (·.whole.isSome)).length ≤ cfg.hold - 1 ∧
      ∀ g ∈ (s.tick cfg now).2.groups, now < g.first + cfg.stale ∧
        (g.whole.isSome → (s.tick cfg now).2.next ≠ some g.number) := by
  have := drain_rest cfg now (s.groups.filter fun g => !g.isStale cfg now) s.next
    ⟨h.sorted.filter _, fun m e g hg => h.ahead m e g (List.mem_filter.1 hg).1⟩
  obtain ⟨sub, none_, turn, _⟩ := this
  have young := expiry_none none_
  refine ⟨young.1, fun g hg => ⟨?_, turn g hg⟩⟩
  cases w : g.whole with
  | some b => exact young.2 g hg (by simp [w])
  | none =>
    have := (List.mem_filter.1 (sub g hg)).2
    simp [Group.isStale, w] at this; omega

/-! ## What is released is what was sent -/

/-- What an honest host sends: each frame's geometry, shards, and bytes. -/
structure Source (P B : Type) where
  geo : Nat → Geometry
  shard : Nat → Nat → P
  frame : Nat → B

/-- What is assumed of Reed-Solomon and the Annex-B check: any `k` distinct shards of a frame
rebuild it, and the frames sent look like frames. -/
structure Sound (code : Code P B) (src : Source P B) : Prop where
  rebuilds : ∀ f slots, (slots.map (·.1)).Nodup →
    (∀ s ∈ slots, s.1 < (src.geo f).n ∧ s.2 = src.shard f s.1) →
    (src.geo f).k ≤ slots.length → code.decode (src.geo f) slots = some (src.frame f)
  shaped : ∀ f, code.shaped (src.frame f) = true

def Shard.Genuine (src : Source P B) (a : Shard P) : Prop :=
  a.geo = src.geo a.frame ∧ a.index < a.geo.n ∧ a.payload = src.shard a.frame a.index

/-- `seen f i`: shard `i` of frame `f` has arrived. -/
structure Group.Good (src : Source P B) (seen : Nat → Nat → Prop) (g : Group P B) : Prop where
  geo : g.geo = src.geo g.number
  distinct : (g.slots.map (·.1)).Nodup
  slots : ∀ s ∈ g.slots, s.1 < g.geo.n ∧ s.2 = src.shard g.number s.1 ∧ seen g.number s.1
  clean : g.corrupt = false
  /-- Whole exactly when enough shards are in. -/
  whole : (g.slots.length < g.geo.k ∧ g.whole = none) ∨
    (g.geo.k ≤ g.slots.length ∧ g.whole = some (src.frame g.number))

theorem fill_good {code : Code P B} {src : Source P B} {seen : Nat → Nat → Prop}
    (sound : Sound code src) {g : Group P B} {i : Nat} {p : P} (geo : g.geo = src.geo g.number)
    (distinct : (g.slots.map (·.1)).Nodup) (new : ∀ s ∈ g.slots, s.1 ≠ i)
    (slots : ∀ s ∈ g.slots, s.1 < g.geo.n ∧ s.2 = src.shard g.number s.1 ∧ seen g.number s.1)
    (clean : g.corrupt = false) (part : g.whole = none)
    (hi : i < g.geo.n ∧ p = src.shard g.number i ∧ seen g.number i) :
    (g.fill code i p).Good src seen := by
  have d : (((i, p) :: g.slots).map (·.1)).Nodup := by
    simp only [List.map_cons, List.nodup_cons]
    exact ⟨fun hm => by obtain ⟨s, hs, e⟩ := List.mem_map.1 hm; exact new s hs e, distinct⟩
  have sl : ∀ s ∈ (i, p) :: g.slots,
      s.1 < g.geo.n ∧ s.2 = src.shard g.number s.1 ∧ seen g.number s.1 := by
    intro s hs
    rcases List.mem_cons.1 hs with rfl | hs
    · exact hi
    · exact slots s hs
  unfold Group.fill
  simp only [clean, Bool.false_or, decide_eq_true_eq]
  split
  · next few => exact ⟨geo, d, sl, rfl, .inl ⟨few, part⟩⟩
  · next enough =>
    have := sound.rebuilds g.number ((i, p) :: g.slots) d
      (fun s hs => by rw [← geo]; exact ⟨(sl s hs).1, (sl s hs).2.1⟩)
      (by rw [← geo]; simpa using enough)
    rw [← geo] at this
    simp only [this, sound.shaped, ↓reduceIte]
    exact ⟨geo, d, sl, rfl, .inr ⟨by simpa using enough, rfl⟩⟩

/-- Every group is good, and every frame in `outs` came from a good one. -/
def Honest (src : Source P B) (seen : Nat → Nat → Prop) (r : List (Out B) × State P B) : Prop :=
  (∀ g ∈ r.2.groups, g.Good src seen) ∧
  ∀ n b, .frame n b ∈ r.1 → ∃ g : Group P B, g.Good src seen ∧ g.number = n ∧ g.whole = some b

theorem tick_honest {src : Source P B} {seen : Nat → Nat → Prop} (cfg : Config) (now : Nat)
    {s : State P B} (o : Ordered s) (h : ∀ g ∈ s.groups, g.Good src seen) :
    Honest src seen (s.tick cfg now) := by
  obtain ⟨sub, _, _, out⟩ := drain_rest cfg now (s.groups.filter fun g => !g.isStale cfg now)
    s.next ⟨o.sorted.filter _, fun m e g hg => o.ahead m e g (List.mem_filter.1 hg).1⟩
  refine ⟨fun g hg => h g (List.mem_filter.1 (sub g hg)).1, fun n b hm => ?_⟩
  rcases List.mem_append.1 hm with a | a
  · obtain ⟨_, _, e⟩ := List.mem_map.1 a; cases e
  · obtain ⟨g, hg, e⟩ := out n b a
    exact ⟨g, h g (List.mem_filter.1 hg).1, e⟩

theorem step_honest {code : Code P B} {src : Source P B} {seen : Nat → Nat → Prop}
    (sound : Sound code src) (cfg : Config) {s : State P B} (o : Ordered s)
    (h : ∀ g ∈ s.groups, g.Good src seen) (i : Input P)
    (hi : ∀ now a, i = .shard now a → a.Genuine src ∧ seen a.frame a.index) :
    Honest src seen (s.step code cfg i) := by
  have quiet : ∀ (e : Out B) (r : List (Out B) × State P B), (∀ n b, e ≠ .frame n b) →
      Honest src seen r → Honest src seen (e :: r.1, r.2) := by
    intro e r he hr
    refine ⟨hr.1, fun n b hm => ?_⟩
    rcases List.mem_cons.1 hm with a | a
    · exact absurd a.symm (he n b)
    · exact hr.2 n b a
  have still : Honest src seen (([] : List (Out B)), s) := ⟨h, by simp⟩
  cases i with
  | tick now => exact tick_honest cfg now o h
  | shard now a =>
    obtain ⟨⟨hgeo, hidx, hpay⟩, arrived⟩ := hi now a rfl
    simp only [State.step, State.ingest]
    split
    · next g found =>
      have hg := List.mem_of_find?_eq_some found
      have num : g.number = a.frame := by simpa using List.find?_some found
      split
      · exact quiet _ ([], s) (by simp) still
      split
      · exact quiet _ _ (by simp) (tick_honest cfg now o h)
      · next open_ =>
        simp only [Bool.or_eq_true, not_or, Bool.not_eq_true, Option.isSome_eq_false_iff,
          Option.isNone_iff_eq_none, List.any_eq_false, beq_iff_eq] at open_
        refine tick_honest cfg now ⟨?_, fun m e x hx => ?_⟩ fun x hx => ?_
        · refine List.pairwise_map.2 (o.sorted.imp fun {x y} l => ?_)
          split <;> split <;> simpa [fill_number] using l
        · obtain ⟨y, hy, rfl⟩ := List.mem_map.1 hx
          have := o.ahead m e y hy
          split <;> simpa [fill_number] using this
        · obtain ⟨y, hy, rfl⟩ := List.mem_map.1 hx
          split
          · next same =>
            -- Numbers are distinct, so `y` is the group that was found.
            have : y = g := by
              have key : ∀ l : List (Group P B), l.Pairwise (·.number < ·.number) →
                  y ∈ l → g ∈ l → y = g := by
                intro l
                induction l with
                | nil => intro _ hy; cases hy
                | cons z rest ih =>
                  intro p hy hg
                  have c := List.pairwise_cons.1 p
                  rcases List.mem_cons.1 hy with a | hy <;>
                    rcases List.mem_cons.1 hg with b | hg
                  · exact a.trans b.symm
                  · have := c.1 g hg; rw [← a] at this; omega
                  · have := c.1 y hy; rw [← b] at this; omega
                  · exact ih c.2 hy hg
              exact key _ o.sorted hy hg
            subst this
            have good := h y hy
            refine fill_good sound good.geo good.distinct open_.2 good.slots good.clean open_.1 ?_
            rw [good.geo, same, ← hgeo]
            exact ⟨hidx, hpay, arrived⟩
          · exact h y hy
    · next missing =>
      have new : ∀ x ∈ s.groups, x.number ≠ a.frame := by simpa using missing
      split
      · exact quiet _ ([], s) (by simp) still
      · next front =>
        have good : (Group.fill code { number := a.frame, geo := a.geo, first := now }
            a.index a.payload).Good src seen :=
          fill_good sound hgeo .nil (by simp) (by simp) rfl rfl ⟨hidx, hpay, arrived⟩
        have go : ∀ l : List (Group P B), l.Pairwise (·.number < ·.number) →
            (∀ x ∈ l, x ∈ s.groups) →
            Honest src seen (State.tick cfg now { s with groups := insert (Group.fill code
              { number := a.frame, geo := a.geo, first := now } a.index a.payload) l }) := by
          intro l sorted sub
          refine tick_honest cfg now ⟨insert_sorted sorted fun x hx => ?_, fun m e x hx => ?_⟩
            fun x hx => ?_
          · rw [fill_number]; exact new x (sub x hx)
          · rcases mem_insert.1 hx with rfl | hx
            · rw [fill_number]
              have e : s.next = some m := e
              simpa [e] using front
            · exact o.ahead m e x (sub x hx)
          · rcases mem_insert.1 hx with rfl | hx
            · exact good
            · exact h x (sub x hx)
        split
        · exact go _ o.sorted fun _ hx => hx
        · split
          · exact go [] .nil fun _ hx => by cases hx
          · next low rest e =>
            split
            · exact quiet _ ([], s) (by simp) still
            · exact quiet _ _ (by simp) (go rest (List.pairwise_cons.1 (e ▸ o.sorted)).2
                fun x hx => by rw [e]; exact List.mem_cons_of_mem _ hx)

theorem run_honest {code : Code P B} {src : Source P B} {seen : Nat → Nat → Prop}
    (sound : Sound code src) (cfg : Config) (inputs : List (Input P)) : ∀ s : State P B,
    Ordered s → (∀ g ∈ s.groups, g.Good src seen) →
    (∀ now a, .shard now a ∈ inputs → a.Genuine src ∧ seen a.frame a.index) →
    Honest src seen (run code cfg s inputs) := by
  induction inputs with
  | nil => intro s _ h _; exact ⟨h, by simp [run]⟩
  | cons i rest ih =>
    intro s o h hi
    have one := step_honest sound cfg o h i fun now a e => hi now a (by simp [e])
    have more := ih _ (step_spec code cfg s i o).2 one.1 fun now a m => hi now a (by simp [m])
    refine ⟨more.1, fun n b hm => ?_⟩
    rcases List.mem_append.1 hm with a | a
    · exact one.2 n b a
    · exact more.2 n b a

/-- Shard `i` of frame `f` is among what arrived. -/
def Arrived (inputs : List (Input P)) (f i : Nat) : Prop :=
  ∃ now a, .shard now a ∈ inputs ∧ a.frame = f ∧ a.index = i

/-- Every frame released is, byte for byte, the one sent under that number, and `k` distinct
shards of it had arrived. -/
theorem released_is_sent {code : Code P B} {src : Source P B} (sound : Sound code src)
    (cfg : Config) (inputs : List (Input P))
    (honest : ∀ now a, .shard now a ∈ inputs → a.Genuine src) {n : Nat} {b : B}
    (out : .frame n b ∈ (run code cfg {} inputs).1) :
    b = src.frame n ∧ ∃ shards : List Nat, shards.Nodup ∧ (src.geo n).k ≤ shards.length ∧
      ∀ i ∈ shards, i < (src.geo n).n ∧ Arrived inputs n i := by
  obtain ⟨g, good, rfl, w⟩ := (run_honest sound cfg inputs {} ⟨.nil, fun _ e => by cases e⟩
    (by simp) fun now a m => ⟨honest now a m, now, a, m, rfl, rfl⟩ :
      Honest src (Arrived inputs) _).2 n b out
  rcases good.whole with ⟨_, e⟩ | ⟨enough, e⟩
  · rw [e] at w; cases w
  · rw [e] at w; cases w
    refine ⟨rfl, g.slots.map (·.1), good.distinct, by rw [← good.geo]; simpa using enough, ?_⟩
    intro i hi
    obtain ⟨s, hs, rfl⟩ := List.mem_map.1 hi
    have := good.slots s hs
    exact ⟨by rw [← good.geo]; exact this.1, this.2.2⟩

/-- A frame still held is whole as soon as `k` of its shards are in, whichever they are, and
is never given up as corrupt. -/
theorem enough_is_whole {code : Code P B} {src : Source P B} (sound : Sound code src)
    (cfg : Config) (inputs : List (Input P))
    (honest : ∀ now a, .shard now a ∈ inputs → a.Genuine src) {g : Group P B}
    (held : g ∈ (run code cfg {} inputs).2.groups) :
    g.corrupt = false ∧ (g.whole.isSome ↔ (src.geo g.number).k ≤ g.slots.length) := by
  have good := (run_honest sound cfg inputs {} ⟨.nil, fun _ e => by cases e⟩
    (by simp) fun now a m => ⟨honest now a m, now, a, m, rfl, rfl⟩ :
      Honest src (Arrived inputs) _).1 g held
  refine ⟨good.clean, ?_⟩
  rw [← good.geo]
  rcases good.whole with ⟨few, e⟩ | ⟨enough, e⟩
  · simp [e]; omega
  · simp [e, enough]

end Lyte.Assembly
