/-!
# Counting what was lost

How a lost datagram is told from a late one: `SeqGapTracker` in `Client/Sources/LyteClientCore/`,
which counts the datagrams missing from a channel, and `absorbChannelLedgers` in the host's
`RateEstimator`, which adds up the changes in that count over the last second.

Datagrams are numbered without wrapping here; the client compares 16-bit numbers, which agree
with these while the two are fewer than 32,768 apart. The totals in a report do wrap, at 32 bits.
-/

namespace Lyte.Ledger

/-! ### The client -/

/-- `SeqGapTracker.windowSize`. -/
def reach : Nat := 4096

structure Tracker where
  /-- The lowest and highest numbers seen. -/
  ends : Option (Nat × Nat) := none
  seen : List Nat := []
  /-- Arrivals, duplicates left out. -/
  received : Nat := 0
  gaps : Nat := 0
  filled : Nat := 0
  deriving DecidableEq, Repr

/-- `datagramsMissing`. -/
def Tracker.missing (t : Tracker) : Nat := t.gaps - t.filled

/-- `record`. -/
def Tracker.record (t : Tracker) (n : Nat) : Tracker :=
  match t.ends with
  | none => { t with ends := some (n, n), seen := [n], received := t.received + 1 }
  | some (lo, hi) =>
    if hi < n then
      { t with ends := some (lo, n), seen := n :: t.seen, received := t.received + 1,
               gaps := t.gaps + (n - hi - 1) }
    else if n + reach ≤ hi then { t with received := t.received + 1 }
    else if n ∈ t.seen then t
    else if n < lo then
      { t with ends := some (n, hi), seen := n :: t.seen, received := t.received + 1,
               gaps := t.gaps + (lo - n - 1) }
    else { t with seen := n :: t.seen, received := t.received + 1, filled := t.filled + 1 }

/-- The client after these arrivals, oldest first. -/
def track (l : List Nat) : Tracker := l.foldl Tracker.record {}

/-- The numbers between the lowest and highest seen that the client has not seen. -/
def Tracker.holes (t : Tracker) : List Nat :=
  match t.ends with
  | none => []
  | some (lo, hi) => (List.range' lo (hi + 1 - lo)).filter (· ∉ t.seen)

/-! ### The host -/

structure Sample where
  time : Nat
  missing : Int
  received : Int
  deriving DecidableEq, Repr

/-- What a report says of a channel: `received` and `missing`. -/
abbrev Totals := BitVec 32 × BitVec 32

structure Host where
  last : Option Totals := none
  window : List Sample := []

/-- `lossWindowNS`. -/
def second : Nat := 1000000000

/-- `Int32(bitPattern: a &- b)`. -/
def diff (a b : BitVec 32) : Int := (a - b).toInt

/-- `expireWindows`, then `absorbChannelLedgers`. -/
def Host.ingest (h : Host) (now : Nat) (r : Totals) : Host :=
  let window := h.window.filter (now ≤ ·.time + second)
  match h.last with
  | none => { last := some r, window }
  | some old =>
    let received := diff r.1 old.1
    let missing := diff r.2 old.2
    if received < 0 then { h with window }
    else if missing < -received ∨ (missing = 0 ∧ received = 0) then { last := some r, window }
    else { last := some r, window := ⟨now, missing, received⟩ :: window }

/-- The datagrams counted as lost in the last second. -/
def Host.lost (h : Host) : Nat := (h.window.map Sample.missing).sum.toNat

/-- The datagrams counted at all: what `lost` is a fraction of. -/
def Host.counted (h : Host) : Nat := h.lost + (h.window.map Sample.received).sum.toNat

/-! ### The two together -/

/-- The report the client makes after its first `k` arrivals. -/
def report (l : List Nat) (k : Nat) : Totals :=
  (BitVec.ofNat 32 (track (l.take k)).received, BitVec.ofNat 32 (track (l.take k)).missing)

/-- The reports the host has heard, newest arrival first: when each came, and how many
arrivals the client had seen when it made it. Any may be missing, repeated, or out of order. -/
abbrev Heard := List (Nat × Nat)

def host (l : List Nat) : Heard → Host
  | [] => {}
  | (now, k) :: rest => (host l rest).ingest now (report l k)

/-- The newest report heard, whenever it came. -/
def newest : Heard → Nat
  | [] => 0
  | (_, k) :: rest => max k (newest rest)

/-- Where the last second opens: the newest report heard before it, or the first ever heard. -/
def opening (now : Nat) : Heard → Nat
  | [] => 0
  | [(_, k)] => k
  | (t, k) :: r :: rest =>
    if now ≤ t + second then opening now (r :: rest) else newest ((t, k) :: r :: rest)

/-- The host's clock does not run backward. -/
def Timed : Heard → Prop
  | [] => True
  | (t, _) :: rest => (∀ r ∈ rest, r.1 ≤ t) ∧ Timed rest

/-- No report's totals are 2^31 or more from those of the newest heard before it. -/
def Near (l : List Nat) : Heard → Prop
  | [] => True
  | (_, k) :: rest => (rest ≠ [] →
      let new := track (l.take k)
      let old := track (l.take (newest rest))
      new.received < old.received + 2 ^ 31 ∧ old.received < new.received + 2 ^ 31 ∧
      new.missing < old.missing + 2 ^ 31 ∧ old.missing < new.missing + 2 ^ 31) ∧ Near l rest

/-! ### Proofs: the client -/

/-- What is seen and what is not add up. -/
theorem seen_and_not {a b : List Nat} (ha : a.Nodup) (hb : b.Nodup) (h : a ⊆ b) :
    a.length + (b.filter (· ∉ a)).length = b.length := by
  have split := List.length_eq_countP_add_countP (fun y => decide (y ∈ a)) (l := b)
  simp only [List.countP_eq_length_filter, decide_eq_true_eq] at split
  have : (b.filter (· ∈ a)).length = a.length := by
    apply List.Perm.length_eq
    rw [List.perm_ext_iff_of_nodup (hb.sublist List.filter_sublist) ha]
    intro x
    simp only [List.mem_filter, decide_eq_true_eq]
    exact ⟨fun hx => hx.2, fun hx => ⟨h hx, hx⟩⟩
  omega

/-- What holds of the client at every moment. -/
def Ok (t : Tracker) : Prop :=
  match t.ends with
  | none => t.seen = [] ∧ t.gaps = 0 ∧ t.filled = 0
  | some (lo, hi) =>
    t.seen.Nodup ∧ (∀ x ∈ t.seen, lo ≤ x ∧ x ≤ hi) ∧ lo ∈ t.seen ∧ hi ∈ t.seen ∧
    t.filled ≤ t.gaps ∧ t.gaps + t.seen.length = hi + 1 - lo + t.filled

theorem span_nodup (lo n : Nat) : (List.range' lo n).Nodup := List.nodup_range' 1

theorem seen_fits {lo hi : Nat} {seen : List Nat} (nd : seen.Nodup)
    (within : ∀ x ∈ seen, lo ≤ x ∧ x ≤ hi) : seen.length ≤ hi + 1 - lo := by
  have := nd.length_le_of_subset (l₂ := List.range' lo (hi + 1 - lo)) (fun x hx => by
    have := within x hx
    simp only [List.mem_range'_1]; omega)
  simpa using this

theorem Ok.record {t : Tracker} (ok : Ok t) (n : Nat) : Ok (t.record n) := by
  unfold Tracker.record
  split
  · rename_i none
    simp only [Ok, none] at ok
    simp [Ok, ok]
  · rename_i lo hi ends
    simp only [Ok, ends] at ok
    obtain ⟨nd, within, low, high, le, sum⟩ := ok
    have lowHigh := within lo low
    split
    · rename_i ahead
      refine ⟨List.nodup_cons.2 ⟨fun m => ?_, nd⟩, ?_, ?_, ?_, ?_, ?_⟩
      · have := within n m; omega
      · intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · omega
        · have := within x hx; omega
      · simp [low]
      · simp
      · simp only; omega
      · simp only [List.length_cons]; omega
    · split
      · simp only [Ok, ends]
        exact ⟨nd, within, low, high, le, sum⟩
      · split
        · simp only [Ok, ends]
          exact ⟨nd, within, low, high, le, sum⟩
        · rename_i behind near new
          split
          · rename_i before
            refine ⟨List.nodup_cons.2 ⟨new, nd⟩, ?_, ?_, ?_, ?_, ?_⟩
            · intro x hx
              rcases List.mem_cons.1 hx with rfl | hx
              · omega
              · have := within x hx; omega
            · simp
            · simp [high]
            · simp only; omega
            · simp only [List.length_cons]; omega
          · have nd' : (n :: t.seen).Nodup := List.nodup_cons.2 ⟨new, nd⟩
            have within' : ∀ x ∈ n :: t.seen, lo ≤ x ∧ x ≤ hi := by
              intro x hx
              rcases List.mem_cons.1 hx with rfl | hx
              · omega
              · exact within x hx
            have fits := seen_fits nd' within'
            simp only [List.length_cons] at fits
            simp only [Ok, ends]
            refine ⟨nd', within', by simp [low], by simp [high], by omega, ?_⟩
            simp only [List.length_cons]; omega

theorem foldl_ok (l : List Nat) {t : Tracker} (ok : Ok t) : Ok (l.foldl Tracker.record t) := by
  induction l generalizing t with
  | nil => exact ok
  | cons n l ih => exact ih (ok.record n)

theorem track_ok (l : List Nat) : Ok (track l) := foldl_ok l (by simp [Ok])

theorem Ok.missing_eq {t : Tracker} (ok : Ok t) : t.missing = t.holes.length := by
  unfold Tracker.holes Tracker.missing
  split
  · rename_i none
    simp only [Ok, none] at ok
    simp [ok]
  · rename_i lo hi ends
    simp only [Ok, ends] at ok
    obtain ⟨nd, within, low, high, le, sum⟩ := ok
    have := seen_and_not nd (span_nodup lo (hi + 1 - lo)) (fun x hx => by
      have := within x hx
      simp only [List.mem_range'_1]; omega)
    simp only [List.length_range'] at this
    omega

/-- However datagrams arrive, `missing` is the number of holes: the datagrams between the
lowest and highest seen that the client has not seen. -/
theorem missing_is_holes (l : List Nat) : (track l).missing = (track l).holes.length :=
  (track_ok l).missing_eq

theorem seen_stays {t : Tracker} {m : Nat} (h : m ∈ t.seen) (ends : t.ends ≠ none) (n : Nat) :
    m ∈ (t.record n).seen ∧ (t.record n).ends ≠ none := by
  unfold Tracker.record
  split
  · contradiction
  · repeat' split
    all_goals simp_all

theorem foldl_seen (l : List Nat) {t : Tracker} {m : Nat} (h : m ∈ t.seen)
    (ends : t.ends ≠ none) : m ∈ (l.foldl Tracker.record t).seen := by
  induction l generalizing t with
  | nil => exact h
  | cons n l ih => exact ih (seen_stays h ends n).1 (seen_stays h ends n).2

/-- Datagram `n` arrives among `l`, fewer than 4096 behind the highest seen by then. -/
def InTime (n : Nat) (l : List Nat) : Prop :=
  ∃ a b, l = a ++ n :: b ∧ ∀ lo hi, (track a).ends = some (lo, hi) → hi < n + reach

/-- However late, a datagram that arrived in time is no hole. -/
theorem arrived_is_no_hole {n : Nat} {l : List Nat} (h : InTime n l) : n ∉ (track l).holes := by
  obtain ⟨a, b, rfl, near⟩ := h
  have here : n ∈ ((track a).record n).seen ∧ ((track a).record n).ends ≠ none := by
    unfold Tracker.record
    split
    · simp
    · rename_i lo hi ends
      have := near lo hi ends
      split
      · simp
      · split
        · omega
        · split
          · rename_i m; exact ⟨m, by simp [ends]⟩
          · split <;> simp [ends]
  have seen : n ∈ (track (a ++ n :: b)).seen := by
    simp only [track, List.foldl_append, List.foldl_cons]
    exact foldl_seen b here.1 here.2
  unfold Tracker.holes
  split
  · simp
  · simp [seen]

theorem record_step (t : Tracker) (n : Nat) :
    t.record n = t ∨ (t.received < (t.record n).received ∧
      t.missing + t.received ≤ (t.record n).missing + (t.record n).received) := by
  unfold Tracker.record Tracker.missing
  split
  · right; simp only; omega
  · repeat' split
    all_goals first
      | (left; rfl)
      | (right; simp only; omega)

theorem foldl_step (l : List Nat) (t : Tracker) :
    l.foldl Tracker.record t = t ∨ (t.received < (l.foldl Tracker.record t).received ∧
      t.missing + t.received ≤
        (l.foldl Tracker.record t).missing + (l.foldl Tracker.record t).received) := by
  induction l generalizing t with
  | nil => left; rfl
  | cons n l ih =>
    simp only [List.foldl_cons]
    rcases record_step t n with h | h
    · rw [h]; exact ih t
    · rcases ih (t.record n) with h' | h'
      · rw [h']; right; exact h
      · right; omega

/-- A later report repeats an earlier one or has more arrivals in it, and its `missing` has
fallen by no more than those arrivals: no honest report is refused. -/
theorem refund_has_arrivals (l : List Nat) {i j : Nat} (h : i ≤ j) :
    track (l.take j) = track (l.take i) ∨
    ((track (l.take i)).received < (track (l.take j)).received ∧
      (track (l.take i)).missing + (track (l.take i)).received ≤
        (track (l.take j)).missing + (track (l.take j)).received) := by
  have : l.take j = l.take i ++ (l.drop i).take (j - i) := by
    rw [← List.take_add]; congr 1; omega
  have step := foldl_step ((l.drop i).take (j - i)) (track (l.take i))
  rw [this]
  simpa only [track, List.foldl_append] using step

/-! ### Proofs: the host -/

theorem diff_ofNat {a b : Nat} (up : a < b + 2 ^ 31) (down : b < a + 2 ^ 31) :
    diff (BitVec.ofNat 32 a) (BitVec.ofNat 32 b) = (a : Int) - b := by
  unfold diff
  rw [BitVec.toInt_sub, BitVec.toInt_eq_toNat_bmod, BitVec.toInt_eq_toNat_bmod,
    Int.sub_bmod_bmod, Int.bmod_sub_bmod, BitVec.toNat_ofNat, BitVec.toNat_ofNat]
  simp only [Int.bmod_def]
  omega

def sums (now : Nat) (w : List Sample) : Int × Int :=
  let w := w.filter (now ≤ ·.time + second)
  ((w.map Sample.missing).sum, (w.map Sample.received).sum)

theorem sums_cons (now : Nat) (s : Sample) (w : List Sample) (h : now ≤ s.time + second) :
    sums now (s :: w) = (s.missing + (sums now w).1, s.received + (sums now w).2) := by
  simp [sums, h]

theorem sums_filter {now t : Nat} (h : t ≤ now) (w : List Sample) :
    sums now (w.filter (t ≤ ·.time + second)) = sums now w := by
  have : (fun s : Sample => decide (now ≤ s.time + second) && decide (t ≤ s.time + second)) =
      fun s => decide (now ≤ s.time + second) := by
    funext s
    by_cases h' : now ≤ s.time + second
    · have : t ≤ s.time + second := by omega
      simp [h', this]
    · simp [h']
  simp only [sums, List.filter_filter, this]

theorem sums_old {now : Nat} {w : List Sample} (h : ∀ s ∈ w, s.time + second < now) :
    sums now w = (0, 0) := by
  have : w.filter (now ≤ ·.time + second) = [] := by
    rw [List.filter_eq_nil_iff]
    intro s hs
    have := h s hs
    simp only [decide_eq_true_eq]; omega
  simp [sums, this]

theorem sample_times (l : List Nat) (h : Heard) :
    ∀ s ∈ (host l h).window, ∃ r ∈ h, s.time = r.1 := by
  induction h with
  | nil => simp [host]
  | cons r rest ih =>
    obtain ⟨t, k⟩ := r
    have old : ∀ s ∈ (host l rest).window.filter (t ≤ ·.time + second),
        ∃ r ∈ (t, k) :: rest, s.time = r.1 := fun s hs => by
      obtain ⟨r, hr, e⟩ := ih s (List.mem_filter.1 hs).1
      exact ⟨r, List.mem_cons_of_mem _ hr, e⟩
    simp only [host, Host.ingest]
    split
    · exact old
    · split
      · exact old
      · split
        · exact old
        · intro s hs
          rcases List.mem_cons.1 hs with rfl | hs
          · exact ⟨(t, k), by simp, rfl⟩
          · exact old s hs

theorem host_sums (l : List Nat) (h : Heard) (ne : h ≠ []) (timed : Timed h) (near : Near l h) :
    (host l h).last = some (report l (newest h)) ∧
    ∀ now, (∀ r ∈ h, r.1 ≤ now) → sums now (host l h).window =
      (((track (l.take (newest h))).missing : Int) - (track (l.take (opening now h))).missing,
       ((track (l.take (newest h))).received : Int) - (track (l.take (opening now h))).received) := by
  induction h with
  | nil => contradiction
  | cons r rest ih =>
    obtain ⟨t, k⟩ := r
    cases rest with
    | nil => simp [host, Host.ingest, newest, opening, sums]
    | cons r' rest' =>
      obtain ⟨last, ih⟩ := ih (by simp) timed.2 near.2
      have near := near.1 (by simp)
      have times := timed.1
      have stamps := sample_times l (r' :: rest')
      generalize hrest : r' :: rest' = rest at *
      have open_eq : ∀ now, opening now ((t, k) :: rest) =
          if now ≤ t + second then opening now rest else newest ((t, k) :: rest) := by
        intro now; rw [← hrest]; rfl
      simp only at near
      generalize hm : newest rest = m at *
      have dr := diff_ofNat near.1 near.2.1
      have dm := diff_ofNat near.2.2.1 near.2.2.2
      have top : newest ((t, k) :: rest) = max k m := by simp [newest, hm]
      have old : ∀ now, (∀ r ∈ (t, k) :: rest, r.1 ≤ now) → ¬ now ≤ t + second →
          ∀ s ∈ (host l ((t, k) :: rest)).window, s.time + second < now := by
        intro now _ late s hs
        obtain ⟨r, hr, e⟩ := sample_times l _ s hs
        rcases List.mem_cons.1 hr with rfl | hr
        · simp only at e; omega
        · have := times r hr; omega
      -- It is enough to follow the samples while the newest is inside the second.
      suffices key : (host l ((t, k) :: rest)).last = some (report l (max k m)) ∧
          ∀ now, t ≤ now → now ≤ t + second →
            sums now (host l ((t, k) :: rest)).window =
              (((track (l.take (max k m))).missing : Int) - (track (l.take m)).missing
                  + (sums now (host l rest).window).1,
               ((track (l.take (max k m))).received : Int) - (track (l.take m)).received
                  + (sums now (host l rest).window).2) by
        refine ⟨by rw [top]; exact key.1, fun now all => ?_⟩
        rw [top, open_eq]
        have tnow := all (t, k) (by simp)
        by_cases inside : now ≤ t + second
        · rw [key.2 now tnow inside, ite_eq_left inside,
            ih now (fun r hr => all r (List.mem_cons_of_mem _ hr))]
          simp only [Prod.mk.injEq]; omega
        · rw [sums_old (old now all inside), ite_eq_right inside, top]
          simp
      simp only [host, Host.ingest, last, report] at *
      simp only [dr, dm]
      rcases Nat.le_total k m with behind | ahead
      · rw [Nat.max_eq_right behind]
        rcases refund_has_arrivals l behind with same | ⟨more, _⟩
        · rw [same]
          refine ⟨by simp, fun now h1 h2 => ?_⟩
          simp [sums_filter h1]
        · rw [ite_eq_left (by omega)]
          refine ⟨by simp, fun now h1 h2 => ?_⟩
          simp [sums_filter h1]
      · rw [Nat.max_eq_left ahead]
        rcases refund_has_arrivals l ahead with same | ⟨more, fair⟩
        · rw [same]
          refine ⟨by simp, fun now h1 h2 => ?_⟩
          simp [sums_filter h1]
        · rw [ite_eq_right (by omega), ite_eq_right (by omega)]
          refine ⟨by simp, fun now h1 h2 => ?_⟩
          rw [sums_cons _ _ _ h2, sums_filter h1]

/-- When a report comes, what the host counts as lost in the last second is the holes in the
newest report it has heard, less the holes there were where the second opened. -/
theorem lost_is_new_holes (l : List Nat) (now k : Nat) (rest : Heard)
    (timed : Timed ((now, k) :: rest)) (near : Near l ((now, k) :: rest)) :
    (host l ((now, k) :: rest)).lost =
      (track (l.take (newest ((now, k) :: rest)))).holes.length -
      (track (l.take (opening now ((now, k) :: rest)))).holes.length := by
  have all : ∀ r ∈ (now, k) :: rest, r.1 ≤ now := fun r hr => by
    rcases List.mem_cons.1 hr with rfl | hr
    · exact Nat.le_refl _
    · exact timed.1 r hr
  have key := (host_sums l _ (by simp) timed near).2 now all
  have whole : (host l ((now, k) :: rest)).window.filter (now ≤ ·.time + second) =
      (host l ((now, k) :: rest)).window := by
    rw [List.filter_eq_self]
    simp only [host, Host.ingest]
    intro s
    split
    · exact fun hs => (List.mem_filter.1 hs).2
    · split
      · exact fun hs => (List.mem_filter.1 hs).2
      · split
        · exact fun hs => (List.mem_filter.1 hs).2
        · intro hs
          rcases List.mem_cons.1 hs with rfl | hs
          · simp
          · exact (List.mem_filter.1 hs).2
  simp only [sums, whole, Prod.mk.injEq] at key
  rw [Host.lost, key.1, missing_is_holes, missing_is_holes]
  omega

theorem holes_nodup (t : Tracker) : t.holes.Nodup := by
  unfold Tracker.holes
  split
  · simp
  · exact (span_nodup _ _).sublist List.filter_sublist

theorem apart {a b : List Nat} (ha : a.Nodup) (hb : b.Nodup) :
    a.length - b.length = (a.filter (· ∉ b)).length - (b.filter (· ∉ a)).length := by
  have sa := List.length_eq_countP_add_countP (fun y => decide (y ∈ b)) (l := a)
  have sb := List.length_eq_countP_add_countP (fun y => decide (y ∈ a)) (l := b)
  simp only [List.countP_eq_length_filter, decide_eq_true_eq] at sa sb
  have : (a.filter (· ∈ b)).length = (b.filter (· ∈ a)).length := by
    apply List.Perm.length_eq
    rw [List.perm_ext_iff_of_nodup (ha.sublist List.filter_sublist)
      (hb.sublist List.filter_sublist)]
    intro x
    simp only [List.mem_filter, decide_eq_true_eq]
    exact And.comm
  omega

/-- **A late datagram is not a lost one.** Datagrams and reports may be lost, repeated, and
reordered. When a report comes, the host counts `fresh.length - landed.length` as lost: `fresh`
are the holes that opened in the last second, `landed` those open before it and filled since.
A datagram that had arrived in time by the newest report is not among `fresh`, and can only
lower the count. -/
theorem late_is_not_lost (l : List Nat) (now k : Nat) (rest : Heard)
    (timed : Timed ((now, k) :: rest)) (near : Near l ((now, k) :: rest)) :
    ∃ fresh landed : List Nat,
      (host l ((now, k) :: rest)).lost = fresh.length - landed.length ∧
      fresh.Nodup ∧
      (∀ n ∈ fresh, n ∈ (track (l.take (newest ((now, k) :: rest)))).holes) ∧
      (∀ n ∈ landed, n ∈ (track (l.take (opening now ((now, k) :: rest)))).holes ∧
        n ∉ (track (l.take (newest ((now, k) :: rest)))).holes) ∧
      ∀ n, InTime n (l.take (newest ((now, k) :: rest))) → n ∉ fresh := by
  generalize hnew : track (l.take (newest ((now, k) :: rest))) = new
  generalize hold : track (l.take (opening now ((now, k) :: rest))) = old
  refine ⟨new.holes.filter (· ∉ old.holes), old.holes.filter (· ∉ new.holes), ?_, ?_, ?_, ?_, ?_⟩
  · rw [lost_is_new_holes l now k rest timed near, hnew, hold,
      apart (holes_nodup new) (holes_nodup old)]
  · exact (holes_nodup new).sublist List.filter_sublist
  · exact fun n hn => (List.mem_filter.1 hn).1
  · intro n hn
    have := List.mem_filter.1 hn
    exact ⟨this.1, by simpa using this.2⟩
  · intro n arrived hn
    have := arrived_is_no_hole arrived
    rw [hnew] at this
    exact this (List.mem_filter.1 hn).1

/-- So if every datagram the client had heard past has arrived by the newest report, nothing
is counted, however late any of them came. -/
theorem reordering_is_not_loss (l : List Nat) (now k : Nat) (rest : Heard)
    (timed : Timed ((now, k) :: rest)) (near : Near l ((now, k) :: rest))
    (whole : (track (l.take (newest ((now, k) :: rest)))).holes = []) :
    (host l ((now, k) :: rest)).lost = 0 := by
  rw [lost_is_new_holes l now k rest timed near, whole]
  simp

end Lyte.Ledger
