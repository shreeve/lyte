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
#print axioms Lyte.Freeze.closed_stays
#print axioms Lyte.Freeze.deadline_exact
#print axioms Lyte.Freeze.one_keyframe_per_freeze
#print axioms Lyte.Freeze.mode_is_what_was_sent
#print axioms Lyte.Freeze.live_path_never_freezes
#print axioms Lyte.Freeze.freeze_ends_soon
#print axioms Lyte.Freeze.shipped_figures
#print axioms Lyte.Freeze.time_passes
#print axioms Lyte.Freeze.dead_path_freezes
#print axioms Lyte.Path.only_proven_paths
#print axioms Lyte.Path.never_amplifies
#print axioms Lyte.Path.every_move_brings_a_keyframe
#print axioms Lyte.Path.straggler_cannot_flip
#print axioms Lyte.Path.answer_moves_video
#print axioms Lyte.Path.no_spin
#print axioms Lyte.Path.nothing_before_next
#print axioms Lyte.Roam.always_hunting
#print axioms Lyte.Roam.search_never_stalls
#print axioms Lyte.Roam.healthy_session_is_kept
#print axioms Lyte.Roam.path_change_dials_sighting
#print axioms Lyte.Roam.no_spin
#print axioms Lyte.one_shots
#print axioms Lyte.next_id_free
#print axioms Lyte.send_succeeds
#print axioms Lyte.one_shot_ack_never_refused
#print axioms Lyte.one_shots_never_stuck
