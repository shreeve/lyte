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
#print axioms Lyte.Geometry.split_is_the_frame
#print axioms Lyte.Geometry.shard_fits
#print axioms Lyte.Geometry.ladder_cuts
#print axioms Lyte.Geometry.same_geometry
#print axioms Lyte.Geometry.decoded_is_valid
#print axioms Lyte.Assembly.every_number_once
#print axioms Lyte.Assembly.nothing_waits_long
#print axioms Lyte.Assembly.released_is_sent
#print axioms Lyte.Assembly.enough_is_whole
#print axioms Lyte.Repair.every_ask_ends
#print axioms Lyte.Repair.impossible_is_answered
#print axioms Lyte.Repair.asked_once
#print axioms Lyte.Repair.third_request_is_heard
#print axioms Lyte.Repair.ignored_is_answered
#print axioms Lyte.Keyframe.never_torn
#print axioms Lyte.Keyframe.behind_means_asking
#print axioms Lyte.Keyframe.one_keyframe_heals
