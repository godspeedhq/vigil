# Vigil-Lean, step 1: discovery

What the pure parts of Vigil's core decide, where each engine decides it,
what the specification says, and where the three disagree. This is the
ground a Lean model would stand on. No Lean is written yet.

Source revision: `main` at `bfb8cc12` (Vigil 1.5.14).

## 1. Scope

Step 1 covers the decisions that are functions of their inputs alone, with
no clock read, no file touched and no process probed:

| Decision | Specification | bash | PowerShell | Shared cases |
| --- | --- | --- | --- | --- |
| A job's schedule at one tick | §7.1 to §7.9 | `app/lib/posix/schedule.sh`, `vigil_schedule_decide` | `app/lib/windows/Schedule.ps1`, `Get-VigilScheduleDecision` | `tests/conformance/schedule/` (72 rows) |
| Cron: reading an expression, matching a day | §7.10 | `vigil_cron_parse`, `_vigil_sched_cron_day` | `ConvertFrom-VigilCron`, `Test-VigilCronDay` | `03-cron.table`; `validate/21-cron` |
| A run's recovery conclusion | §11.3 | `app/lib/posix/recovery.sh`, `vigil_recovery_conclude` | `app/lib/windows/Recovery.ps1`, `Get-VigilRecoveryConclusion` | `tests/conformance/recovery/` (35 rows) |

Everything that gathers the inputs of these functions is out of scope:
reading the clock, holding and probing tokens, scanning processes, writing
the cursor. A model takes those as given, and section 6 lists what it
assumes of them.

### What the outline for this work assumed, and Vigil does not have

The outline for this work describes a scheduler that Vigil is not, in four
places. The model must follow Vigil:

- **No global concurrency limit.** §8: Vigil runs every job that is due,
  however many, and never delays or skips a run to limit them. What is
  bounded is one job: at most one run active, and with
  `overlap = queue_one` one more held (§9). There are no slots to reserve
  or release.
- **The sender is part of the core.** `vigil_sender` is a worker that the
  supervisor starts and accounts for like the fetcher; the backends are
  built in. Its effect on the core is a question inside the core, not a
  boundary with an external script.
- **State files are not JSON.** They are `key = value` lines under a
  `[state]` header, written to a temporary name and renamed (§12.2, §12.3).
- **No monotonic clock**, on purpose: both engines keep to wall-clock epoch
  seconds so that a restarted supervisor reads the same times (§7.8, §24).

## 2. Time, as the engines count it

Both engines count in whole seconds with their own calendar arithmetic. They
call no date library, because GNU and BSD `date` differ.

- **Days from a date, and back:** Howard Hinnant's `days_from_civil` and
  `civil_from_days`, for years from 1970 (`_vigil_sched_days` and
  `_vigil_sched_format`; `Get-VigilCivilDays` and `Format-VigilSlot`).
  Day 0 is 1970-01-01, a Thursday, so the weekday of day `n` is
  `(n + 4) mod 7` with Sunday 0.
- **Two kinds of slot.** A `run_every` slot is a UTC instant: seconds since
  the epoch. A `run_at` or `cron` slot is a *local* time: the local date and
  time counted as if they were UTC, with no offset. A local time that
  occurs twice, when the clocks go back, is therefore one slot, and one that
  never occurs, when they go forward, is still a slot that comes due.
- **Inputs carry their offset.** `now` and the previous tick come as local
  time with a UTC offset (`2026-10-29T14:00:00+0100`); the engines turn them
  into UTC seconds and, for local slots, add the offset back.

## 3. The schedule decision (§7.9), as implemented

**Inputs:** the job's settings, `now`, the previous tick (or none), the
cursor (the last slot dealt with, or none) and what is active (`-`,
`running`, `queued`).

**Slots of each schedule:**

- `run_every = d`: every `shift + k·d` UTC seconds, where `shift` is the
  32-bit FNV-1a hash of the job id's bytes, modulo `min(d, 300)` (§7.2).
  With `run_on_days`, only slots whose local date, at the *current* offset,
  is an allowed weekday.
- `run_at = t1, t2, ...`: each listed time on each allowed day, local.
- `cron`: each minute whose hour and minute are in the expression and whose
  day matches (section 4), local.

**Searching for slots:** the latest slot at or before a time, and the first
slot after it, are found by walking. `run_every` and `run_at` look 8 days
back or ahead, enough for any non-empty set of weekdays. Cron looks 1,462
days (four years and a day) back or ahead, minute by minute within a day.

**The decision**, in this order, exactly one per tick:

| | When | Cursor after |
| --- | --- | --- |
| `disabled` | `enabled = false` | deleted |
| `new` | no cursor | now |
| `wait` | the latest slot at or before now is not after the cursor (or there is none) | unchanged |
| `missed` | that slot is not on time | the slot |
| `run` | on time, nothing active | the slot |
| `queue` | on time, a run active (`running`), `overlap = queue_one` | the slot |
| `skip` | on time, otherwise | the slot |

**On time:** the previous tick exists, is not after now, is at most two
ticks before now, and the slot is after it; otherwise the slot's age is at
most `late_start_window`. Age is in UTC seconds for `run_every`, and in
local seconds at the current offset for `run_at` and `cron`.

Every decision but `disabled` also reports the next slot after both now and
the cursor.

The two engines agree on all of this as read: the same horizons (8 days,
1,462 days), the same hash over ASCII bytes (job ids are `[a-z0-9_]`,
§6.1), the same order of decisions and the same on-time rule. The 72 shared
rows check it, 19 of them at a UTC offset other than zero, among them both
daylight saving changes of 2026.

## 4. Cron (§7.10), as implemented

**An expression** is a shorthand (`@hourly`, `@daily` or `@midnight`,
`@weekly`, `@monthly`, `@yearly` or `@annually`) or five fields separated by
blanks. Each field is a comma-separated list of items, and each item is `*`,
`a`, `a-b`, any of those with `/n`, where `a/n` means from `a` to the end of
the field's range. Values may be names in the month and weekday fields, in
any case. A field becomes a set of values. 7 in the weekday field is Sunday.

**Rejected** (`E_CRON`): a field count other than five, `@reboot` or any
other `@` word, an empty item, a value or end outside the field's range or
in the wrong order, a step that is not a number or is below 1, something
that is neither a number nor a name of the field, and an expression whose
weekday field starts with `*` while its day-of-month field does not, when no
chosen month has a chosen day. February counts 29 days for that check.

**A day matches** when its month is in the month set and:

- if the day-of-month field or the weekday field *starts with* `*`: the day
  is in both sets;
- otherwise: the day is in either set (`0 9 1 * mon`, the 1st or any
  Monday).

This is Vixie cron's rule: it is decided by how the field is written, not by
which values it holds, so `*/1` and `1-31` mean the same days but combine
differently.

## 5. The recovery conclusion (§11.3), as implemented

**Inputs**, each from a fixed set: the launch record (`none`, `held`,
`young`, `old`, `prevboot`), the token (`none`, `held`, `free`), the process
probe (`yes`, `no`, `error`, `-` when not made), the boot (`same`,
`changed`), the state file (`running`, `final`, `unreadable`, `missing`) and
the spool (`yes`, `no`). That is 5 × 3 × 4 × 2 × 4 × 2 = 960 cases.

**Outputs:** `idle`, `alive`, `launching`, `abandon`, `finished`, `crashed`,
`uncertain`.

**Order:** the launch record first (held: alive; previous boot: abandon;
young: launching; old: launching if a process carries the run id, abandon
if none, uncertain if the probe failed). Then no token with a final or
missing state: idle. Then a held token: alive, whatever the boot id. Then a
changed boot: finished if there is an outcome, else crashed. Then a process
found: alive; a probe that failed: uncertain; an outcome: finished; else
crashed.

The two engines' functions are the same, line for line.

## 6. What a model takes as given

| Assumption | What rests on it | How Vigil checks it, where it does |
| --- | --- | --- |
| `now` and its offset are what the system says | every decision | none: a wrong clock is a wrong schedule (§24) |
| the previous tick is the one this supervisor made | the on-time rule | kept in memory; none after a start |
| the cursor read is the cursor last written | no slot decided twice | written atomically (§12.3), moved before anything is done for the slot (§7.9) |
| the evidence is read correctly | the recovery conclusion | §11.2; a probe that fails is `error`, which concludes `uncertain` |
| "held" means a live process has the token open | never replacing a live run | the operating system releases a file however a process dies (§11.1) |
| years from 1970, and below 2^63 seconds | calendar arithmetic | inputs before 1970 are refused as malformed |

## 7. Findings

Each was found while reading for this report. Those marked *run* were shown
on this laptop with both engines; those marked *read* follow from the code
and are to be shown in step 2. None is fixed here: this branch changes no
code.

1. **Windows: a cron value too large for 32 bits shows PowerShell's own
   error.** *Run.* `cron = 99999999999 * * * *`, and `*/99999999999 * * * *`:
   pre-flight on PowerShell 7 prints `Cannot convert value "99999999999" to
   type "System.Int32"` where bash says `'cron' has a value outside 0-59
   (E_CRON)`. `ConvertFrom-VigilCronField` converts with `[int]`. The two
   engines also differ on the step: bash takes `*/99999999999` as valid,
   minute 0 only, which is what such a step means.
2. **The engines word an empty list item differently.** *Run.* For `,5` and
   `5,`, bash says `has an empty item: ',5'`, PowerShell `has something that
   is not a value: ''`. §22.1 wants their reports identical; the conformance
   suite compares cron errors by code only (`validate/21-cron.expected`),
   so this passes it.
3. **Cron looks four years ahead and back; some valid expressions match
   further apart.** *Read.* `0 0 29 2 */7` is valid: the weekday field
   starts with `*`, so the day must be both the 29th of February and a
   Sunday. After 2004 that is 2032-02-29, more than four years from now, so
   the next slot shown under `WAITING` is `-`. On the day itself the latest
   slot is found, and the run is decided as it should be. Around 2100, which
   is not a leap year, `0 0 29 2 *` meets the same limit. §7.10 says nothing
   of a horizon.
4. **The specification names five recovery conclusions; the function has
   seven.** *Read.* §11.3 lists Alive, Orphaned, Finished, Crashed and
   Uncertain. The function returns `idle`, `alive`, `launching`, `abandon`,
   `finished`, `crashed` and `uncertain`: the launching cases come from the
   launch table further down §11.3, and Orphaned is not decided by the
   function at all but by the supervisor afterwards, from the recorded
   worker pid. The specification is not wrong, but it does not say which is
   which, and a model must.
5. **A date with a day that its month does not have is accepted.** *Read.*
   The time parser checks the day is 1 to 31, not that the month has it:
   `2026-02-31T00:00:00Z` is read as the 3rd of March. Times come from the
   supervisor, and a cursor file is written by it, so only a hand-edited or
   damaged cursor could carry one; §11.3's rule on damaged numbers does not
   mention cursors.
6. **The shared cases leave gaps.** *Read.* None of the 13 cron rows
   crosses a daylight saving change; §7.10 says cron behaves there as
   `run_at`, which has 14 such rows. No case covers the cron error
   messages (finding 2), the four-year horizon (finding 3) or a cron day
   field written `*/n`.
7. **An unreachable test in both twins.** *Read.* After `token = held` has
   returned `alive`, the recovery function tests `token = held` again.
   Harmless; a model would show it can never be true there.

## 8. Proof obligations proposed for step 2

Each says what would be proven, why it matters, what it assumes, what could
break it, and where it sits in the code.

### Schedule

- **S1. A field means the set it describes.** For every item the grammar
  accepts, the values the engines set are exactly `{a, a+n, a+2n, ...} ∩
  [a, b]`. *Why:* every other cron property builds on it. *Assumes:*
  nothing. *Breaks if:* a step or range edge is off by one. *Code:*
  `_vigil_cron_field`, `ConvertFrom-VigilCronField`.
- **S2. Validation rejects exactly what §7.10 rejects,** including the
  calendar check: an expression is refused for naming no real date only
  when no chosen month has a chosen day, counting February as 29 days.
  *Why:* an expression that is accepted and never matches, or refused and
  could match, is a silent fault. *Breaks if:* finding 3's kind of
  expression is counted as never matching.
- **S3. The calendar is right:** `civil_from_days ∘ days_from_civil` is the
  identity on real dates from 1970, every month has its true length, and
  leap years follow the Gregorian rule. *Why:* cron matching and local
  slots rest on it. *Assumes:* years from 1970.
- **S4. Next and latest are what they say:** within the horizon, `next t`
  is the least slot after `t` and `latest t` the greatest at or before it;
  and outside the horizon nothing is claimed. *Why:* the decision only sees
  slots through these two. *Breaks if:* a minute, hour or month boundary is
  skipped. The horizon is stated, not hidden (finding 3).
- **S5. No slot is decided twice.** After any decision but `disabled` and
  `new`, the cursor is the decided slot, and a slot is only decided when it
  is after the cursor. So the cursor never moves back, and whatever the
  clock does next, the same slot is never `run` again. *Why:* this is
  §7.8's "a backwards clock change never re-runs a run that already
  completed for the same scheduled time", and the core of §7.7. *Assumes:*
  the cursor read is the one last written (section 6). *Breaks if:* a
  decision could move the cursor back, or decide a slot at or before it.
- **S6. Only the latest due slot counts.** When several slots are due,
  exactly one decision is made, for the latest. *Why:* no backlog after a
  restart (VIGIL-008).
- **S7. Daylight saving.** With local slots, a time that does not exist
  fires at the first tick after it, and one that occurs twice fires once.
  *Why:* §7.8 promises it. *Assumes:* ticks no further apart than two
  intervals. *Comes from:* S5 and the local-seconds slot.
- **S8. The shift is in range and the same everywhere:** `0 ≤ shift <
  min(d, 300)`, a function of the id alone. *Why:* §7.2's promise that every
  host runs a job at the same second.
- **S9. A new job never runs at once** (§7.6): `new` decides nothing and
  sets the cursor to now, so a slot at now is passed over.

### Recovery

- **R1. A run that may be alive is never concluded over.** When the launch
  record or the token is held, the conclusion is `alive`; it is never
  `idle`, `finished`, `crashed` or `abandon`. *Why:* concluding a live run
  over starts its job again beside it, the defect of backlog 54. *Assumes:*
  "held" is read correctly (section 6).
- **R2. A launch is abandoned only when nothing can claim it:** the record
  is from an earlier boot, or it is past its grace and no process carries
  the run id.
- **R3. `crashed` only without an outcome:** never when the state is final
  or the spool holds one. *Why:* VIGIL-006, a run is never recorded worse
  than it was.
- **R4. `uncertain` only from a failed probe.**
- **R5. Every case has exactly one conclusion.** All 960.

The recovery properties are over a finite set, so Lean can check each by
going through every case, and the same 960 cases become a table that both
engines must pass.

## 9. The plan for step 2

1. **A Lean 4 project in `verification/vigil-lean/`**, with a pinned
   toolchain and no Mathlib to start with: the core library has the natural
   numbers, lists and finite case checks these proofs need. Lean is never
   needed to build, install or run Vigil.
2. **Recovery first.** It is small, finite and settled: R1 to R5, proven by
   checking every case, each explained in plain English. A good first
   lesson in what a proof is.
3. **Then cron and the calendar:** S1, S3, then S2, then S4.
4. **Then the decision:** S5, S6, S9, S7, S8.
5. **Cases from the model.** The Lean model computes table rows in the
   shared formats, appended to `tests/conformance/` (all 960 recovery
   cases, and cron and schedule rows at the edges: leap days, month ends,
   daylight saving, the horizon). Both engines must pass them. This is how
   the proofs reach the code: a proof is about the model, and these cases
   check the model against both engines.
6. **A workflow of its own** that builds the Lean project and refuses
   `sorry` and unexpected axioms, run only when `verification/`, the two
   scheduler files, the two recovery files or §7 and §11 change.

Findings 1 and 2 are defects of the engines, each with a fix of a few lines.
They would be fixed in a branch of their own, with checks that fail first,
before or alongside step 2.
