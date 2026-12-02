# 82. What the second core verification found

The core was verified adversarially a second time on 2026-12-02, at 1.5.10:
every defect of the first verification (#266, #269) was run again, what the
core gained since was attacked (the shift, the sender's batch, no backend),
and so were the parts the first one listed and left (`vigil run` beside a
tick, fetching and activation, the spool's bounds).

The eight earlier defects are fixed on every shell they apply to, bash 3.2
included, and the two reasoned races are closed. Nine new defects were
reproduced, in throwaway roots, on bash 5.3 and 3.2 and on PowerShell 5.1
and 7. They are listed here. Each is to be fixed with a test that fails
first, in both engines.

## Scope

### A write of the supervisor's own that fails

The two engines do different things when one of the supervisor's own writes
fails, and both are wrong. The same fault, a cursor that cannot be written,
stops everything on Windows and repeats the job on bash.

1. **Windows: one write that fails inside a tick stops every job, and every
   `max_runtime`.** A tick is one `try` (`Supervisor.ps1`), and only the
   launches are caught on their own. A cursor, a concluded run's state, the
   supervisor's own events or `jobs.log` that cannot be written ends the
   tick there. Seen: a run 85 s past a 45 s limit, never stopped; no other
   job started again, the ones listed before the failing job included;
   `jobs.log` frozen; with `late_start_window = 0s`, every slot `missed`.
   A run decided and not started was started 87 s late once the write
   could be made again. Violates VIGIL-003, VIGIL-004, VIGIL-009 and 11.3
   ("One damaged file never stops the tick or another job").
2. **bash: a cursor that cannot be written starts the job again at every
   tick.** The cursor's write is not tested (`supervisor.sh`), and the run
   is started all the same, so the slot is still due at the next tick.
   Seen: 14 runs in 70 s. With a `[source.*]` in the configuration, a full
   state disk does it: the launch record is written as a group whose status
   is its last command's, so with every `printf` failing an empty record is
   published and the worker starts. Seen on a full filesystem: six runs in
   six ticks. Violates 7.9 (a slot is dealt with once).
3. **bash, no backend: a run whose final state could not be written is
   recorded `crashed`.** Its worker releases the token all the same, the
   supervisor's own write of the conclusion fails unchecked, and the
   no-backend rule (4.5) deletes the run's events "once its token is gone":
   the only record of how it ended. 4.3 says the spool file proves the
   outcome in exactly this case.

### Two launchers

4. **`vigil run` starts a run of a job beside a live one.** It looks for a
   launch record or a token, then launches, with nothing between the two
   steps; the supervisor has the same gap between accounting for a job and
   launching it. Seen: three to five runs of one job alive together from
   `vigil run` alone (bash 5.3, bash 3.2, PowerShell 5.1), and six beside a
   supervisor, one of them its own. Violates 8 and VIGIL-005.

### Fetching and activation

5. **A stored configuration is trusted by its name.**
   `state/configs/<sha256>.config` is copied only when no file of that name
   is there, and never checked against its name when read. Emptied (as a
   power cut can leave a file bash has just written), it is taken for the
   configuration: the same revision in `jobs.log`, with no job, and nothing
   logged. The next fetch does not repair it, and activates it. Both
   engines. Violates 16.5 ("Nothing is activated until everything it needs
   is present and verified") and VIGIL-010.
6. **A symbolic link in a `local` source is cached as a link** (Linux and
   macOS). `cp -R` keeps links, and the entry's digest covers regular files
   only. A job pinned with `sha256` whose file is a link out of the source
   runs whatever the link points to now, while the fetcher says "the last
   verified copy stays in use". A `current -> v1` link moved to `v2` is
   never noticed. Windows copies what a link points to.
7. **Forgetting a source deletes a running run's files.** The cache of a
   source no longer in the configuration is removed at once, without the
   look at runs in progress that the cache's own clean-up makes. Both
   engines. Violates 16.5 ("Activating a new revision never touches a
   running run or its files").

### The spool's bounds

8. **bash: the spool's size cap stops working at many files.** The cap
   measures the queues with one command over every file name, which the
   system refuses once they no longer fit a command line; the error is
   thrown away and nothing is dropped. Seen with 70,000 queued files.
   `max_age` still bounds the spool in time; `max_mb` does not, then.
9. **Waiting for a first fetch: the spool grows with nothing to bound it.**
   The supervisor writes its events every tick and starts no sender, and
   only a sender applies `max_age` and `max_mb`. Both engines.

## Decided

- **One rule for a failed write, in 21 and in both engines.** A write that
  fails is that step's alone: it is said in the supervisor's log, the tick
  goes on, every job is still accounted for and held to its `max_runtime`.
  What depended on the write does not happen: a slot whose cursor could not
  be moved is not run, and is looked at again at the next tick; a
  conclusion that could not be written is not concluded, and its evidence
  is kept.
- **A test hook that makes chosen writes fail** (22.4), so the rule is
  tested at every write, on every platform, without a full disk.
- **Launching is "write, then look, then give way"**, for the supervisor and
  for `vigil run` alike, as two supervisors already settle who owns a state
  directory (12.4).

## Done when

Each of the nine has a test that failed before its fix, in both engines
where both are affected; the specification says what a failed write does,
how two launchers exclude each other, and what a stored configuration and a
linked file are checked against.

## Found while fixing them

10. `on_uncertain = replace` replaces once. The run started beside an
    uncertain one writes the job's one state file under its own run id.
    From then on the supervisor sees only a token that is held: it takes
    the job for running, skips every later slot, removes the recovery
    record, and no longer lists the job under `UNCERTAIN`, for as long as
    the old process lives.
11. macOS: under a folder Spotlight indexes, `mdworker` opens a new
    `supervisor.lock` for a moment, and a supervisor that starts at that
    moment takes it for another supervisor and exits.
12. Windows PowerShell 5.1: a junction that loops, in a `local` source,
    leaves a staging tree the fetcher cannot delete, and every later fetch
    fails until `cache\staging` is removed by hand.
13. A stored configuration damaged after the supervisor has loaded it is
    read by a worker without the check of item 5, until the next fetch has
    written it again.

None comes from these fixes: 10 to 12 are in 1.5.10, and 13 is what the fix
of item 5 leaves. They are backlog 83.

## Closed

2026-12-02, in #331. All nine, in both engines where both are affected,
each with a check that failed before its fix.

**How "before" was run.** The supervisor's checks make a chosen write fail
with `VIGIL_TEST_WRITE_FAIL` (22.4.10), which the code before the fixes
does not have. So that code was run with the fault and nothing else
changed: on Linux and macOS behind an `mv` that fails for the paths a
check names (it published every file with `mv`); on Windows with the same
refusal at the top of `Write-VigilFileAtomic`.

- **1, 2, 3, 4 and 9**: one section of `supervise.sh` and of
  `Supervise.ps1` (22.4, tests 30 to 34). bash 5.3 and bash 3.2: 28 of its
  50 checks failed before, none after. Windows PowerShell 5.1: 21 of its
  49 before; PowerShell 7: 19; none after, on either.
  - 1: each job is dealt with on its own, each later step of the tick is
    guarded, the previous tick's time always advances, and a run a tick
    decided and did not start is lost with it. Before, with one job's
    cursor refused: thirty ticks failed, the jobs before and after it were
    not started, and a run past its `max_runtime` was never stopped.
  - 2: the cursor is written before anything is done for its slot, and a
    launch record is written whole or not at all. On a real full disk (a
    256 KB state filesystem in a container), with a source in the
    configuration: six runs in six ticks before, none after, and the log
    says why at each tick.
  - 3: a run is concluded when its outcome is in its state file, and until
    then its events stay, with the sender as with the supervisor. Found
    while fixing it: with a backend too, a sender took the events of a run
    whose worker could not write its final state, and the run was recorded
    `crashed`. On the same full disk: `crashed` before, `succeeded` after,
    with a backend and with none.
  - 4: every launcher writes its launch record, then looks, then gives way
    (8). Of six `vigil run` started together, several ran at once before,
    on bash 5.3 and 3.2 and on Windows PowerShell 5.1. There the race needs
    its timing, and on PowerShell 7 it did not show in the one attempt
    made, so `Supervise.ps1` makes three. The supervisor's look is checked
    with a launch record never claimed beside a run in progress: it
    started a second run before, on every shell.
  - 9: while it waits for the first fetch the supervisor drops from
    `incoming/` what has waited longer than `max_age`.
- **8**: the cap measures the queues a batch of names at a time.
  `backends.sh` queues 5,000 files with long names: 2 of its 3 new checks
  failed before, on bash 5.3 and 3.2.
- **5, 6 and 7**: `fetch.sh`: 24 of its 104 checks failed before, on bash
  5.3 and 3.2, none after. `Fetch.ps1`: 16 of its 29 new checks failed
  before, on Windows PowerShell 5.1 and PowerShell 7; all 96 pass after.
  - 5: a stored configuration is checked against its name whenever the
    activation record is read, and never loaded when it does not match.
    The supervisor says which copy it is, once, makes a fetch due at once,
    and looks at the copy again at every tick. The fetcher writes the copy
    again, and then the record that names it. On Windows the copy is now
    the file byte for byte; it was the file's text written out again.
  - 6: a `local` source is copied with `cp -RL`. Windows was not affected:
    `robocopy` copies what a link points to.
  - 7: a forgotten source's state and cache stay while any run is in
    progress, by the test the cache's own clean-up makes.

On the final tree every suite these touch passes on Fedora 44 (bash 5.3)
and macOS 12 (bash 3.2): conformance, `supervise`, `run-job`,
`run-accounting`, `crash`, `max-runtime`, `uncertain`, `precheck`,
`backends`, `webhook`, `feed`, `fetch`, `logs`, `unreadable` and
`config-edit`. The Windows suites ran in #331's checks, on both PowerShell
editions.

**What a release's notes should say changed**, beyond the defects:

- A job can be held under `UNCERTAIN` because its run's outcome could not
  be written (a full disk). Room on the disk releases it; `vigil resolve`
  has no part in it.
- `vigil run` can say `another run of <job> is being started at this
  moment; not starting` (exit 4). The supervisor says `not started:
  another run of it is being started`, and counts the slot `skipped`.
- A `local` source follows symbolic links. One that points nowhere, or
  back into its own tree, fails the fetch, and the last verified copy
  stays in use.
- Windows: a fetched configuration is kept byte for byte. One in UTF-16,
  which was taken by accident, is refused as it is on Linux and macOS
  (6.1): a host that has one active waits, after the update, until the
  file is ASCII.
