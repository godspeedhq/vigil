/-
Copyright (c) Bankole Ogundero and the Vigil contributors
SPDX-License-Identifier: Apache-2.0

Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
implied. See the LICENSE file for the full terms.

# The schedule decision (SPECIFICATION.md §7.9)

Each tick, the supervisor decides one thing per job: `disabled`, `new`,
`wait`, `missed`, `run`, `queue` or `skip`. This is that decision, as
`vigil_schedule_decide` (app/lib/posix/schedule.sh) and
`Get-VigilScheduleDecision` (app/lib/windows/Schedule.ps1) make it.

A *slot* is a scheduled time, counted in whole seconds: UTC seconds for
`run_every`, local seconds (the local date and time counted as if they were
UTC) for `run_at` and `cron`. Which slots a job has is left open here: the
decision only ever asks a schedule one question, "what is the latest slot
at or before this time?", so the proofs below hold for every schedule that
answers it, `run_every`, `run_at` and cron alike. Whether cron answers it
correctly is a separate question (Cron.lean).
-/

namespace Vigil.Schedule

/-- What is active for the job: nothing, a run, or a run and one held by
`overlap = queue_one`. -/
inductive Active | none | running | queued
  deriving DecidableEq, Repr

inductive Decision | disabled | new | wait | missed | run | queue | skip
  deriving DecidableEq, Repr

/-- A decision, the slot it is about (if any), and the cursor afterwards:
`none` means the cursor file is deleted. -/
structure Result where
  decision : Decision
  slot : Option Int
  cursor : Option Int
  deriving Repr

/-- One tick's inputs. `latest t` is the latest slot at or before `t`, if
there is one. `onTime s` says whether slot `s` is on time (below). -/
structure Tick where
  now : Int
  onTime : Int → Bool
  active : Active

/-- The decision, in the specification's order. -/
def decideTick (latest : Int → Option Int) (enabled queueOne : Bool) (k : Tick)
    (cursor : Option Int) : Result :=
  if enabled = false then ⟨.disabled, none, none⟩
  else match cursor with
  | none => ⟨.new, none, some k.now⟩
  | some c =>
    match latest k.now with
    | none => ⟨.wait, none, some c⟩
    | some s =>
      if s ≤ c then ⟨.wait, none, some c⟩
      else
        let d :=
          if k.onTime s = false then Decision.missed
          else match k.active with
            | .none => .run
            | .running => if queueOne then .queue else .skip
            | .queued => .skip
        ⟨d, some s, some s⟩

/-- The on-time rule, as the engines compute it. With a previous tick that
is not after now and at most two ticks before it, a slot after that tick is
on time; otherwise a slot is on time when it is at most the late-start
window old. `nowE` and `prevE` are UTC seconds; `prevS` is the previous
tick in slot seconds; `age` is how old the slot is. -/
def onTimeRule (nowE : Int) (prev : Option (Int × Int)) (tick window : Int)
    (age : Int → Int) (s : Int) : Bool :=
  (match prev with
    | some (prevE, prevS) => decide (nowE ≥ prevE ∧ nowE - prevE ≤ 2 * tick ∧ s > prevS)
    | none => false) || decide (age s ≤ window)

/-! ## One tick -/

/-- **S9.** A job seen for the first time decides nothing and runs nothing:
its cursor becomes now, so a slot at now is passed over (§7.6). -/
theorem new_job_runs_nothing (latest : Int → Option Int) (q : Bool) (k : Tick) :
    decideTick latest true q k none = ⟨.new, none, some k.now⟩ := rfl

/-- **S5a.** A slot is decided only when it is after the cursor, and the
cursor then becomes that slot. -/
theorem decided_slot_after_cursor (latest : Int → Option Int) (e q : Bool) (k : Tick)
    (c s : Int) (h : (decideTick latest e q k (some c)).slot = some s) :
    c < s ∧ (decideTick latest e q k (some c)).cursor = some s := by
  cases e with
  | false => simp [decideTick] at h
  | true =>
    unfold decideTick at h ⊢
    rw [if_neg (show ¬ (true = false) by decide)] at h ⊢
    dsimp only at h ⊢
    cases hl : latest k.now with
    | none => rw [hl] at h; simp at h
    | some s' =>
      rw [hl] at h
      dsimp only at h ⊢
      by_cases hle : s' ≤ c
      · rw [if_pos hle] at h; simp at h
      · rw [if_neg hle] at h ⊢
        simp at h
        subst h
        exact ⟨Int.not_le.mp hle, rfl⟩

/-- **S6.** The slot decided is the latest one due: only it counts, the
earlier ones are passed over (no backlog after a restart, VIGIL-008). -/
theorem decided_slot_is_latest (latest : Int → Option Int) (e q : Bool) (k : Tick)
    (c : Option Int) (s : Int) (h : (decideTick latest e q k c).slot = some s) :
    latest k.now = some s := by
  cases e with
  | false => simp [decideTick] at h
  | true =>
    unfold decideTick at h
    rw [if_neg (show ¬ (true = false) by decide)] at h
    cases c with
    | none => simp at h
    | some c =>
      dsimp only at h
      cases hl : latest k.now with
      | none => rw [hl] at h; simp at h
      | some s' =>
        rw [hl] at h
        dsimp only at h
        by_cases hle : s' ≤ c
        · rw [if_pos hle] at h; simp at h
        · rw [if_neg hle] at h
          simp at h
          rw [h]

/-- **S5b.** While the job stays enabled, the cursor never moves back: after
a tick it is the same, or a later slot. -/
theorem cursor_never_moves_back (latest : Int → Option Int) (q : Bool) (k : Tick)
    (c : Int) : ∃ c', (decideTick latest true q k (some c)).cursor = some c' ∧ c ≤ c' := by
  unfold decideTick
  rw [if_neg (show ¬ (true = false) by decide)]
  dsimp only
  cases hl : latest k.now with
  | none => exact ⟨c, rfl, Int.le_refl c⟩
  | some s =>
    dsimp only
    by_cases hle : s ≤ c
    · rw [if_pos hle]
      exact ⟨c, rfl, Int.le_refl c⟩
    · rw [if_neg hle]
      exact ⟨s, rfl, Int.le_of_lt (Int.not_le.mp hle)⟩

/-- **S5c.** A disabled job's cursor is deleted, and the next decision for it
is `new` (§7.9): re-enabling makes it new again. -/
theorem disabled_deletes_cursor (latest : Int → Option Int) (q : Bool) (k : Tick)
    (c : Option Int) :
    decideTick latest false q k c = ⟨.disabled, none, none⟩ := rfl

/-- `run` only when nothing of the job is active. -/
theorem run_only_when_nothing_active (latest : Int → Option Int) (e q : Bool) (k : Tick)
    (c : Option Int) (h : (decideTick latest e q k c).decision = .run) : k.active = .none := by
  unfold decideTick at h
  cases e <;> simp at h
  cases c <;> simp at h
  rename_i x
  cases hl : latest k.now <;> simp [hl] at h
  rename_i s
  by_cases hle : s ≤ x <;> simp [hle] at h
  cases ho : k.onTime s <;> simp [ho] at h
  cases ha : k.active <;> simp [ha] at h
  all_goals (try (cases q <;> simp at h))
  all_goals rfl

/-- `queue` only when a run of the job is active and none is held. -/
theorem queue_only_when_running (latest : Int → Option Int) (e q : Bool) (k : Tick)
    (c : Option Int) (h : (decideTick latest e q k c).decision = .queue) :
    k.active = .running := by
  unfold decideTick at h
  cases e <;> simp at h
  cases c <;> simp at h
  rename_i x
  cases hl : latest k.now <;> simp [hl] at h
  rename_i s
  by_cases hle : s ≤ x <;> simp [hle] at h
  cases ho : k.onTime s <;> simp [ho] at h
  cases ha : k.active <;> simp [ha] at h
  all_goals (try (cases q <;> simp at h))
  all_goals rfl

/-! ## Many ticks

A run of ticks: each one's cursor is the one the tick before left. -/

def ticks (latest : Int → Option Int) (q : Bool) : Option Int → List Tick → List Result
  | _, [] => []
  | c, k :: ks =>
    let r := decideTick latest true q k c
    r :: ticks latest q r.cursor ks

/-- The slots decided over a run of ticks, in order. -/
def decided (rs : List Result) : List Int := rs.filterMap (·.slot)

/-- Every slot decided over a run of ticks is after the cursor the run
started with, and each is after the one before. -/
theorem decided_increasing (latest : Int → Option Int) (q : Bool) :
    ∀ (ks : List Tick) (c : Option Int),
      (∀ s ∈ decided (ticks latest q c ks), ∀ x, c = some x → x < s) ∧
        (decided (ticks latest q c ks)).Pairwise (· < ·) := by
  intro ks
  induction ks with
  | nil => intro c; simp [ticks, decided]
  | cons k ks ih =>
    intro c
    -- What this tick leaves, and what the rest of the run decides.
    have hrest := ih (decideTick latest true q k c).cursor
    -- The cursor this tick leaves is never before the one it was given.
    have hmono : ∀ x, c = some x → ∃ y, (decideTick latest true q k c).cursor = some y ∧ x ≤ y := by
      intro x hx
      subst hx
      exact cursor_never_moves_back latest q k x
    -- A slot this tick decides becomes the cursor, and is after the old one.
    have hslot : ∀ s, (decideTick latest true q k c).slot = some s →
        (decideTick latest true q k c).cursor = some s ∧ ∀ x, c = some x → x < s := by
      intro s hs
      cases c with
      | none => simp [decideTick] at hs
      | some x =>
        have := decided_slot_after_cursor latest true q k x s hs
        exact ⟨this.2, fun y hy => by cases hy; exact this.1⟩
    simp only [ticks, decided, List.filterMap_cons] at *
    cases hsl : (decideTick latest true q k c).slot with
    | none =>
      simp only [hsl]
      refine ⟨?_, hrest.2⟩
      intro s hs x hx
      obtain ⟨y, hy, hxy⟩ := hmono x hx
      exact Int.lt_of_le_of_lt hxy (hrest.1 s hs y hy)
    | some s0 =>
      simp only [hsl]
      obtain ⟨hcur, hafter⟩ := hslot s0 hsl
      refine ⟨?_, ?_⟩
      · intro s hs x hx
        cases hs with
        | head => exact hafter x hx
        | tail _ hs =>
          obtain ⟨y, hy, hxy⟩ := hmono x hx
          exact Int.lt_of_le_of_lt hxy (hrest.1 s hs y hy)
      · refine List.Pairwise.cons ?_ hrest.2
        intro s hs
        exact hrest.1 s hs s0 hcur

/-- **S5.** No slot is decided twice while the job stays enabled, whatever
the clock does between ticks: `now` is any number at every tick, earlier or
later than the last. This is §7.8's "a backwards clock change never re-runs
a run that already completed for the same scheduled time". -/
theorem no_slot_decided_twice (latest : Int → Option Int) (q : Bool) (ks : List Tick)
    (c : Option Int) : (decided (ticks latest q c ks)).Nodup := by
  have h := (decided_increasing latest q ks c).2
  exact List.Pairwise.imp (fun hlt => Int.ne_of_lt hlt) h

/-! ## Where the guarantee stops

S5 holds while the job stays enabled. Disabling a job deletes its cursor,
and re-enabling makes it new, with the cursor at now (§7.9). If the clock
was set back in between, a slot already run is after that cursor, and is
decided again. Here is such a run, computed: slot 100 is run at a tick at
110; the job is disabled; the clock is set back to 90 and the job enabled
(`new`, cursor 90); at 110 again, slot 100 is run a second time. -/

/-- A schedule with a slot every 100 seconds. -/
def every100 (t : Int) : Option Int := if t ≥ 0 then some (t / 100 * 100) else none

def anyTimeOnTime : Int → Bool := fun _ => true

example :
    (decideTick every100 true false ⟨110, anyTimeOnTime, .none⟩ (some 50)).decision = .run ∧
    (decideTick every100 true false ⟨110, anyTimeOnTime, .none⟩ (some 50)).slot = some 100 ∧
    (decideTick every100 false false ⟨111, anyTimeOnTime, .none⟩ (some 100)).cursor = none ∧
    (decideTick every100 true false ⟨90, anyTimeOnTime, .none⟩ none).cursor = some 90 ∧
    (decideTick every100 true false ⟨110, anyTimeOnTime, .none⟩ (some 90)).decision = .run ∧
    (decideTick every100 true false ⟨110, anyTimeOnTime, .none⟩ (some 90)).slot = some 100 := by
  decide

end Vigil.Schedule
