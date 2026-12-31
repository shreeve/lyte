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
#print axioms Lyte.in_order_once
#print axioms Lyte.drained_means_delivered
#print axioms Lyte.never_beyond_window
#print axioms Lyte.ack_never_refused
#print axioms Lyte.round_trip_progress
#print axioms Lyte.accepted_in_reach
#print axioms Lyte.one_shots
#print axioms Lyte.next_id_free
#print axioms Lyte.send_succeeds
#print axioms Lyte.one_shot_ack_never_refused
#print axioms Lyte.one_shots_never_stuck
