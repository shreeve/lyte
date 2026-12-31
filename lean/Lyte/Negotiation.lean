/-!
# Capability negotiation

The model of `Wire/Sources/LyteWire/Capabilities/`: reading a declaration, the
intersection, and `CapabilityNegotiator`. Then two ends exchanging declarations and
using what they agreed, and the host's silence rule under key 17.

A map key is its encoded bytes, so registry key `n` (below 24) is `[n]`. Values are
compared whole, which stands for "byte-equal". Which error a refusal carries is not
modeled, and neither is CBOR itself: that a declaration decodes to what was encoded
is tested, not proved.
-/

namespace Lyte

inductive Val where
  | uint (n : Nat)
  | bool (b : Bool)
  /-- An array of unsigned integers. -/
  | ids (l : List Nat)
  /-- Anything else, as its encoding. -/
  | other (cbor : List Nat)
  deriving DecidableEq, Repr, Inhabited

abbrev CapMap := List (List Nat × Val)

/-- What `isCanonicalIdList` accepts. -/
def Ascending (l : List Nat) : Prop := l.Pairwise (· < ·)

/-- The only key order `Cbor.decode` accepts. -/
def Sorted (m : CapMap) : Prop := m.Pairwise fun x y => x.1 < y.1

instance (l : List Nat) : Decidable (Ascending l) := inferInstanceAs (Decidable (List.Pairwise _ l))
instance (m : CapMap) : Decidable (Sorted m) := inferInstanceAs (Decidable (List.Pairwise _ m))

/-- `Capabilities`. -/
structure Caps where
  minor : Nat
  codecs : List Nat
  chroma : List Nat
  idleSilence : Bool
  features : List Nat
  audioExpress : Bool
  resume : Bool
  ceiling : Nat
  /-- `unknownEntries`: every key outside 1 to 8, the flags included. -/
  extra : CapMap
  deriving DecidableEq, Repr, Inhabited

/-- What decoding yields, and what `encodeCbor` demands of a local set. -/
structure Caps.Valid (c : Caps) : Prop where
  codecs : Ascending c.codecs
  chroma : Ascending c.chroma
  features : Ascending c.features
  floor : 1152 ≤ c.ceiling
  extra : Sorted c.extra

/-! ## Reading a declaration -/

def look (m : CapMap) (k : Nat) : Option Val := (m.find? (·.1 == [k])).map (·.2)

def Val.uint? (low high : Nat) : Val → Option Nat
  | .uint n => if low ≤ n ∧ n < high then some n else none
  | _ => none

def Val.bool? : Val → Option Bool
  | .bool b => some b
  | _ => none

def Val.ids? : Val → Option (List Nat)
  | .ids l => if Ascending l then some l else none
  | _ => none

/-- An optional key: absent is the default, the wrong type refuses the whole map. -/
def optional {α : Type} (m : CapMap) (k : Nat) (read : Val → Option α) (default : α) :
    Option α :=
  match look m k with
  | none => some default
  | some v => read v

def registered (k : List Nat) : Bool := [[1], [2], [3], [4], [5], [6], [7], [8]].contains k

/-- `Capabilities.decodeCbor`; `none` is any refusal. -/
def Caps.decode (m : CapMap) : Option Caps :=
  if Sorted m then do
    let minor ← (look m 1).bind (Val.uint? 0 65536)
    let codecs ← (look m 2).bind Val.ids?
    let chroma ← (look m 3).bind Val.ids?
    let idleSilence ← optional m 4 Val.bool? false
    let features ← optional m 5 Val.ids? []
    let audioExpress ← optional m 6 Val.bool? false
    let resume ← optional m 7 Val.bool? false
    let ceiling ← optional m 8 (Val.uint? 1152 (2 ^ 32)) 1152
    some { minor, codecs, chroma, idleSilence, features, audioExpress, resume, ceiling,
           extra := m.filter fun e => !registered e.1 }
  else none

theorem ids?_ascending {v : Val} {l : List Nat} (h : v.ids? = some l) : Ascending l := by
  cases v <;> simp [Val.ids?] at h
  obtain ⟨a, e⟩ := h
  exact e ▸ a

theorem decode_valid {m : CapMap} {c : Caps} (h : Caps.decode m = some c) : c.Valid := by
  unfold Caps.decode at h
  split at h
  · rename_i sorted
    simp only [Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq] at h
    obtain ⟨_, _, codecs, ⟨_, _, hc⟩, chroma, ⟨_, _, hh⟩, _, _, features, hf, _, _, _, _,
      ceiling, hl, rfl⟩ := h
    refine ⟨ids?_ascending hc, ids?_ascending hh, ?_, ?_, sorted.filter _⟩
    · unfold optional at hf
      split at hf
      · simp only [Option.some.injEq] at hf; subst hf; exact List.Pairwise.nil
      · exact ids?_ascending hf
    · unfold optional at hl
      split at hl
      · simp only [Option.some.injEq] at hl; exact Nat.le_of_eq hl
      · rename_i v _
        cases v <;> simp [Val.uint?] at hl
        exact hl.2 ▸ hl.1.1
  · simp at h

theorem look_mem {m : CapMap} (h : Sorted m) {k : Nat} {v : Val} (mem : ([k], v) ∈ m) :
    look m k = some v := by
  unfold look
  induction m with
  | nil => simp at mem
  | cons e m ih =>
    obtain ⟨first, rest⟩ := List.pairwise_cons.1 h
    rcases List.mem_cons.1 mem with rfl | later
    · simp
    · have ne : e.1 ≠ [k] := fun same => by
        have := first _ later
        rw [same] at this
        exact List.lt_irrefl _ this
      rw [List.find?_cons_of_neg (by simpa using ne)]
      exact ih rest later

theorem look_without {m : CapMap} (j k : Nat) :
    look (m.filter fun e => e.1 != [k]) j = if j = k then none else look m j := by
  unfold look
  rw [List.find?_filter]
  split
  · rename_i same
    subst same
    simp [List.find?_eq_none]
  · rename_i ne
    congr 1
    congr 1
    funext e
    by_cases h : e.1 = [j]
    · simp [h, ne]
    · simp [h]

/-- Leaving out an optional key says exactly what declaring it unsupported says. -/
theorem omitted_is_unsupported {m : CapMap} (sorted : Sorted m) {k : Nat} {v : Val}
    (default : (k, v) ∈ [(4, .bool false), (5, .ids []), (6, .bool false),
      (7, .bool false), (8, .uint 1152)])
    (mem : ([k], v) ∈ m) :
    Caps.decode (m.filter fun e => e.1 != [k]) = Caps.decode m := by
  have s' : Sorted (m.filter fun e => e.1 != [k]) := sorted.filter _
  have there := look_mem sorted mem
  have extras : ((m.filter fun e => e.1 != [k]).filter fun e => !registered e.1) =
      m.filter fun e => !registered e.1 := by
    rw [List.filter_filter]
    apply List.filter_congr
    intro e _
    by_cases h : e.1 = [k]
    · simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false] at default
      rcases default with ⟨rfl, -⟩ | ⟨rfl, -⟩ | ⟨rfl, -⟩ | ⟨rfl, -⟩ | ⟨rfl, -⟩ <;>
        simp [h, registered]
    · simp [h]
  unfold Caps.decode optional
  simp only [s', sorted, ite_true, look_without, extras]
  simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false] at default
  have empty : Ascending [] := List.Pairwise.nil
  rcases default with ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ <;>
    simp [there, Val.bool?, Val.ids?, Val.uint?, empty]

/-! ## The intersection -/

/-- `intersecting`. Its re-sort of the unknown entries does nothing to sorted ones, so
it is left out. -/
def Caps.intersect (a b : Caps) : Caps where
  minor := min a.minor b.minor
  codecs := a.codecs.filter b.codecs.contains
  chroma := a.chroma.filter b.chroma.contains
  idleSilence := a.idleSilence && b.idleSilence
  features := a.features.filter b.features.contains
  audioExpress := a.audioExpress && b.audioExpress
  resume := a.resume && b.resume
  ceiling := min a.ceiling b.ceiling
  extra := a.extra.filter b.extra.contains

/-- Lists strictly in order are equal when they have the same members. -/
theorem eq_of_same_members {α : Type} {R : α → α → Prop} (irrefl : ∀ x, ¬ R x x)
    (trans : ∀ x y z, R x y → R y z → R x z) {l l' : List α}
    (h : l.Pairwise R) (h' : l'.Pairwise R) (same : ∀ x, x ∈ l ↔ x ∈ l') : l = l' := by
  induction l generalizing l' with
  | nil =>
    cases l' with
    | nil => rfl
    | cons x _ => exact absurd ((same x).2 (by simp)) (by simp)
  | cons a l ih =>
    cases l' with
    | nil => exact absurd ((same a).1 (by simp)) (by simp)
    | cons b l' =>
      obtain ⟨ha, hl⟩ := List.pairwise_cons.1 h
      obtain ⟨hb, hl'⟩ := List.pairwise_cons.1 h'
      have e : a = b := by
        rcases List.mem_cons.1 ((same a).1 (by simp)) with e | m
        · exact e
        · rcases List.mem_cons.1 ((same b).2 (by simp)) with e | m'
          · exact e.symm
          · exact absurd (trans _ _ _ (ha b m') (hb a m)) (irrefl a)
      subst e
      congr 1
      refine ih hl hl' fun x => ⟨fun m => ?_, fun m => ?_⟩
      · rcases List.mem_cons.1 ((same x).1 (by simp [m])) with e | m'
        · exact absurd (e ▸ ha x m) (irrefl _)
        · exact m'
      · rcases List.mem_cons.1 ((same x).2 (by simp [m])) with e | m'
        · exact absurd (e ▸ hb x m) (irrefl _)
        · exact m'

theorem common_comm {α : Type} [BEq α] [LawfulBEq α] {R : α → α → Prop}
    (irrefl : ∀ x, ¬ R x x) (trans : ∀ x y z, R x y → R y z → R x z) {l l' : List α}
    (h : l.Pairwise R) (h' : l'.Pairwise R) :
    l.filter l'.contains = l'.filter l.contains :=
  eq_of_same_members irrefl trans (h.filter _) (h'.filter _) fun x => by
    simp [List.mem_filter, and_comm]

theorem common_self {α : Type} [BEq α] [LawfulBEq α] (l : List α) :
    l.filter l.contains = l :=
  List.filter_eq_self.2 fun x m => by simpa using m

theorem ids_comm {l l' : List Nat} (h : Ascending l) (h' : Ascending l') :
    l.filter l'.contains = l'.filter l.contains :=
  common_comm (R := (· < ·)) (fun _ => Nat.lt_irrefl _) (fun _ _ _ => Nat.lt_trans) h h'

/-- Which end computes it does not matter. -/
theorem intersect_comm {a b : Caps} (ha : a.Valid) (hb : b.Valid) :
    a.intersect b = b.intersect a := by
  have extra : a.extra.filter b.extra.contains = b.extra.filter a.extra.contains :=
    common_comm (R := fun (x y : List Nat × Val) => x.1 < y.1) (fun x => List.lt_irrefl x.1)
      (fun _ _ _ => List.lt_trans) ha.extra hb.extra
  simp only [Caps.intersect, Nat.min_comm a.minor, Nat.min_comm a.ceiling,
    ids_comm ha.codecs hb.codecs, ids_comm ha.chroma hb.chroma,
    ids_comm ha.features hb.features, Bool.and_comm a.idleSilence,
    Bool.and_comm a.audioExpress, Bool.and_comm a.resume, extra]

theorem intersect_self (a : Caps) : a.intersect a = a := by
  simp [Caps.intersect, common_self]

theorem intersect_valid {a b : Caps} (ha : a.Valid) (hb : b.Valid) :
    (a.intersect b).Valid where
  codecs := ha.codecs.filter _
  chroma := ha.chroma.filter _
  features := ha.features.filter _
  floor := by have := ha.floor; have := hb.floor; simp only [Caps.intersect]; omega
  extra := ha.extra.filter _

/-- `declaresFlag`, for a key below 24. -/
def Caps.flag (c : Caps) (k : Nat) : Bool := c.extra.contains ([k], .bool true)

/-- A flag is agreed exactly when both ends declared it. -/
theorem flag_iff (a b : Caps) (k : Nat) :
    (a.intersect b).flag k = (a.flag k && b.flag k) := by
  rw [Bool.eq_iff_iff]
  simp [Caps.flag, Caps.intersect, List.mem_filter]

/-- `clipboardImagesAgreed`. -/
def Caps.images (c : Caps) : Bool := c.flag 10 && c.flag 12

/-- Clipboard images need all four declarations, so one end can never think they are on
because of a key the other left out. -/
theorem images_iff (a b : Caps) :
    (a.intersect b).images = (a.images && b.images) := by
  simp only [Caps.images, flag_iff]
  cases a.flag 10 <;> cases a.flag 12 <;> cases b.flag 10 <;> cases b.flag 12 <;> rfl

/-- `c` promises nothing `d` does not. -/
structure Caps.Within (c d : Caps) : Prop where
  minor : c.minor ≤ d.minor
  codecs : ∀ x ∈ c.codecs, x ∈ d.codecs
  chroma : ∀ x ∈ c.chroma, x ∈ d.chroma
  idleSilence : c.idleSilence = true → d.idleSilence = true
  features : ∀ x ∈ c.features, x ∈ d.features
  audioExpress : c.audioExpress = true → d.audioExpress = true
  resume : c.resume = true → d.resume = true
  ceiling : c.ceiling ≤ d.ceiling
  extra : ∀ x ∈ c.extra, x ∈ d.extra

/-- Nothing is agreed that either end did not declare, or above either limit. -/
theorem nothing_undeclared (a b : Caps) :
    (a.intersect b).Within a ∧ (a.intersect b).Within b := by
  constructor <;> constructor <;>
    simp +contextual [Caps.intersect, List.mem_filter, Nat.min_le_left, Nat.min_le_right]

/-- Nothing both ends declared is lost. -/
theorem nothing_lost {a b c : Caps} (ha : c.Within a) (hb : c.Within b) :
    c.Within (a.intersect b) := by
  constructor <;> simp only [Caps.intersect]
  · exact Nat.le_min.2 ⟨ha.minor, hb.minor⟩
  · exact fun x m => by simp [ha.codecs x m, hb.codecs x m]
  · exact fun x m => by simp [ha.chroma x m, hb.chroma x m]
  · exact fun x => by simp [ha.idleSilence x, hb.idleSilence x]
  · exact fun x m => by simp [ha.features x m, hb.features x m]
  · exact fun x => by simp [ha.audioExpress x, hb.audioExpress x]
  · exact fun x => by simp [ha.resume x, hb.resume x]
  · exact Nat.le_min.2 ⟨ha.ceiling, hb.ceiling⟩
  · exact fun x m => by simp [ha.extra x m, hb.extra x m]

/-! ## The negotiator -/

/-- The agreed set, or `none` with no common codec or chroma. -/
def negotiate (mine theirs : Caps) : Option Caps :=
  let common := mine.intersect theirs
  if common.codecs = [] ∨ common.chroma = [] then none else some common

/-- Both ends reach the same agreement, or both fail. -/
theorem same_agreement {a b : Caps} (ha : a.Valid) (hb : b.Valid) :
    negotiate a b = negotiate b a := by
  simp only [negotiate, intersect_comm ha hb]

theorem negotiate_some {a b c : Caps} (h : negotiate a b = some c) : c = a.intersect b := by
  simp only [negotiate] at h
  split at h <;> simp_all

structure Negotiator where
  client : Bool
  mine : Caps
  /-- A declaration has been judged, whichever way it went. -/
  heard : Bool := false
  agreed : Option Caps := none
  /-- `operativeMaxDatagramBytes`. -/
  operative : Nat := 1152

inductive Answer where
  | agreed (c : Caps)
  /-- No common codec or chroma: the session ends. -/
  | failed
  /-- A protocol violation, which changes nothing. -/
  | refused
  | accepted
  | rejected
  deriving DecidableEq, Repr

/-- `receive(_ declaration:)`. -/
def Negotiator.declaration (n : Negotiator) (theirs : Caps) : Negotiator × Answer :=
  if n.heard then (n, .refused)
  else match negotiate n.mine theirs with
    | some c => ({ n with heard := true, agreed := some c }, .agreed c)
    | none => ({ n with heard := true }, .failed)

/-- One proposed parameter the client may take. -/
def acceptable (ceiling : Nat) (p : Nat × Val) : Option Nat :=
  if p.1 = 8 then (p.2.uint? 1152 (2 ^ 32)).filter (· ≤ ceiling) else none

/-- `receive(_ update:)`. -/
def Negotiator.update (n : Negotiator) (params : List (Nat × Val)) : Negotiator × Answer :=
  match n.client, n.agreed with
  | true, some c =>
    if params.all fun p => (acceptable c.ceiling p).isSome then
      ({ n with operative :=
          (params.getLast?.bind (acceptable c.ceiling)).getD n.operative }, .accepted)
    else (n, .rejected)
  | _, _ => (n, .refused)

/-- Everything a peer can say, honest or not. -/
inductive Said where
  | declaration (c : Caps)
  | update (params : List (Nat × Val))

def Negotiator.hear (n : Negotiator) : Said → Negotiator × Answer
  | .declaration c => n.declaration c
  | .update p => n.update p

def Negotiator.hearAll (n : Negotiator) (l : List Said) : Negotiator :=
  l.foldl (fun n s => (n.hear s).1) n

theorem hear_settled {n : Negotiator} (h : n.heard = true) (s : Said) :
    (n.hear s).1.heard = true ∧ (n.hear s).1.agreed = n.agreed := by
  cases s with
  | declaration c => simp [Negotiator.hear, Negotiator.declaration, h]
  | update p =>
    simp only [Negotiator.hear, Negotiator.update]
    split
    · split <;> simp [h]
    · simp [h]

/-- The first declaration decides for good. Repeated, late, and changed ones move
nothing, and an exchange that failed never succeeds later. -/
theorem first_declaration_decides {n : Negotiator} (h : n.heard = true) (l : List Said) :
    (n.hearAll l).agreed = n.agreed := by
  suffices (n.hearAll l).heard = true ∧ (n.hearAll l).agreed = n.agreed from this.2
  unfold Negotiator.hearAll
  induction l generalizing n with
  | nil => exact ⟨h, rfl⟩
  | cons s l ih =>
    have := hear_settled h s
    simp only [List.foldl_cons]
    exact ⟨(ih this.1).1, (ih this.1).2.trans this.2⟩

/-- Whatever a peer proposes, the datagram size in use stays between the floor and the
agreed ceiling, and is the floor until something is agreed. -/
theorem operative_in_bounds (client : Bool) (mine : Caps) (l : List Said) :
    let n := Negotiator.hearAll { client, mine } l
    1152 ≤ n.operative ∧
      (n.agreed = none → n.operative = 1152) ∧
      ∀ c, n.agreed = some c → 1152 ≤ c.ceiling → n.operative ≤ c.ceiling := by
  suffices ∀ (n : Negotiator), (1152 ≤ n.operative ∧ (n.agreed = none → n.operative = 1152) ∧
      (∀ c, n.agreed = some c → 1152 ≤ c.ceiling → n.operative ≤ c.ceiling) ∧
      (n.heard = false → n.agreed = none)) →
      1152 ≤ (n.hearAll l).operative ∧
        ((n.hearAll l).agreed = none → (n.hearAll l).operative = 1152) ∧
        ∀ c, (n.hearAll l).agreed = some c → 1152 ≤ c.ceiling →
          (n.hearAll l).operative ≤ c.ceiling from
    this _ ⟨Nat.le_refl _, fun _ => rfl, fun _ h => by simp at h, fun _ => rfl⟩
  intro n h
  unfold Negotiator.hearAll
  induction l generalizing n with
  | nil => exact ⟨h.1, h.2.1, h.2.2.1⟩
  | cons s l ih =>
    refine ih _ ?_
    obtain ⟨low, none, some, unheard⟩ := h
    cases s with
    | declaration theirs =>
      simp only [Negotiator.hear, Negotiator.declaration]
      split
      · exact ⟨low, none, some, unheard⟩
      · rename_i fresh
        have at_floor := none (unheard (by simpa using fresh))
        split
        · exact ⟨low, fun e => by simp at e, fun c _ le => by simpa [at_floor] using le,
            fun e => by simp at e⟩
        · exact ⟨low, none, some, fun e => by simp at e⟩
    | update params =>
      simp only [Negotiator.hear, Negotiator.update]
      split
      · rename_i c _ agreed
        split
        · have key : ∀ v, params.getLast?.bind (acceptable c.ceiling) = Option.some v →
              1152 ≤ v ∧ v ≤ c.ceiling := by
            intro v e
            obtain ⟨p, -, take⟩ := Option.bind_eq_some_iff.1 e
            unfold acceptable at take
            split at take
            · rw [Option.filter_eq_some_iff] at take
              obtain ⟨read, top⟩ := take
              cases hp : p.2 <;> simp [hp, Val.uint?] at read
              exact ⟨read.2 ▸ read.1.1, by simpa using top⟩
            · simp at take
          cases e : params.getLast?.bind (acceptable c.ceiling) with
          | none => exact ⟨low, none, some, unheard⟩
          | some v =>
            have := key v e
            refine ⟨this.1, fun e' => by simp [agreed] at e', fun c' e' _ => ?_, unheard⟩
            rw [agreed] at e'
            cases e'
            exact this.2
        · exact ⟨low, none, some, unheard⟩
      · exact ⟨low, none, some, unheard⟩

/-! ## Two ends, and the window between their agreements

`ctrl` is what an end has put on the reliable CTRL stream. By `in_order_once` the
other end reads exactly a prefix of it, so `read` counts what it has taken. Channel 8
is a second stream with no order against CTRL. -/

inductive Word where
  | declare (c : Caps)
  /-- A message gated on flag `k`. -/
  | use (k : Nat)

structure End where
  mine : Caps
  agreed : Option Caps := none
  ctrl : List Word
  /-- The flag each channel-8 message sent so far is gated on. -/
  bulk : List Nat := []
  read : Nat := 0

/-- An end as both roles build it: its declaration is its first reliable word. -/
def End.start (mine : Caps) : End := { mine, ctrl := [.declare mine] }

/-- `near` is whichever end acts next. -/
structure Ends where
  near : End
  far : End

def Ends.swap (s : Ends) : Ends := ⟨s.far, s.near⟩

inductive Exchange : Caps → Caps → Ends → Prop
  | start {a b : Caps} : Exchange a b ⟨.start a, .start b⟩
  | swap {a b : Caps} {s : Ends} : Exchange b a s → Exchange a b s.swap
  /-- An end uses a flag it has agreed, on CTRL. -/
  | use {a b : Caps} {s : Ends} {c : Caps} (k : Nat) : Exchange a b s →
    s.near.agreed = some c → c.flag k = true →
    Exchange a b { s with near := { s.near with ctrl := s.near.ctrl ++ [.use k] } }
  /-- The same on channel 8. -/
  | useBulk {a b : Caps} {s : Ends} {c : Caps} (k : Nat) : Exchange a b s →
    s.near.agreed = some c → c.flag k = true →
    Exchange a b { s with near := { s.near with bulk := s.near.bulk ++ [k] } }
  | readDeclaration {a b : Caps} {s : Ends} {c : Caps} : Exchange a b s →
    s.far.ctrl[s.near.read]? = some (.declare c) →
    Exchange a b { s with near := { s.near with
      read := s.near.read + 1
      agreed := negotiate s.near.mine c } }
  | readUse {a b : Caps} {s : Ends} {k : Nat} : Exchange a b s →
    s.far.ctrl[s.near.read]? = some (.use k) →
    Exchange a b { s with near := { s.near with read := s.near.read + 1 } }

/-- What one end can rely on about itself and the other. -/
structure End.Sound (e other : End) : Prop where
  agreed : e.agreed = if e.read = 0 then none else negotiate e.mine other.mine
  first : e.ctrl[0]? = some (.declare e.mine)
  rest : ∀ i w, e.ctrl[i + 1]? = some w →
    ∃ k c, w = .use k ∧ negotiate e.mine other.mine = some c ∧ c.flag k = true
  bulk : ∀ k ∈ e.bulk, ∃ c, negotiate e.mine other.mine = some c ∧ c.flag k = true

theorem End.Sound.of_agreed {e other : End} (h : e.Sound other) {c : Caps}
    (ha : e.agreed = some c) : negotiate e.mine other.mine = some c := by
  have := h.agreed
  rw [ha] at this
  split at this
  · simp at this
  · exact this.symm

theorem exchange_sound {a b : Caps} {s : Ends} (h : Exchange a b s) :
    s.near.mine = a ∧ s.far.mine = b ∧ s.near.Sound s.far ∧ s.far.Sound s.near := by
  induction h with
  | start =>
    refine ⟨rfl, rfl, ⟨rfl, rfl, ?_, ?_⟩, ⟨rfl, rfl, ?_, ?_⟩⟩ <;> simp [End.start]
  | swap _ ih => exact ⟨ih.2.1, ih.1, ih.2.2.2, ih.2.2.1⟩
  | @use _ _ s c k _ ha hk ih =>
    obtain ⟨ma, mb, near, far⟩ := ih
    refine ⟨ma, mb, ⟨near.agreed, ?_, ?_, near.bulk⟩, ⟨far.agreed, far.first, far.rest, far.bulk⟩⟩
    · have := near.first
      rw [List.getElem?_append_left]
      · exact this
      · exact (List.getElem?_eq_some_iff.1 this).1
    · intro i w get
      by_cases lt : i + 1 < s.near.ctrl.length
      · rw [List.getElem?_append_left lt] at get
        exact near.rest i w get
      · rw [List.getElem?_append_right (by omega)] at get
        obtain ⟨_, e⟩ := List.getElem?_eq_some_iff.1 get
        simp only [List.getElem_singleton] at e
        exact ⟨k, c, e.symm, near.of_agreed ha, hk⟩
  | @useBulk _ _ s c k _ ha hk ih =>
    obtain ⟨ma, mb, near, far⟩ := ih
    refine ⟨ma, mb, ⟨near.agreed, near.first, near.rest, ?_⟩,
      ⟨far.agreed, far.first, far.rest, far.bulk⟩⟩
    intro j m
    rcases List.mem_append.1 m with old | new
    · exact near.bulk j old
    · simp only [List.mem_singleton] at new
      subst new
      exact ⟨c, near.of_agreed ha, hk⟩
  | @readDeclaration _ _ s c _ get ih =>
    obtain ⟨ma, mb, near, far⟩ := ih
    have here : s.near.read = 0 ∧ c = s.far.mine := by
      cases r : s.near.read with
      | zero =>
        rw [r, far.first] at get
        simp only [Option.some.injEq, Word.declare.injEq] at get
        exact ⟨rfl, get.symm⟩
      | succ i =>
        rw [r] at get
        obtain ⟨_, _, e, _⟩ := far.rest i _ get
        simp at e
    refine ⟨ma, mb, ⟨?_, near.first, near.rest, near.bulk⟩,
      ⟨far.agreed, far.first, far.rest, far.bulk⟩⟩
    simp [here.2]
  | @readUse _ _ s k _ get ih =>
    obtain ⟨ma, mb, near, far⟩ := ih
    have later : s.near.read ≠ 0 := by
      intro r
      rw [r, far.first] at get
      simp at get
    refine ⟨ma, mb, ⟨?_, near.first, near.rest, near.bulk⟩,
      ⟨far.agreed, far.first, far.rest, far.bulk⟩⟩
    have := near.agreed
    rw [ite_eq_right later] at this
    simpa using this

/-- Once both ends have agreed, they agreed to the same thing. -/
theorem ends_agree {a b c d : Caps} (ha : a.Valid) (hb : b.Valid) {s : Ends}
    (h : Exchange a b s) (hc : s.near.agreed = some c) (hd : s.far.agreed = some d) :
    c = d := by
  obtain ⟨rfl, rfl, near, far⟩ := exchange_sound h
  have := near.of_agreed hc
  rw [same_agreement ha hb, far.of_agreed hd] at this
  exact (Option.some.inj this).symm

/-- A gated CTRL message always finds its reader agreed on that flag, however early its
sender used it: the declaration is ahead of it on the same stream. -/
theorem ctrl_finds_agreement {a b : Caps} (ha : a.Valid) (hb : b.Valid) {s : Ends}
    (h : Exchange a b s) {k : Nat} (next : s.far.ctrl[s.near.read]? = some (.use k)) :
    ∃ c, s.near.agreed = some c ∧ c.flag k = true := by
  obtain ⟨rfl, rfl, near, far⟩ := exchange_sound h
  cases r : s.near.read with
  | zero => rw [r, far.first] at next; simp at next
  | succ i =>
    rw [r] at next
    obtain ⟨j, c, e, settled, on⟩ := far.rest i _ next
    cases e
    refine ⟨c, ?_, on⟩
    have := near.agreed
    rw [r, ite_eq_right (by omega), same_agreement ha hb, settled] at this
    exact this

/-- Channel 8 has no such order: a message can arrive before its reader has agreed to
anything. So a reader must not acknowledge channel 8 until then; the sender's resends
bring the message back. -/
theorem bulk_can_come_early {a b c : Caps} (h : negotiate b a = some c) {k : Nat}
    (on : c.flag k = true) :
    ∃ s, Exchange a b s ∧ s.near.agreed = none ∧ k ∈ s.far.bulk := by
  have read := Exchange.readDeclaration (Exchange.start (a := b) (b := a)) (c := a) rfl
  have used := (read.useBulk k (c := c) h on).swap
  exact ⟨_, used, rfl, by simp [Ends.swap, End.start]⟩

/-- Once the reader has agreed, nothing an honest peer put on channel 8 is refused. -/
theorem bulk_after_agreement {a b c : Caps} (ha : a.Valid) (hb : b.Valid) {s : Ends}
    (h : Exchange a b s) (hc : s.near.agreed = some c) {k : Nat} (sent : k ∈ s.far.bulk) :
    c.flag k = true := by
  obtain ⟨rfl, rfl, near, far⟩ := exchange_sound h
  obtain ⟨d, settled, on⟩ := far.bulk k sent
  have := near.of_agreed hc
  rw [same_agreement ha hb, settled] at this
  exact Option.some.inj this ▸ on

/-! ## Key 17: when silence is owed

The blackout half of `SessionStateMachine` for the host, until it first freezes.
`bySends` is `silenceCountsFromUnansweredSend`, which the host sets from its own
declaration before the client has said anything. -/

structure Silence where
  bySends : Bool
  heardAt : Nat
  /-- The first media send since the last evidence. -/
  owedSince : Option Nat := none

inductive Moment where
  /-- Anything the host takes as proof that the path works both ways. -/
  | evidence (t : Nat)
  | sent (t : Nat)

def Moment.at : Moment → Nat
  | .evidence t | .sent t => t

def Silence.note (s : Silence) : Moment → Silence
  | .evidence t => { s with heardAt := t, owedSince := none }
  | .sent t => { s with owedSince := s.owedSince.or (some t) }

def Silence.since (s : Silence) : Option Nat :=
  if s.bySends then s.owedSince else some s.heardAt

/-- The host is frozen when polled at `now`. -/
def Silence.frozen (s : Silence) (bar now : Nat) : Bool :=
  match s.since with
  | some t => t + bar ≤ now
  | none => false

/-- A host's rule at establishment. -/
def Silence.start (host : Caps) (now : Nat) : Silence :=
  { bySends := host.flag 17, heardAt := now }

theorem note_bySends (l : List Moment) (s : Silence) :
    (l.foldl Silence.note s).bySends = s.bySends := by
  induction l generalizing s with
  | nil => rfl
  | cons m l ih => rw [List.foldl_cons, ih]; cases m <;> rfl

/-- Counting from unanswered sends never freezes a host that counting from the last
evidence would not. So a host may take the rule from its own declaration: a client without
key 17, or one that has not agreed yet, is judged no more harshly. -/
theorem send_rule_never_harsher (l : List Moment) (start bar now : Nat)
    (ordered : l.Pairwise fun x y => x.at ≤ y.at) (after : ∀ m ∈ l, start ≤ m.at)
    (h : (l.foldl Silence.note { bySends := true, heardAt := start }).frozen bar now = true) :
    (l.foldl Silence.note { bySends := false, heardAt := start }).frozen bar now = true := by
  suffices ∀ (s s' : Silence), s.bySends = true → s'.bySends = false →
      s.heardAt = s'.heardAt → (∀ t, s.owedSince = some t → s.heardAt ≤ t) →
      (∀ m ∈ l, s.heardAt ≤ m.at) →
      (l.foldl Silence.note s).frozen bar now = true →
      (l.foldl Silence.note s').frozen bar now = true from
    this { bySends := true, heardAt := start } _ rfl rfl rfl (fun _ e => by simp at e) after h
  clear h after
  induction l with
  | nil =>
    intro s s' on off same le _ fr
    simp only [List.foldl_nil, Silence.frozen, Silence.since, on, off, ite_true] at fr ⊢
    split at fr
    · rename_i t owed
      have := le t owed
      simp only [decide_eq_true_eq] at fr
      simp only [Bool.false_eq_true, ite_false, decide_eq_true_eq]
      omega
    · simp at fr
  | cons m l ih =>
    obtain ⟨first, rest⟩ := List.pairwise_cons.1 ordered
    intro s s' on off same le after
    simp only [List.foldl_cons]
    have mine := after m (by simp)
    cases m with
    | evidence t =>
      exact ih rest _ _ on off rfl (fun _ e => by simp [Silence.note] at e) first
    | sent t =>
      refine ih rest _ _ on off same (fun u e => ?_) fun x mem => after x (by simp [mem])
      cases o : s.owedSince with
      | none => simp [Silence.note, o] at e; exact e ▸ mine
      | some v => simp [Silence.note, o] at e; exact e ▸ le v o

/-- When a client may slow its reports, its host already counts from unanswered sends,
even if the client's declaration has not reached the host. -/
theorem slow_client_has_send_rule {client host c : Caps} {s : Ends}
    (h : Exchange client host s) (hc : s.near.agreed = some c) (slow : c.flag 17 = true)
    (start : Nat) (l : List Moment) :
    (l.foldl Silence.note (Silence.start host start)).bySends = true := by
  obtain ⟨rfl, rfl, near, -⟩ := exchange_sound h
  have e := negotiate_some (near.of_agreed hc)
  rw [e, flag_iff, Bool.and_eq_true] at slow
  rw [note_bySends]
  exact slow.2

/-- Under the send rule a host that has sent nothing since the last evidence never
freezes, however long that lasts. -/
theorem still_host_never_freezes (s : Silence) (rule : s.bySends = true) (t bar now : Nat) :
    (s.note (.evidence t)).frozen bar now = false := by
  simp [Silence.frozen, Silence.since, Silence.note, rule]

/-- Under the other rule it freezes one bar later. Had the host waited for its own
agreement to change rules, a client that agreed first and went quiet would freeze it. -/
theorem evidence_rule_freezes_still_host (s : Silence) (rule : s.bySends = false) (t bar : Nat) :
    (s.note (.evidence t)).frozen bar (t + bar) = true := by
  simp [Silence.frozen, Silence.since, Silence.note, rule]

/-- The limit of the send rule: a send after a quiet spell, answered `delay` later,
freezes the host first exactly when `delay` reaches the bar. The delay is a round trip
plus however long the client waits to answer. -/
theorem answer_must_beat_the_bar (s : Silence) (rule : s.bySends = true)
    (t sent bar delay : Nat) :
    ((s.note (.evidence t)).note (.sent sent)).frozen bar (sent + delay) = true ↔
      bar ≤ delay := by
  simp [Silence.frozen, Silence.since, Silence.note, rule]

end Lyte
