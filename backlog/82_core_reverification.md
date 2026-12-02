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
