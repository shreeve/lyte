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
#print axioms Lyte.decode_valid
#print axioms Lyte.omitted_is_unsupported
#print axioms Lyte.intersect_comm
#print axioms Lyte.intersect_self
#print axioms Lyte.nothing_undeclared
#print axioms Lyte.nothing_lost
#print axioms Lyte.flag_iff
#print axioms Lyte.images_iff
#print axioms Lyte.same_agreement
#print axioms Lyte.first_declaration_decides
#print axioms Lyte.operative_in_bounds
#print axioms Lyte.ends_agree
#print axioms Lyte.ctrl_finds_agreement
#print axioms Lyte.bulk_can_come_early
#print axioms Lyte.bulk_after_agreement
#print axioms Lyte.send_rule_never_harsher
#print axioms Lyte.slow_client_has_send_rule
#print axioms Lyte.still_host_never_freezes
#print axioms Lyte.evidence_rule_freezes_still_host
#print axioms Lyte.answer_must_beat_the_bar
