# 83. What fixing the second verification's defects found

Four findings from fixing backlog 82 (#331), left for a branch of their own.
None came from the fixes: the first three are in 1.5.10 as released, and the
fourth is what the fix of 82.5 leaves. Each is to be shown with a test that
fails first, then fixed, in both engines where both are affected.

## Scope

1. **`on_uncertain = replace` replaces once.** While an uncertain run's
   process still holds its token, the first slot starts a run beside it,
   as 11.4 says. That run's worker writes the job's one state file under its
   own run id, and from then on the state no longer describes the uncertain
   run: the supervisor sees a token that is held, takes the job for
   running, skips every later slot as "a run is still active", removes the
   recovery record, and stops listing the job under `UNCERTAIN`.
   `jobs.log` shows it `starting`, for as long as the old process lives.
   Seen on Linux at 1.5.10: nine ticks over a job due every two seconds,
   one run started, seven slots skipped, no recovery record left. To be
   looked at on Windows too. (82.10)
2. **macOS: a file indexer can be taken for the holder of a lock.** A
   supervisor that starts looks, with `lsof`, for another process that has
   `state/supervisor.lock` open. Under a folder Spotlight indexes (a home
   folder), `mdworker` opens the new lock file for a moment, and a
   supervisor starting at that moment says `another supervisor owns` the
   state directory and exits. Seen with the tests' roots under a home
   folder: one start in eight refused, at 1.5.10 as with the fixes; none
   seen under the system's own temporary folder, which is not indexed. A
   service manager starts the supervisor again, so a service recovers by
   itself, and a run token read the same way is only taken for held a
   moment longer. To decide: whether a reader should be told from a
   holder. (82.11)
3. **Windows PowerShell 5.1: a junction that loops, in a `local` source,
   leaves a staging tree the fetcher cannot delete.** `robocopy` follows
   the loop until Windows refuses the path. On PowerShell 7 the fetch fails
   and the next one recovers. On Windows PowerShell 5.1 every later fetch
   then fails with `Could not find a part of the path`, until
   `cache\staging` is removed by hand, even once the loop is gone. Seen
   while testing 82.6 on Windows 11; to be confirmed with a test. (82.12)
4. **A stored configuration damaged after the supervisor has loaded it.**
   The supervisor checks the copy against its name when it reads the
   activation record (82.5), and the fetcher at every fetch. Between the
   two, a worker reads the copy its launch record names without that
   check, so a run then fails to launch until the next fetch has written
   the copy again. And `vigil precheck` says "not fetched yet" for a copy
   that is damaged, not that it is; `vigil status` reads the record the
   same way. To decide whether the worker should check too, and to say the
   right thing. (82.13)

## Done when

Each is either fixed with a test that failed before it, or shown not to
need a change, and the specification says which.


## Decided

- **A run that was replaced is set aside.** It is accounted for apart from
  the job's latest run, from its record and its token alone, and concluded
  without the state file, which is a later run's (11.4).
- **One at a time.** `replace` starts one run beside an uncertain one, never
  a third beside two: a job under `replace` has at most two runs alive.
- **A worker leaves a state file that a later run has taken** (12.3).
- **A reader is not a holder of the supervisor's lock** (12.4). A run token
  is still held by any process that has it open, since a worker only reads
  its token: there a reader errs towards leaving a run alone.
- **A worker checks a stored configuration too, and the supervisor looks at
  it at every tick** (16.5). What is said of a damaged copy says that it is
  damaged, in `jobs.log`, `vigil run` and `vigil precheck`.

## Closed

2026-12-03, in #332. All four, in both engines where both are affected,
each with checks that failed before its fix. "Before" is the `app/` of
`main` at #331 under the new tests.

- **1**: `uncertain.sh` and `Uncertain.ps1`, five new jobs in a root of
  their own.
  - `k`: left uncertain, it is replaced at every slot, stays listed and
    posted, and is concluded once when its process goes, the state file
    staying the later run's.
  - `o`: its job set to `wait` while it is set aside holds the job; then
    `vigil resolve` concludes it.
  - `d`: a second run uncertain while the first still is: held, then
    replaced in its turn.
  - `l`: the run started beside it has not written its state yet: nothing
    is concluded at that tick. And its job set to `manual` since: held,
    once the run is over, until `vigil resolve`.
  - `g`: a real run, its worker alive, replaced: its worker ends it without
    writing over the later run's state, and it is not counted crashed.
  - bash 5.3 and bash 3.2: 22 of 94 checks failed before, none after.
    Windows 11, the new part of `Uncertain.ps1`: 23 of its 65 checks
    failed before on PowerShell 7.6 and on Windows PowerShell 5.1, none
    after on either.
  - Found while fixing it, and fixed with it: a worker that lived on after
    its run was replaced (or concluded by `vigil resolve`) wrote its final
    state over the later run's, and with it the deadline that run was held
    to; nothing may be started beside a run whose recovery record could
    not be written (`supervise.sh`, `Supervise.ps1`); and a job whose
    `on_uncertain` is changed while a run is set aside follows the new
    setting.
- **2**: `supervise.sh`: a process that reads `supervisor.lock` no longer
  stops a supervisor starting, and one that has it open for writing still
  does. With the record check of item 1, bash 5.3 and 3.2: 5 of the
  section's 11 checks failed before, none after. On macOS 12, on a root
  under the home folder with three jobs running: 8 of 150 supervisors
  started one after another were refused before, with `mdworker_shared`
  seen reading the lock file 216 times; none of 150 after, with it seen 506
  times. Windows was not affected (its lock is shared for reading only);
  `Supervise.ps1` has the same checks, so that it stays so: they passed
  before and after, and the three of the record check beside them failed
  before, on both editions (3 of the section's 8, none after).
- **3**: confirmed on Windows PowerShell 5.1, and not only for a loop: its
  recursive delete cannot remove a tree holding a path over 260 characters,
  so `cache\staging` stayed and every later fetch failed at its first step.
  The fetcher now removes trees with `Remove-VigilTree`, which falls back
  to the `\\?\` path. `Fetch.ps1`: six new checks; on 5.1 four of them and
  the check after them failed before, none on PowerShell 7; all 12 of the
  section pass after on both. bash was not affected: its suite already
  makes a loop, and `rm -rf` has no such limit.
- **4**: `fetch.sh` and `Fetch.ps1`. A copy that loses two lines and stays
  a valid configuration: a worker handed it does not start; under a running
  supervisor it is said at the next tick, a fetch is made at once and
  writes it again, and no run is made from it. bash 5.3 and 3.2: 15 of 119
  checks failed before, none after; before, 41 and 42 runs were made from
  the damaged copy. Windows 11, the section's 30 checks: 14 failed before
  on PowerShell 7.6 and 15 on Windows PowerShell 5.1, none after on
  either.

On the final tree every suite these touch passes on Fedora 44 (bash 5.3,
17 suites, 1,142 checks) and macOS 12 (bash 3.2, 16 suites, 1,092 checks):
conformance, `supervise`, `run-job`, `run-accounting`, `crash`,
`max-runtime`, `uncertain`, `precheck`, `doctor`, `backends`, `webhook`,
`feed`, `fetch`, `logs`, `unreadable` and `config-edit`, and on Fedora
`version-config`. The Windows suites ran in the pull request's checks, on
both PowerShell editions.

**An independent read.** A reviewer that had not seen the reasoning read
the branch before it was merged. No serious defect, and five smaller
points, all taken: a run set aside and then held under `manual` was listed
with the later run's verdict; 12.4 said more of Windows than is true (a
reader that does not let others write does stop a supervisor starting);
the Windows worker took a state file it could not read at that instant
for one that names no run; and two waits in the tests had too little
margin.

**One failure, not explained.** In the first run of #332's checks, on
PowerShell 7, an existing check of `Supervise.ps1` ("a timeout marker that
cannot be written: the run is stopped all the same") failed once. It has
not failed since: not when that job was run again, not in four more runs
of the suite on PowerShell 7, never on Windows PowerShell 5.1, and not in
60 runs of 60 of the test alone, on GitHub's Windows runners, with each of
the two editions and each of the engines before and after. It is backlog
84, item 6, and the test now prints what its root holds when it fails.

**What a release's notes should say changed**, beyond the defects:

- Under `on_uncertain = replace` a job now keeps its schedule for as long as
  the uncertain run lasts, each run counted in `possible_duplicates`. It
  ran once before, and then waited for the old process.
- `replace` never starts a third run beside two: a second uncertain run
  holds the job.
- `jobs.log` says `waiting for a fetch: the stored configuration is damaged
  (its content does not match its name)`, or `is missing`, where it said
  `waiting for the first fetch`. `vigil precheck` fails on such a copy.
- A worker can end with `final state not written: the job's state file is a
  later run's` in the job's log.

What fixing these found is backlog 84.
