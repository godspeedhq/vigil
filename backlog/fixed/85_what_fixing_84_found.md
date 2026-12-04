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

## Decided

- **A run is its job's own process** (4.3), on every platform. It ends
  when the process the worker started ends, whatever that process started
  and left running. The program is left alone, its output too; it is not
  the run's, and does not keep the job from running again.
- **A job's output is two files on Windows too** (4.3), not pipes. The
  worker makes them its own standard output and error for the instant it
  starts the job, through two kernel calls built in memory, and reads them
  by name once the job's own process has ended. Pipes remain for where the
  two calls cannot be built.
- **A token marked concluded is no run's** (4.3, 11.4). The worker marks a
  token it cannot delete, as `vigil resolve` already did; whatever looks
  for a run passes over it.
- **A file of Vigil's own events carries the second it is named by**
  (4.5), as the events of every other file in the spool do.
- **A source is forgotten cache first** (16.5). Its state goes only once
  its cache has, and meanwhile says nothing of a last successful check.
- **A name ends where the file system ends it, and a path is taken at any
  length** (16.5, 16.7, 18.8): what lists files for a digest, for `vigil
  doctor` or for a count reads names to the NUL that ends them on Linux
  and macOS, and by `\\?\` paths on Windows.
- **A job's script is started from 259 characters at most on Windows**
  (16.5), whatever its runner. One further down in the cache is refused by
  the fetch, on both PowerShell editions.
- **A fetcher leaves `fetch.next` whatever becomes of it** (16.5).
- **The first ending of a process tree in a process is not made faster**
  (10.3). `max_runtime` was never more exact than a tick is quick; what the
  compile before the first ending takes is said there, as measured.

## Closed

2026-12-04, in #338. All eleven: ten fixed, each with checks that failed
before its fix, and one (11) found and left as it is, with its test made
sound. "Before" is the `app/` of `main` at #337 under the new tests.
Items 2, 3, 5, 8, 10 and the Windows half of 4 were done by a helper in a
worktree of its own. An independent reviewer then read the branch without
having seen the reasoning: item 1 was done a second time because of what
it found, and so were smaller things below.

- **1**: confirmed, on both PowerShell editions, and fixed twice.
  - The first way kept the pipes and stopped reading them two seconds
    after the job's own process had ended. The run was right. The program
    was not left alone: a pipe whose reader has gone fails whoever still
    writes to it, and once the worker had exited, a batch file was ended
    at its next line and a Python program at its next print. The checks
    used `ping`, which carries on, and passed. The reviewer ran a program
    that minds, and it died.
  - So the job's output is two files now, as on Linux and macOS. The
    worker makes them its own standard output and error for the instant
    it starts the job (`GetStdHandle`, `SetStdHandle`, built in memory as
    the boot id's call is: 46 to 61 ms here), waits for the job's own
    process, reads the files beside whatever still has them open, and
    deletes them. Nothing is waited for after the job's process, and
    nothing is cut.
  - The token: a held file cannot be deleted on Windows, and the program
    has the token too. The worker marks it concluded, with the mark
    `vigil resolve` left beside one. The supervisor and its launchers
    passed over a marked token already; the sender, the supervisor's
    clearing of the spool, `vigil run`, the fetcher (which took it for a
    run in progress, and so collected and forgot nothing for as long as
    the program lived), a replaced run's accounting and `vigil
    uninstall`'s list do now.
  - `Run-Job.ps1`, by `vigil run`: nine checks, with a batch file for the
    program that writes a line every two seconds and notes that it has.
    With the engine of main 5 failed; with the first way 2 (the program
    stopped writing); none now, on Windows PowerShell 5.1 and PowerShell
    7. `Supervise.ps1`, under a supervisor, with a `max_runtime` the
    program outlives: six checks; 4 failed with the engine of main, 3
    with the first way (the program stopped writing, and let go of its
    token). `Uncertain.ps1`, a replaced run whose token is marked and
    held: three checks, 2 failed with either earlier engine.
    `Init-Uninstall.ps1`, what has a concluded run's pids: two checks,
    1 failed with either. These on fresh GitHub runners, both editions.
  - `run-job.sh` and `supervise.sh` have the same checks, with a shell
    script that stops at a line it cannot write: six and four. They
    passed before on bash 5.3 and bash 3.2, and pass now. Linux and macOS
    needed no change.
  - Where the two kernel calls cannot be built, the output goes through
    pipes as before, and a program left running keeps the run (24).
    `VIGIL_TEST_NO_DYNAMIC_CODE` takes that route in a test (22.4.11).
- **2**: confirmed, and measured (Windows 11, long paths not enabled). The
  limit is the whole path: 259 characters start, 260 do not, whether the
  name or the folders are long. A batch file past it never starts, not
  by a `\\?\` path either. A script starts only where its runner takes
  such a path: `pwsh.exe` does, `powershell.exe` does not. Windows
  PowerShell did not find the file and said `not found`; PowerShell 7 let
  the fetch through, and the runs failed (`could not start`, or exit code
  -196608 from `powershell.exe`). The fetch now refuses it on both, with
  the file, its length in the cache and the limit. That also refuses the
  one case that ran, a script by `pwsh.exe` under PowerShell 7: one rule,
  so that a configuration is taken or refused alike on every host.
  `Fetch.ps1`: nine checks; 2 failed before on 5.1, 5 on PowerShell 7.
- **3**: confirmed on Windows PowerShell 5.1: a plain listing gave six of
  eight entries, and `Get-Acl` did not find a file past 260 characters.
  `vigil doctor` lists and reads by `\\?\` paths, and `vigil uninstall`
  counts by one. `Doctor.ps1`: four checks, 3 failed before on 5.1.
  `Init-Uninstall.ps1`: two, both failed on 5.1. None failed on
  PowerShell 7, which was not affected.
- **4**: confirmed in both engines. Windows: with a file of the cache held
  open, the fetch that forgot the source failed in the removing, its
  state already gone, and the cache stayed. `Fetch.ps1`: four checks, all
  failed before on both editions. Linux and macOS: with nothing to be
  taken out of `cache/` for one fetch, 3 of 4 checks in `fetch.sh` failed
  before on both shells. The reviewer added what the fix had opened: the
  supervisor reports the age of the last successful check of every
  source that has one, so a source being forgotten would have reported a
  growing one for as long as its cache stayed. Its state now stays
  without that time.
- **5**: confirmed on Windows, by holding a cached script open, and then a
  file in `cache\staging`: no `fetch.next`, and a fetch at each of the
  two ticks that followed. `Fetch.ps1`: seven checks, 5 failed before on
  both editions. The helper's reading found the bash twin: a fetcher that
  cannot make its staging folder returned before `fetch.next` was
  written. `fetch.sh`: four checks, 2 failed before on both shells.
- **6**: confirmed on bash 5.3 and bash 3.2. The copy is listed with names
  ended by a NUL (`find -print0`, `sort -z`, `read -d ''`). The digest of
  a tree with no such name is what it was. `fetch.sh`: three checks, 2
  failed before. Two more listings read names a line: `vigil doctor`
  passed over such a file that anyone may write to, and `vigil uninstall`
  counted such a script as two. `doctor.sh`: two checks, both failed
  before; `init-uninstall.sh`: its count, wrong before. A listing that
  fails now fails the copy, where it would have given every tree the
  digest of nothing.
- **7**: said: a `git` entry is "never written to again once complete".
- **8**: confirmed end to end: with a file of a `local` source held open,
  the entry of the source checked after it, `local` or `git`, held the
  failed copy's files, and the commit's entry still did once it was
  used. `Fetch.ps1`: six checks, 3 failed before on both editions. An
  entry that was polluted before this fix stays as it is until nothing
  names it.
- **9**: looked at, with Prometheus 3.15 through its OTLP receiver, on
  Fedora. It refuses nothing, and Vigil counted nothing as rejected: it
  keeps the first value it is given for a series at one time, and drops
  the later one without a word. With two ticks in one second, the first
  while a run was in progress and the second once it had ended, it held
  `vigil.supervisor.workers` at 1 for that second, until the next tick,
  three seconds on, said 0. So a file of Vigil's own events that is
  named by a later second carries that second: with the same two ticks
  it holds 1 at the first second and 0 at the next. `supervise.sh` and
  `Supervise.ps1`: the four checks of backlog 84 on what such a file
  carries, and one new one on the stamping by itself. All five failed
  before on both bash shells and both PowerShell editions. What this
  does not reach is in backlog 86.
- **10**: the two checks let their file go when `vigil uninstall` says
  that the last files go, and wait two minutes for the cleanup. With a
  stand-in that takes six seconds to exit, 2 of the 4 checks failed
  before on each edition; none now.
- **11**: found. The supervisor's log announces an ending before the
  helper that reads the tree is compiled, and the compile comes before
  anything is ended. On fresh GitHub runners the first compile on a
  machine took 3.4 to 5.0 seconds on PowerShell 7 and 0.6 to 0.9 on
  Windows PowerShell 5.1 (six machines each), and each later one a few
  tenths of a second at most. In the run that failed, the ending came 13
  seconds or more after it was announced, and the sender had given up by
  itself after 15. The engine is not changed: `max_runtime` is enforced
  at ticks. `Backends.ps1` gives each request 30 seconds, as
  `backends.sh` always has, and says how late the ending may be: a
  minute. On a laptop whose ticks take ten seconds, with the compile made
  20 seconds slower, the old check failed as on the runners, and the new
  one passed.

The whole of the bash suites ran on Fedora 44 (bash 5.3) and on macOS 12
(bash 3.2): 18 suites, 1,235 checks, none failed. The whole of the Windows
suites ran in the checks of the pull request, on Windows PowerShell 5.1
and PowerShell 7.

**An independent read of the branch**, by a reviewer that had not seen the
reasoning, found the first way of item 1 wrong (above), and:

- three places that still took a marked token for a run: the fetcher, a
  replaced run's accounting, and `vigil uninstall`'s list;
- the growing check age of a source that is being forgotten (item 4);
- that nothing bounded the lateness in item 11's test any more, and that
  its cause was said to be found where it was only suspected;
- two tests that read the state again after their wait, and could read
  the next run's; and tests that needed WMI, which is refused to a
  network logon;
- in the bash engine: a reason read through a file that might not be
  there, a listing that could fail to the digest of nothing, a temporary
  file left by a stamp that failed, and `tr` in the account's locale.

All taken. What it found and this does not take is backlog 86, items 1, 3
to 6 and 13.

**What a release's notes should say changed**, beyond the defects:

- Windows: a job that starts a program and leaves it running is recorded
  when its own process ends, and keeps its schedule. What the program
  writes after that is no longer logged as the run's output.
- Windows: a job's script more than 259 characters down in the cache is
  refused by the fetch. On a host whose Vigil runs under PowerShell 7
  this refuses a configuration that was activated before; of such jobs
  only a script run by `pwsh.exe` ran.
- A source taken out of the configuration whose cache cannot be removed
  is said in the fetcher's log at every fetch until it can.
- When two supervisors tick in one second, the second one's own events
  carry the next second.
- `vigil doctor` may warn of a file it did not look at before: one more
  than 260 characters down (Windows PowerShell 5.1), or with a newline
  in its name (Linux, macOS).
- Windows: an entry of the cache that a failed copy had added to before
  this fix stays as it is until nothing names it; deleting `cache\` is
  safe.
- A new stand-in for the tests, `VIGIL_TEST_NO_DYNAMIC_CODE`, which
  pre-flight refuses.

What fixing these found is backlog 86.
