/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# Overlapping runs (SPECIFICATION.md §8, §9)

A job has at most one run active. When its next slot comes while a run is
still active, `overlap = skip` (the default) skips the slot, and
`overlap = queue_one` holds one run, started once the active run ends.

This is what one tick does with one job, as both supervisors do it
(app/lib/posix/supervisor.sh, the loop over jobs and the admission after
it; app/lib/windows/Supervisor.ps1, the same):

1. The job's run is accounted for (§11.3): is one active?
2. If none is, a run held for the job is admitted: it will start this tick.
3. What is active, as the schedule sees it: a run admitted this tick counts
   as running, a run still held as queued.
4. A job whose file is missing goes no further this tick (FILE MISSING).
5. The schedule decides (§7.9, Schedule.lean). `disabled` drops a held or
   admitted run; `run` admits one; `queue` holds one.
6. Every admitted run starts (when its file is there).
-/

import Vigil.Schedule

namespace Vigil.Overlap

open Vigil.Schedule (Active Decision)

/-- What a tick knows of one job, from outside this file: whether a run of
it is active (the accounting of §11.3), whether its file is missing, and the
schedule's decision for each thing that could be active. -/
structure JobTick where
  running : Bool
  fileMissing : Bool
  decision : Active → Decision

/-- What the tick does: whether a run starts, whether one is held after it,
and whether a held run was dropped. -/
structure Out where
  start : Bool
  held : Bool
  dropped : Bool
  deriving DecidableEq, Repr

/-- One tick for one job, given whether a run was held before it. -/
def step (held : Bool) (j : JobTick) : Out :=
  -- 2. A held run is admitted once nothing is running.
  let admitted := held && !j.running
  let stillHeld := held && j.running
  -- 3. What is active, as the schedule sees it.
  let active :=
    if admitted then Active.running
    else if stillHeld then Active.queued
    else if j.running then Active.running
    else Active.none
  -- 4. A missing file: no decision; the admitted run cannot start.
  if j.fileMissing then ⟨false, stillHeld, admitted⟩
  else
    match j.decision active with
    | .disabled => ⟨false, false, admitted || stillHeld⟩
    | .run => ⟨true, stillHeld, false⟩
    | .queue => ⟨admitted, true, false⟩
    | _ => ⟨admitted, stillHeld, false⟩

/-- What the schedule's decision always satisfies (proven of `decideTick` in
Schedule.lean): `run` only when nothing is active, `queue` only when a run is
active and none is held. -/
structure Sound (j : JobTick) : Prop where
  run_none : ∀ a, j.decision a = .run → a = .none
  queue_running : ∀ a, j.decision a = .queue → a = .running

/-- **O1.** A run is started only when none of the job is active: so a job
never has two runs at once (as long as the accounting is right, §11.3). -/
theorem start_only_when_free (held : Bool) (j : JobTick) (hs : Sound j)
    (h : (step held j).start = true) : j.running = false := by
  cases hr : j.running
  · rfl
  · exfalso
    cases hf : j.fileMissing <;> cases held <;> simp [step, hr, hf] at h
    all_goals first
      | (cases hd : j.decision .running <;> simp [hd] at h <;> exact absurd (hs.run_none _ hd) (by decide))
      | (cases hd : j.decision .queued <;> simp [hd] at h <;> exact absurd (hs.run_none _ hd) (by decide))

/-- **O2.** A run is held only behind another: one active before the tick,
or the one the tick starts. Never held with nothing to wait for. -/
theorem held_only_behind_a_run (held : Bool) (j : JobTick) (hs : Sound j)
    (h : (step held j).held = true) : j.running = true ∨ (step held j).start = true := by
  cases hr : j.running
  · right
    cases hf : j.fileMissing <;> cases held <;> simp [step, hr, hf] at h ⊢
    all_goals first
      | (cases hd : j.decision .none <;> simp [hd] at h ⊢ <;> exact absurd (hs.queue_running _ hd) (by decide))
      | (cases hd : j.decision .running <;> simp [hd] at h ⊢)
  · left; rfl

/-- **O3.** A held run starts at the first tick at which nothing of the job
is running, unless that tick finds the job disabled or its file missing. -/
theorem held_starts_when_free (j : JobTick) (hr : j.running = false)
    (hf : j.fileMissing = false) (hd : j.decision .running ≠ .disabled) :
    (step true j).start = true := by
  simp [step, hr, hf]
  cases hd' : j.decision .running <;> simp [hd']
  exact absurd hd' hd

/-- **O4.** A held run and a slot's run are never both started in one tick:
once the held run is admitted, the schedule sees a run, and decides no
other. -/
theorem held_and_slot_never_both (j : JobTick) (hs : Sound j) :
    j.decision .running ≠ .run := by
  intro h
  have := hs.run_none _ h
  cases this

/-- **O5.** Disabling the job drops whatever was held for it. -/
theorem disabled_drops_held (held : Bool) (j : JobTick) (hf : j.fileMissing = false)
    (hd : ∀ a, j.decision a = .disabled) :
    (step held j).start = false ∧ (step held j).held = false := by
  constructor <;> simp [step, hf, hd]

/-- The schedule's decision is sound in this sense: this is how a tick's
`JobTick` is made from it (Schedule.lean proves the two facts). -/
def fromSchedule (latest : Int → Option Int) (e q : Bool) (now : Int)
    (onTime : Int → Bool) (c : Option Int) (running fileMissing : Bool) : JobTick :=
  ⟨running, fileMissing, fun a => (Schedule.decideTick latest e q ⟨now, onTime, a⟩ c).decision⟩

theorem fromSchedule_sound (latest : Int → Option Int) (e q : Bool) (now : Int)
    (onTime : Int → Bool) (c : Option Int) (running fileMissing : Bool) :
    Sound (fromSchedule latest e q now onTime c running fileMissing) :=
  ⟨fun _ h => Schedule.run_only_when_nothing_active latest e q _ c h,
   fun _ h => Schedule.queue_only_when_running latest e q _ c h⟩

/-- **O6, where it stops.** A held run whose job's file is missing at the
tick that admits it is dropped, not started, and not kept. Both
supervisors log it (`its run is not started: its file is missing`); before
#346 they said nothing. -/
example : step true ⟨false, true, fun _ => .skip⟩ = ⟨false, false, true⟩ := by decide

end Vigil.Overlap
