import Lyte

/-! What each headline theorem rests on; `Scripts/CI/test-lean.sh` reads this. -/

#print axioms Lyte.no_replay
#print axioms Lyte.accepted_is_authentic
#print axioms Lyte.forgery_changes_nothing
#print axioms Lyte.genuine_accepted
#print axioms Lyte.first_accepted
#print axioms Lyte.recovers
#print axioms Lyte.refusal_counts
#print axioms Lyte.send_iff
#print axioms Lyte.no_nonce_reuse
#print axioms Lyte.Tracker.distance_eq_toInt
