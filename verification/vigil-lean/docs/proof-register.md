# Proof register

What is proven, what is only checked, and what is not done, for the model
in this folder. Source revision of Vigil: `main` at `bfb8cc12`, with the
cron fixes of #342 (findings 1 and 2 of discovery.md) on their way.

Statuses:

- **Proven**: a Lean theorem, checked by Lean's kernel, resting on no
  axioms beyond Lean's own (`propext`, `Classical.choice`, `Quot.sound`;
  CI checks this with `#print axioms`).
- **Checked by computation**: a program in this folder computed every case
  in a stated range. Not a proof beyond that range.
- **Held to both engines**: the model generated the cases, and both engines'
  shared conformance suite must give the same answers.
- **Not done**: written down so that nobody takes it for proven.

The model is what the engines do, written in Lean: a proof is about the
model. What ties the model to the code is reading (each definition names
the engine functions it follows) and, where marked, the cases both engines
are held to.

## Recovery (§11.3), `Vigil/Recovery.lean`

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| R1a | A launch being claimed means the run is alive | `held_launch_is_alive` | Proven |
| R1b | With no launch record, a held token means alive, whatever the boot | `held_token_is_alive` | Proven |
| R1 | A run that may be alive is never concluded idle, finished, crashed or abandoned | `maybe_alive_never_over` | Proven |
| R2 | A launch is abandoned only when nothing can claim it | `abandon_only_when_unclaimable` | Proven |
| R3 | `crashed` only when there is no outcome anywhere | `crashed_only_without_outcome` | Proven |
| R3b | `finished` only with an outcome | `finished_only_with_outcome` | Proven |
| R4 | `uncertain` only from a failed or missing process search | `uncertain_only_from_probe` | Proven |
| R5 | `idle` only with nothing left to account for | `idle_only_when_nothing_left` | Proven |
| R6 | Nothing from an earlier boot is alive unless its token is held | `earlier_boot_is_over` | Proven |
| — | The model and both engines conclude the same in all 960 cases | `tests/conformance/recovery/02-all.table` | Held to both engines |

**Limits.** R1 is stated for what the supervisor can pass: it reads the
token only when there is no launch record (Supervisor.ps1 and
supervisor.sh), so "a launch record past its grace, and a held token" never
reaches the function. Given those inputs, the function would say `abandon`.
R4 allows `uncertain` for a launch past its grace with no process search;
the supervisor always searches then. Whether the evidence is *read*
correctly (a held token is a live process, §11.2) is assumed, not modelled.

## Schedule (§7.9), `Vigil/Schedule.lean`

The decision is modelled over any schedule, given as "the latest slot at or
before a time". So these hold for `run_every`, `run_at` and cron alike, as
long as the schedule answers that question correctly.

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| S9 | A new job decides nothing; its cursor becomes now | `new_job_runs_nothing` | Proven |
| S5a | A slot is decided only when it is after the cursor, and becomes it | `decided_slot_after_cursor` | Proven |
| S6 | The slot decided is the latest one due | `decided_slot_is_latest` | Proven |
| S5b | While enabled, the cursor never moves back | `cursor_never_moves_back` | Proven |
| S5c | Disabling deletes the cursor | `disabled_deletes_cursor` | Proven |
| S5 | Over any run of ticks, slots are decided in increasing order, so none twice, whatever the clock does | `decided_increasing`, `no_slot_decided_twice` | Proven |

**Limits.**

- **Disabling, setting the clock back and enabling again runs a slot a
  second time.** Computed in `Schedule.lean` (the `example` at the end):
  slot 100 runs at 110; the job is disabled; the clock goes back to 90 and
  the job is enabled (`new`, cursor 90); at 110 the slot runs again. §7.8
  says a backwards clock change never re-runs a completed slot; §7.9 says
  re-enabling makes a job new. Together they allow this. It needs an
  operator to disable and re-enable a job across a clock set back. Not
  changed; the specification should say it.
- The on-time rule (`onTimeRule`) is written as the engines compute it,
  but the decision is proven for *any* on-time rule, so nothing about it is
  proven yet: that a slot skipped by a daylight saving change fires at the
  next tick (S7) is not done.
- The cursor is assumed to be what was last written (§12.3 writes it
  atomically). A cursor file damaged or edited by hand is outside the
  model; discovery.md finding 5.

## Cron, calendar and shift (§7.2, §7.10), `Vigil/Cron.lean`

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| S1 | An item `a-b/n` selects exactly the values from a to b a whole number of steps from a | `mem_item` | Proven |
| — | The two day fields combine by how they are written, not by what they hold | `example` after `dayMatches` | Proven (one case, computed) |
| S2 | An expression refused for naming no real date never matches one | `refused_never_matches` | Proven, one direction |
| S3 | The engines' calendar formulas give each day's date, day number and weekday | `checkCalendar`, `lake exe cases calendar` | Checked by computation, 1970 to 2400 (157,420 days) |
| S8 | A job's shift is below its interval and below 5 minutes | `shift_lt` | Proven |
| S4 | The cron searches find the next and latest slot | — | Not done |
| S7 | Daylight saving: a skipped time fires once, a repeated one once | — | Not done |

**Limits.**

- **S1** is about one item as the engines walk it. That the engines' text
  parsing turns `5,35 */2 jan-jun` into those items is read in the code
  and covered by the shared validation cases, not proven.
- **S2** proves only that what validation refuses never runs. The other
  direction, that what it accepts runs on some date, is not done: for
  29 February it depends on leap years, and around 2100, which is not one,
  the engines' four-year search limit meets it (discovery.md finding 3).
- **S3** is computation, not proof: beyond 2400 nothing is claimed. The
  engines take no dates before 1970.
- **S4** is not done: the searches walk minute by minute within a day, and
  day by day for at most 1,462 days. A proof would need the calendar (S3)
  proven, not computed. The shared schedule cases test the searches.

## Overlapping runs (§8, §9), `Vigil/Overlap.lean`

One tick for one job, as both supervisors handle a held run
(`supervisor.sh` and `Supervisor.ps1`, the loop over jobs and the admission
after it): accounting, admitting a held run once nothing is running, the
schedule's decision, admission.

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| O1 | A run starts only when none of the job is active | `start_only_when_free` | Proven |
| O2 | A run is held only behind another: one active, or the one the tick starts | `held_only_behind_a_run` | Proven |
| O3 | A held run starts at the first tick nothing is running, unless the job is disabled or its file missing | `held_starts_when_free` | Proven |
| O4 | A held run and a slot's run never both start in one tick | `held_and_slot_never_both` | Proven |
| O5 | Disabling the job drops what was held for it | `disabled_drops_held` | Proven |
| — | The schedule decides `run` only when nothing is active, `queue` only when a run is | `run_only_when_nothing_active`, `queue_only_when_running`, `fromSchedule_sound` | Proven |

**Limits.**

- "A run is active" is the accounting of §11.3, taken as given: O1 says no
  second run is *started* while the accounting sees one. If the accounting
  is wrong, so is the guarantee (the recovery proofs cover the decision,
  not the reading of the evidence).
- `vigil run`, which starts runs outside the tick, is not in this model:
  it is in `Launch.lean` (L1 to L3 below), which proves that two launches
  that both go ahead are never active together.
- A held run is dropped when its job's file is missing at the tick that
  admits it: computed in `Overlap.lean` (the `example` at the end). It
  went without a word; since #346 both supervisors log it, and §9 says
  so.
- A queue file from before backlog 58 has a `pending=` line, and the jobs
  it names are admitted at the next tick even while a run of theirs is
  active, past this model's O1. They still never run twice: the launch
  looks for the job's other launch records and tokens first, sees the
  active run's, and gives way (§8), counted as skipped. O1 is about the
  tick's decision; that last check is what stops a second run in every
  case, and is modelled in `Launch.lean`.

## The spool's bounds (§4.5), `Vigil/Spool.lean`

The age limit and the size cap, as both senders apply them before delivery
(`sender.sh`, `Sender.ps1`).

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| — | What is dropped, then what is kept, is the queue as it was, in order | `cap_split` | Proven |
| B1 | What is kept fits in `max_mb` | `kept_fits` | Proven |
| B2 | Nothing is dropped from a spool that fits | `nothing_dropped_when_fits` | Proven |
| B3 | No more is dropped than needed | `dropped_no_more_than_needed` | Proven |
| B4 | With the files in order, every file dropped comes before every file kept | `dropped_before_kept` | Proven |
| B5 | `max_age = 0s` drops nothing for its age | `no_age_limit` | Proven |
| B6 | Otherwise a file is dropped for its age exactly when its epoch is more than `max_age` old | `too_old_iff` | Proven |

**Limits, and what reading for them found.**

- §4.5 said the size cap drops "that queue's oldest files"; both senders
  drop the oldest across every backend's queue together. Since #346 the
  specification says what they do.
- "Oldest" is the order of the files' names, which start with their epoch:
  ten digits from 2001 to 2286, so a name order is a time order there.
  Assumed, not modelled.
- The total is what the file system reports at that moment, and files can
  arrive while the sender works: the cap is as of its start.

## Reloading the configuration (§16.1, §16.3, §16.5), `Vigil/Reload.lean`

The supervisor's decision, at each tick, of which configuration is in
force: the local file read again when it changed, `state/config.valid`
to fall back to, and in fetch mode the activation record. Validation is
taken as any pure function of the file's content (§16.3 says it is one),
so these hold whatever it accepts.

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| C1 | A rejected configuration is never in force, nor kept to fall back to | `step_good` (with `fallback_good`, `fromRecord_good`) | Proven, as PowerShell does it; bash since 1.5.17 |
| C2 | A rejected edit changes nothing in force: only the reload is marked failed | `rejected_keeps` | Proven, as PowerShell does it; bash since 1.5.17 |
| C3 | At startup an invalid configuration stops Vigil | `startup_stops` | Proven |
| C4 | Once a fetched configuration has been in force, jobs run only from a whole, valid activation record | `fetched_never_back` | Proven |
| C5 | A damaged or missing stored copy is never loaded | `damaged_never_loaded` | Proven |

**What reading for them found.** C1 and C2 did not hold for bash before
1.5.17, in two places. Both are computed in `Reload.lean` (the `example`s
at the end), over `stepBash`, which is the bash supervisor's decision as
it was, written the same way. Both are fixed in 1.5.17 (#349), with a
test in each suite for the first and §16.5 saying whose settings apply
while nothing runs.

1. **A rejected pointer file's settings are applied while waiting for a
   fetch.** With sources, before any usable activation record and with no
   local configuration to fall back to, nothing runs, under the settings
   of the local file: log and spool directories, instance, tick, tags.
   After an invalid edit of that file, bash takes them from the file just
   rejected (`_vigil_sup_config` parses it again, for the settings).
   PowerShell keeps the last valid one's. No job runs either way. Seen on
   Fedora: a pointer file given a `[log] dir` (refused, `E_POINTER_ONLY`)
   is logged as rejected, "the last valid one stays active", and the
   supervisor's log and `jobs.log` move to that directory at the same tick.
2. **`state/config.valid` can hold an edit that was never validated.**
   bash validates the local file, then copies it; an edit saved in
   between (a window of milliseconds) is what is copied. At the next tick
   that edit is read, and rejected if it is invalid, and bash falls back
   to the copy, which is the same edit, without validating it again: the
   rejected configuration is in force. PowerShell copies only what it
   validated, by digest, and reads the file again at the next tick
   otherwise. Runs are not affected: the bash worker validates the copy
   its launch names and refuses an invalid one, so the jobs of such a
   configuration fail instead of running.

**How they were fixed.** For the first, bash keeps what the last valid
local file said (in fetch mode, the pointer it read) and takes the
settings from that, not from the file just rejected. For the second,
bash copies the file to a temporary name, compares the copy's checksum
with the one it validated, and moves it to `config.valid` only if they
match; otherwise it keeps the old copy and reads the file again at the
next tick, as PowerShell does. One difference stays, inside that window
of milliseconds only: when the copy did not match and the next edit is
rejected, bash falls back to the older valid copy on disk, PowerShell to
the newer one it holds in memory. Both were validated; neither engine
puts a rejected configuration in force. On Fedora the bash suite gave
205 passed and 2 failed before the fix (the moved log directory, and
`jobs.log`), 207 passed after.

**Limits.**

- Each engine keeps the last activation record it read and reads it
  again only when it changes; the model reads it at every tick. The
  outcome is the same: an unchanged record gives the same answer.
- The fetcher's own validation, and what it writes, are not modelled:
  a record is taken as whatever it is, and C1 holds because the
  supervisor validates the copy it names again. §16.5 says it does.
- `state_dir`, which a reload does not apply (§16.1), is outside the
  model, as are the files deleted when the configuration goes local
  again.
- A `config.valid` edited by hand is outside the model, as for the
  cursor (discovery.md finding 5).

## Two launchers (§8), `Vigil/Launch.lean`

How a run is started when the supervisor and `vigil run` may start one of
the same job at the same moment: each writes its own launch record, lists
the job's launch records and then its tokens, and gives way if it saw
another (`vigil_launch_alone` and `Test-VigilLaunchAlone`, and their
callers). Time is a number, a file is there over an interval of it, and a
listing takes time too. All that is assumed of a listing is that it returns
a name there for the whole of it, and no name never there while it ran.

| Id | In plain English | Theorem | Status |
| --- | --- | --- | --- |
| L1 | Of two launchers, the second to write sees the first, or the first's run is over before the second's is claimed | `second_sees_first` | Proven |
| L2 | Two launches that both go ahead are never active at the same moment, whoever wrote first | `never_side_by_side` | Proven |
| L3 | Of two `vigil run`s that gave way to each other, one whose second look falls between the other's two records goes ahead | `earlier_sees_nothing` | Proven |

L1 rests on the order of the two listings: a worker's token is there
before its launch record goes, so a run whose record was renamed during
the records listing has its token there for the whole tokens listing that
follows. Listed the other way round, tokens first, a claim between the
two listings would be in neither.

**What reading for them found.** Both engines, in two places, before
1.5.18. Both are settled in #353.

1. **Under `on_uncertain = replace`, the supervisor passed over every
   token, not only the uncertain run's.** A `vigil run` that wrote and was
   claimed between the tick's look at the job and the supervisor's own
   launch record was in no listing the supervisor made, and the two ran
   side by side, beside the uncertain one (the `example`s under "launch
   records only"). It needs the uncertain run to end in that moment:
   while its token is there, `vigil run` refuses to start. Now the
   supervisor passes over the uncertain run's token alone, so L1 and L2
   hold for every other run. A new fault point, `launch.before_record`,
   pauses a tick just there, and both suites put a run by hand in that
   pause. On Fedora, over `main`'s engine with only the fault point
   added, the check failed (207 passed, 2 failed: the slot's run started
   beside the run by hand); with the fix, 209 passed.
2. **Two `vigil run`s that gave way to each other can both stay away.**
   Each waits `1 + (process id mod 10)/10` seconds before its second look.
   Where the two ids end in the same digit, one pair in ten, they write
   again at the same moment, see each other again, and both exit 4 saying
   another run is being started, though none is (the last `example`). §8
   said that two that gave way to each other "do not both stay away"; it
   now says when they can. The code is unchanged: any wait two processes
   choose can be the same, and L3 says what a difference in the waits
   buys.

**Limits.**

- "A run is active while its token is there" is §4.3 and §11.2, taken as
  given. A token marked concluded (Windows, §4.3, §11.4) counts as gone:
  every launcher passes over it, by design, though what holds it may live
  on.
- A launch record that cannot be deleted when its launcher gives way (it
  is held for a moment, by a scan) stays until the supervisor abandons
  it: other launchers give way to it meanwhile. That costs runs, never
  doubles one, and is not modelled.
- The supervisor never looks again: a slot whose launch gave way is
  counted `skipped`.
