# 85. What fixing backlog 84 found

Eleven findings from fixing backlog 84, left for a branch of their own.
The first eight are in 1.5.10 as released; the ninth is what 84.1 leaves
of its own subject; the last two were met in tests. The first was run;
the second was run once, by hand; the eleventh was seen twice in the
checks; the others were read in the code, three of them by an independent
read of 84's branch, and are to be shown first. Each is to be shown with
a test that fails first, then fixed or shown not to need a change, in
both engines where both are affected, and the specification is to say
which.

## Scope

1. **Windows: a job that leaves a program running keeps its run
   "running".** A worker on Windows reads its job's output through pipes,
   and waits for them to end before it records the run. A program the job
   started and left behind (`start /b`, a service it launched by hand) has
   those pipes too, unless it was given other output: so the run stays
   `running`, with no final state, until that program ends, and its
   `duration_seconds` counts the program's time. Past `max_runtime` nothing
   can be proven to be the run's any more, the job's own process being
   gone, and the run is held as uncertain for as long. On Linux and macOS
   the job's output goes to files, and the run is recorded when the job's
   own process ends. Seen with `vigil run` on a job that starts `ping -n 20`
   in the background and exits at once: 0 seconds on Fedora 44, the run
   `succeeded`; 20 seconds on Windows 11, `running` all the while, then
   `succeeded` with a duration of 20. Found while explaining 84.6, which
   was the same thing by accident: a program the supervisor's own ending
   of a tree had left behind.
2. **Windows: a job whose own script is more than 260 characters down in
   the cache.** On Windows PowerShell 5.1 the fetch fails with
   `source.<name>: <file> not found`, which holds back the whole
   configuration; on PowerShell 7 the fetch succeeds and the run fails with
   `could not start ... The system cannot find the file specified`. Seen
   once, by hand, with the fixes of 84.2 in place: they make such a file
   count in the entry's digest, not run.
3. **Windows PowerShell 5.1: two more listings by a plain path.** `vigil
   doctor`'s check of permissions (`Doctor.ps1`) and the count of scripts
   `vigil uninstall` says it keeps (`Service.ps1`) list a tree the way the
   digest of 84.2 did, and by the code leave out what is in a directory
   past 260 characters. Read, not run.
4. **Forgetting a source forgets it before its cache is gone.** Both
   engines remove the source's state, then its cache. Where the cache
   cannot be removed for a reason of the moment (on Windows, a file of it
   held open), nothing names the source any more, and by the code no later
   fetch tries again: the cache stays. Read, not run.
5. **Windows: a fetcher that throws writes no `fetch.next`.** By the code
   the supervisor then starts a fetch at every tick for as long as the
   cause lasts, where a fetch that fails in the ordinary way comes back at
   its sources' next check. Read, not run.
6. **Linux and macOS: a file with a newline in its name in a `local`
   source.** The copy is listed with `find`, a name a line, to make the
   entry's digest: such a name is read as two, neither of which is a file,
   and by the code the file's content is then not in the digest. Read, not
   run.
7. **"Read-only once complete."** §12.1 says so of a `git` entry in the
   cache. Neither engine makes one read-only; it is not written to again.
   To say what is meant.
8. **Windows: what a copy that failed left in staging is added to by the
   next source of the same fetch.** bash removes `cache/staging/tree`
   before every copy; the Windows fetcher does not, and `robocopy` and the
   unpacking of a `git` archive both add to what is there. A `local`
   source that fails, then a `git` source with a new commit, leave an
   entry for that commit that holds the first one's leftovers too; and an
   entry named by its commit is used again once the first is repaired. A
   fetch in which anything failed activates nothing, so the files matter
   only where a job names one. Read, and the adding shown by itself; not
   shown end to end.
9. **Two ticks in one second give a backend two values at one time.**
   Since 84.1 the events of both ticks reach the backends, each gauge
   twice with the same time, where before only the second tick's did. A
   store that takes one value for a series at one time may refuse the
   second, and Vigil counts what a backend refuses as rejected. To be
   looked at with such a backend: none was at hand.
10. **`Init-Uninstall.ps1`: two checks that depend on three seconds.** The
    checks of 84.4 that hold a file open let it go when `vigil uninstall`
    has exited, and the cleanup that follows starts three seconds after
    uninstall started it: a PowerShell that took longer than that to exit
    would fail them. They have passed in every run so far.
11. **PowerShell 7: a hung sender ended too late.** `Backends.ps1`'s "hung
    sender: recorded timed_out" failed twice in pull requests' checks, on
    2026-12-02 and on 2026-12-03, on PowerShell 7 both times and with the
    engine before 84 the first time. The supervisor's tick said it was
    ending the sender's process tree; the sender went on for thirteen
    seconds, until its three backends had each timed out, and recorded
    `failed`. No ending was said to have failed, and the tick did not
    return in that time. What the tick did in those seconds is to be
    found: the first ending of a tree in a process compiles the helper
    that reads the tree (`Add-Type`), which is what is suspected. If it is
    that, a `max_runtime` on Windows is enforced that much later the first
    time a supervisor enforces one.

## Done when

Each is either fixed with a test that failed before it, or shown not to
need a change, and the specification says which.
