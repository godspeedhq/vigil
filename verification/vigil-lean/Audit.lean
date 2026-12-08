/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

The axioms each theorem rests on. CI accepts only Lean's own three
(propext, Classical.choice, Quot.sound), or none.
-/
import Vigil

#print axioms Vigil.Recovery.held_launch_is_alive
#print axioms Vigil.Recovery.held_token_is_alive
#print axioms Vigil.Recovery.maybe_alive_never_over
#print axioms Vigil.Recovery.abandon_only_when_unclaimable
#print axioms Vigil.Recovery.crashed_only_without_outcome
#print axioms Vigil.Recovery.finished_only_with_outcome
#print axioms Vigil.Recovery.uncertain_only_from_probe
#print axioms Vigil.Recovery.idle_only_when_nothing_left
#print axioms Vigil.Recovery.earlier_boot_is_over
#print axioms Vigil.Schedule.new_job_runs_nothing
#print axioms Vigil.Schedule.decided_slot_after_cursor
#print axioms Vigil.Schedule.decided_slot_is_latest
#print axioms Vigil.Schedule.cursor_never_moves_back
#print axioms Vigil.Schedule.disabled_deletes_cursor
#print axioms Vigil.Schedule.decided_increasing
#print axioms Vigil.Schedule.no_slot_decided_twice
#print axioms Vigil.Schedule.run_only_when_nothing_active
#print axioms Vigil.Schedule.queue_only_when_running
#print axioms Vigil.Cron.mem_item
#print axioms Vigil.Cron.monthLen_le
#print axioms Vigil.Cron.refused_never_matches
#print axioms Vigil.Cron.shift_lt
#print axioms Vigil.Overlap.start_only_when_free
#print axioms Vigil.Overlap.held_only_behind_a_run
#print axioms Vigil.Overlap.held_starts_when_free
#print axioms Vigil.Overlap.held_and_slot_never_both
#print axioms Vigil.Overlap.disabled_drops_held
#print axioms Vigil.Overlap.fromSchedule_sound
#print axioms Vigil.Spool.cap_split
#print axioms Vigil.Spool.kept_fits
#print axioms Vigil.Spool.nothing_dropped_when_fits
#print axioms Vigil.Spool.dropped_no_more_than_needed
#print axioms Vigil.Spool.dropped_before_kept
#print axioms Vigil.Spool.no_age_limit
#print axioms Vigil.Spool.too_old_iff
#print axioms Vigil.Reload.fallback_good
#print axioms Vigil.Reload.fromRecord_good
#print axioms Vigil.Reload.step_good
#print axioms Vigil.Reload.rejected_keeps
#print axioms Vigil.Reload.startup_stops
#print axioms Vigil.Reload.fetched_never_back
#print axioms Vigil.Reload.damaged_never_loaded
#print axioms Vigil.Launch.second_sees_first
#print axioms Vigil.Launch.never_side_by_side
#print axioms Vigil.Launch.earlier_sees_nothing
