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
