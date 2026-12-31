/-!
# Asking for repairs, and for keyframes

`ClientNackPolicy` and the timer of `ClientIdrRecovery`, both in
`Client/Sources/LyteClientSession/`, and the rule by which the host's `Session` ignores a
keyframe request it has already answered.

The policy keeps a book for each frame, and no book reads another, so this follows one
frame. Left out are the limit of 128 books, more than the frames an assembler tracks, and
the counters. A range of lost frames asks for one keyframe between them; here each frame is
a range of its own.
-/

namespace Lyte.Repair

structure Config where
  /-- `staleBudgetMicroseconds`. -/
  budget : Nat
  /-- `repairDeadlineMicroseconds`. -/
  deadline : Nat

inductive Fate
  | pending
  | decoded
  | gone
  deriving Repr, DecidableEq, Inhabited

structure Book where
  asked : List Nat := []
  /-- When the first repair was asked for. -/
  first : Option Nat := none
  tooLate : Bool := false
  fate : Fate := .pending
  touched : Nat
  deriving Repr, DecidableEq, Inhabited

inductive In
  /-- The shards presumed lost, the frame's parity and age, and the round trip. -/
  | missing (shards : List Nat) (parity age rtt now : Nat)
  /-- `shouldDeferFecImpossible`. -/
  | impossible (now : Nat)
  | repaired (now : Nat)
  | decoded (now : Nat)
  | gone (now : Nat)
  | refused (now : Nat)
  | beat (now : Nat)
  deriving Repr

inductive Out
  | nack (shards : List Nat)
  /-- The frame joins the recovery episode, which asks for a keyframe. -/
  | keyframe
  deriving Repr, DecidableEq

/-- `ask`. -/
def Book.ask (cfg : Config) (b : Book) (shards : List Nat) (parity age rtt now : Nat) :
    Book × List Out :=
  let b := { b with touched := now }
  if b.fate ≠ .pending || b.tooLate || shards.length ≤ parity then (b, [])
  else if cfg.budget ≤ age + min rtt cfg.budget then
    (if b.asked = [] then { b with tooLate := true } else b, [])
  else
    let fresh := shards.filter (!b.asked.contains ·)
    if fresh = [] then (b, [])
    else ({ b with asked := b.asked ++ fresh, first := some (b.first.getD now) }, [.nack fresh])

def Book.waiting (cfg : Config) (b : Book) (now : Nat) : Bool :=
  b.fate = .pending && !b.tooLate && b.first.any fun t => now < t + cfg.deadline

def step (cfg : Config) (book : Option Book) : In → Option Book × List Out
  | .missing shards parity age rtt now =>
    let r := (book.getD { touched := now }).ask cfg shards parity age rtt now
    (some r.1, r.2)
  | .impossible now =>
    (book, if book.any (·.waiting cfg now) then [] else [.keyframe])
  | .repaired now => (book.map fun b => { b with touched := now }, [])
  | .decoded now =>
    (book.map fun b => if b.fate = .pending then { b with fate := .decoded, touched := now } else b,
      [])
  | .gone now =>
    match book with
    | none => (none, [.keyframe])
    | some b =>
      if b.fate = .pending then (some { b with fate := .gone, touched := now }, [.keyframe])
      else (some b, [])
  | .refused now =>
    match book with
    | none => (none, [])
    | some b =>
      if b.fate = .pending ∧ b.asked ≠ [] then
        (some { b with fate := .gone, touched := now }, [.keyframe])
      else (some b, [])
  | .beat now =>
    match book with
    | none => (none, [])
    | some b =>
      let over := b.fate = .pending && b.first.any fun t => t + cfg.deadline ≤ now
      let b := if over then { b with fate := .gone, touched := now } else b
      (if b.fate ≠ .pending && b.touched + cfg.deadline * 2 ≤ now then none else some b,
        if over then [.keyframe] else [])

def run (cfg : Config) : Option Book → List In → Option Book × List Out
  | b, [] => (b, [])
  | b, i :: rest =>
    let one := step cfg b i
    let more := run cfg one.1 rest
    (more.1, one.2 ++ more.2)

/-! ## Every ask ends -/

theorem step_waiting (cfg : Config) {b : Book} {t : Nat} (p : b.fate = .pending)
    (f : b.first = some t) (i : In) :
    (∃ now, i = .decoded now) ∨ .keyframe ∈ (step cfg (some b) i).2 ∨
      ∃ b', (step cfg (some b) i).1 = some b' ∧ b'.fate = .pending ∧ b'.first = some t ∧
        ∀ now, i = .beat now → now < t + cfg.deadline := by
  cases i with
  | missing shards parity age rtt now =>
    refine .inr (.inr ⟨_, rfl, ?_, ?_, by simp⟩) <;>
      simp only [Book.ask, Option.getD_some] <;> (repeat' split) <;> simp_all
  | impossible now => exact .inr (.inr ⟨b, rfl, p, f, by simp⟩)
  | repaired now => exact .inr (.inr ⟨_, rfl, p, f, by simp⟩)
  | decoded now => exact .inl ⟨now, rfl⟩
  | gone now => simp [step, p]
  | refused now =>
    by_cases a : b.asked = []
    · exact .inr (.inr ⟨b, by simp [step, a], p, f, by simp⟩)
    · simp [step, p, a]
  | beat now =>
    by_cases o : t + cfg.deadline ≤ now
    · simp [step, p, f, o]
    · refine .inr (.inr ⟨b, by simp [step, p, f, o], p, f, fun n e => ?_⟩)
      cases e; omega

/-- However the answer goes missing: once a repair has been asked for, at `t`, then by the
first beat `deadline` later the frame has decoded or a keyframe has been asked for. -/
theorem every_ask_ends (cfg : Config) {b : Book} {t now : Nat} (p : b.fate = .pending)
    (f : b.first = some t) (late : t + cfg.deadline ≤ now) (inputs : List In)
    (beat : .beat now ∈ inputs) :
    (∃ at_, .decoded at_ ∈ inputs) ∨ .keyframe ∈ (run cfg (some b) inputs).2 := by
  induction inputs generalizing b with
  | nil => cases beat
  | cons i rest ih =>
    rcases step_waiting cfg p f i with ⟨n, rfl⟩ | k | ⟨b', e, p', f', young⟩
    · exact .inl ⟨n, by simp⟩
    · exact .inr (List.mem_append_left _ k)
    · rcases List.mem_cons.1 beat with rfl | m
      · have := young now rfl; omega
      · rcases ih p' f' m with ⟨n, d⟩ | k
        · exact .inl ⟨n, by simp [d]⟩
        · refine .inr (List.mem_append_right _ ?_)
          rw [e]; exact k

/-- When parity cannot save a frame, a keyframe is asked for at once, unless a repair is
awaited, and then `every_ask_ends`. -/
theorem impossible_is_answered (cfg : Config) (book : Option Book) (now : Nat) :
    (step cfg book (.impossible now)).2 = [.keyframe] ∨
      ∃ b t, book = some b ∧ b.fate = .pending ∧ b.first = some t ∧ now < t + cfg.deadline := by
  cases book with
  | none => exact .inl rfl
  | some b =>
    by_cases w : b.waiting cfg now = true
    · right
      simp only [Book.waiting, Bool.and_eq_true, decide_eq_true_eq] at w
      obtain ⟨⟨p, _⟩, a⟩ := w
      cases f : b.first with
      | none => simp [f] at a
      | some t => exact ⟨b, t, rfl, p, f, by simpa [f] using a⟩
    · left; simp [step, w]

/-! ## No shard is asked for twice -/

def nacked (outs : List Out) : List Nat :=
  outs.flatMap fun | .nack s => s | .keyframe => []

/-- The book is never dropped; only a settled one is, two deadlines after its last use. -/
def Kept (cfg : Config) : Option Book → List In → Prop
  | b, [] => b ≠ none
  | b, i :: rest => b ≠ none ∧ Kept cfg (step cfg b i).1 rest

theorem step_nacks (cfg : Config) (b b' : Book) (i : In) (e : (step cfg (some b) i).1 = some b') :
    b'.asked = b.asked ++ nacked (step cfg (some b) i).2 ∧
      ∀ s ∈ nacked (step cfg (some b) i).2, s ∉ b.asked := by
  cases i with
  | missing shards parity age rtt now =>
    simp only [step, Option.getD_some, Option.some.injEq] at e ⊢
    subst e
    unfold Book.ask
    dsimp only
    (repeat' split) <;> simp [nacked]
  | impossible now =>
    cases e
    by_cases w : b.waiting cfg now = true <;> simp [step, w, nacked]
  | repaired now => cases e; simp [step, nacked]
  | decoded now =>
    simp only [step, Option.map_some, Option.some.injEq] at e
    subst e; split <;> simp [step, nacked]
  | gone now =>
    by_cases p : b.fate = .pending <;> simp only [step, p, ↓reduceIte, Option.some.injEq] at e ⊢ <;>
      subst e <;> simp [nacked]
  | refused now =>
    by_cases a : b.asked = []
    · simp [step, a] at e ⊢; subst e; simp [nacked, a]
    · by_cases p : b.fate = .pending <;> simp [step, a, p] at e ⊢ <;> subst e <;> simp [nacked]
  | beat now =>
    have quiet : nacked (step cfg (some b) (.beat now)).2 = [] := by
      simp only [step]; split <;> simp [nacked]
    refine ⟨?_, by simp [quiet]⟩
    rw [quiet, List.append_nil]
    simp only [step] at e
    split at e
    · simp at e; rw [← e.2]
    · split at e
      · cases e
      · rw [Option.some.injEq] at e; rw [e]

theorem step_distinct (cfg : Config) (b : Option Book) (i : In)
    (h : ∀ s p a r n, i = .missing s p a r n → s.Nodup) :
    (nacked (step cfg b i).2).Nodup := by
  cases i with
  | missing shards parity age rtt now =>
    have := h _ _ _ _ _ rfl
    simp only [step, Book.ask]
    (repeat' split) <;> simp [nacked]
    exact this.filter _
  | impossible now => simp only [step]; split <;> simp [nacked]
  | repaired now => simp [step, nacked]
  | decoded now => simp [step, nacked]
  | gone now => cases b <;> simp only [step] <;> (try split) <;> simp [nacked]
  | refused now => cases b <;> simp only [step] <;> (try split) <;> simp [nacked]
  | beat now => cases b <;> simp only [step] <;> (try split) <;> simp [nacked]

/-- While its book is kept, a frame asks for each of its shards at most once, so for at most
255 in all: no loop of asking and refusing can run on. -/
theorem asked_once (cfg : Config) (inputs : List In) : ∀ b : Book, b.asked.Nodup →
    (∀ s p a r n, .missing s p a r n ∈ inputs → s.Nodup) → Kept cfg (some b) inputs →
    (b.asked ++ nacked (run cfg (some b) inputs).2).Nodup := by
  induction inputs with
  | nil => intro b h _ _; simpa [run, nacked] using h
  | cons i rest ih =>
    intro b h d kept
    have kept := kept.2
    cases e : (step cfg (some b) i).1 with
    | none => rw [e] at kept; cases rest <;> simp [Kept] at kept
    | some b' =>
      obtain ⟨asked, new⟩ := step_nacks cfg b b' i e
      have one := step_distinct cfg (some b) i fun s p a r n e => d s p a r n (by simp [e])
      have h' : b'.asked.Nodup := by
        rw [asked]
        exact List.nodup_append.2 ⟨h, one, fun x hx y hy e => new y hy (e ▸ hx)⟩
      have := ih b' h' (fun s p a r n m => d s p a r n (by simp [m])) (e ▸ kept)
      rw [asked] at this
      simpa [run, e, nacked, List.append_assoc] using this

/-! ## Asking again until a keyframe comes -/

/-- `requestDue` for an open episode: when the last request went, and whether one goes now. -/
def due (retry : Nat) (last : Option Nat) (now : Nat) : Bool :=
  match last with
  | none => true
  | some s => s + retry ≤ now

/-- The host's rule: it ignores a request for a frame before its newest keyframe while that
keyframe, offered at `offered`, may still be on its way. -/
def ignores (inFlight newest offered frame now : Nat) : Bool :=
  frame < newest && now < offered + inFlight

/-- A keyframe lost on the way is asked for again, and the host hears it: of three requests
in a row for the same damage, sent `retry` apart and each at most `inFlight` on the way, the
host cannot ignore all three on account of one keyframe. -/
theorem third_request_is_heard {retry newest offered frame s₁ s₂ s₃ a₁ a₂ a₃ : Nat}
    (second : due retry (some s₁) s₂ = true) (third : due retry (some s₂) s₃ = true)
    (_ : s₂ ≤ a₂) (forward : s₃ ≤ a₃) (swift : a₁ ≤ s₁ + retry)
    (seen : offered ≤ a₁) : ignores retry newest offered frame a₁ = true →
      ignores retry newest offered frame a₂ = true →
      ignores retry newest offered frame a₃ = false := by
  simp only [due, ignores, decide_eq_true_eq, Bool.and_eq_true, Bool.and_eq_false_iff,
    decide_eq_false_iff_not] at *
  omega

/-- The host ignores a request only on account of a keyframe that answers it: one numbered
after the damage, so showing it ends the episode. -/
theorem ignored_is_answered {inFlight newest offered frame now : Nat}
    (h : ignores inFlight newest offered frame now = true) :
    frame < newest ∧ now < offered + inFlight := by
  simpa [ignores] using h

end Lyte.Repair
