# 84. What fixing backlog 83 found

Five findings from fixing backlog 83, and one failure that is not yet
explained, left for a branch of their own. None of the five comes from
those fixes: each is in 1.5.10 as released. Each is to be shown with a test
that fails first, then fixed, in both engines where both are affected.

## Scope

1. **Two ticks in one second share one events file.** The supervisor writes
   its own events to `spool/incoming/<epoch>-vigil_supervisor.events`, the
   epoch being the tick's second. Two ticks in the same second write the
   same name, and the second replaces the first where no sender has taken
   it yet: that tick's counts (`missed`, `skipped`, `crashes`) and the
   zeros that lower a gauge, which are sent once, are lost. One supervisor
   never ticks twice in a second, but a supervisor that stops and one that
   starts can (`vigil restart`, a reload after an update), and so can
   `vigil supervise --once` run twice. Seen in the tests of 83.1, which run
   one supervisor after another: `<m>.uncertain` stayed at 1 in the file
   backend after its job was no longer uncertain. Both engines. The
   sender's and the fetcher's own files are named the same way, and each is
   one process at a time.
2. **Windows PowerShell 5.1: a file too deep is left out of a `local`
   source's digest.** The entry of a `local` source is named by the digest
   of its files, listed with `GetFiles(..., AllDirectories)`. There, a file
   whose path in the copy is over 260 characters is left out of the list,
   with no error: `robocopy` has copied it, and nothing covers it. A change
   to that file alone is not a new entry, so it is not noticed. Seen in a
   unit check while testing 83.3 (one of two files listed; both with a
   `\\?\` path); PowerShell 7 lists both.
3. **Windows: forgetting a `git` source cannot remove its mirror.** A
   mirror holds read-only objects, and the recursive delete fails with
   `UnauthorizedAccessException`: by the code, the fetch that forgets the
   source fails once after it has activated, and `cache\<source>\repo.git`
   stays. Both editions. Seen in a unit check only, not end to end.
4. **Windows PowerShell 5.1: `vigil uninstall` cannot remove a tree too
   deep for a plain path.** Both ways it deletes (`Remove-Item -Recurse` and
   `rmdir /s /q`) fail on one. Since 83.3 such a tree is only there when a
   fetch was killed in the middle of a copy.
5. **A copy that fails does not always name the link.** The reason kept for
   a failed `local` copy on Windows is `robocopy`'s first line, cut at 200
   characters, so the link that loops or points nowhere is named only when
   the path before it leaves room.
6. **One check failed once, and is not explained.** In the first run of
   #332's checks, on PowerShell 7, `Supervise.ps1`'s "a timeout marker that
   cannot be written: the run is stopped all the same" found the run still
   `running` after thirty ticks, the supervisor having said that the
   marker could not be written. It has not failed since. The same commit
   passed when that job was run again; the suite passed on the commit
   after, and three more times in a row on PowerShell 7; Windows
   PowerShell 5.1 passed every time. The test alone passed 60 times of 60
   on GitHub's Windows runners in each of four combinations (PowerShell 7
   and 5.1, the engine of #332 and that of `main` before it), and eight
   of eight on a Windows 11 laptop. The runner was not slow in the run
   that failed: the tests before it took their usual time. Nothing in the
   forty runs before #332 shows the check failing, so it may come from
   83's changes, though reading them found no way it could: a run whose
   job is ended has its final state written by its worker or, failing
   that, by the supervisor at the next tick, and neither happened in
   ninety seconds. The suite kept nothing of the root, so there is
   nothing to read of that run. The test now prints the root's logs,
   state, locks and processes when it fails: to be read the next time it
   does.

## Done when

Each is either fixed with a test that failed before it, or shown not to
need a change, and the specification says which.

## Decided

- **A file of Vigil's own events is never written over** (4.5). It is named
  by its second or, where that name is still taken anywhere in the spool,
  by the first second after it that is free. Nothing else about the names
  changes. One function gives the name to the supervisor, the fetcher, the
  log forwarder and the sender.
- **A process tree is read again once it has been ended** (11.6, Windows),
  until a reading finds nothing new, eight times at most, each reading
  waiting for what was just ended to be gone.
- **Every file of a copy counts, and what the fetcher made it can move and
  remove** (16.5). On Windows the copy of a `local` source is listed and
  read by a path that is taken at any length. A tree that holds what is
  read-only, or what its owner may not write to, is made removable first,
  by the fetcher and by `vigil uninstall`, in both engines; a link is never
  followed for that.
- **A reason too long to keep keeps both ends** (16.5), for the line of a
  copy that failed, which names what stopped it last.

## Closed

2026-12-03, in #334. All six, each with checks that failed before its
fix, on both PowerShell editions, and on both bash shells where bash was
affected. "Before" is the `app/` of `main` at #333 under the new tests.
Items 2 to 5 were done on Windows by a helper in a worktree of its own;
the bash twins of 3 and 5, which it pointed out from reading `fetch.sh`,
were then shown on Fedora and macOS and fixed.

- **1**: `supervise.sh` and `Supervise.ps1`, in a root that waits for its
  first fetch, where no sender disturbs the spool. The name of every second
  of the next minutes is taken, for the supervisor's events and for the
  fetcher's, and one tick is made: whichever second it is in, it finds its
  name taken. Twice: with the names taken in `incoming/`, and then further
  on, in a backend's queue and in `fanout/`, where a sender would put the
  next file of that name over the one queued. Before, on bash 5.3, bash
  3.2, PowerShell 7.6 and Windows PowerShell 5.1 alike: 10 of the 14 checks
  failed. None after.
  - The fetcher's file was the same defect with one condition more: both
    ticks of the second start a fetcher. The log forwarder's is named
    through the same function now, with no test of its own: none could be
    made to fail without a sender in the way. The sender's could not be
    written over, since a sender takes what is in the spool before it
    writes its own; it uses the function for the sake of one rule.
  - Not changed: two ticks in one second still give their events the same
    time. Where a backend takes one value for a series at one time, the
    second tick's is what it keeps or refuses, as before when a sender had
    taken the first file in between.
- **2**: confirmed, on Windows PowerShell 5.1 only, and with two faces. A
  file in a directory past 260 characters was left out of the digest,
  without a word. A file whose own name took it past them was listed and
  could not be opened: every fetch of that source failed, with `Could not
  find a part of the path`. The copy is now listed and read by its `\\?\`
  path (Windows Server 2016, the oldest Windows Vigil runs on, has the
  .NET Framework that takes one). `Fetch.ps1`: seven checks, on a source
  with a file 255 characters down and one with a name of 254. Five failed
  before on 5.1, none on PowerShell 7; none after on either. bash was not
  affected: it lists the copy with `find`, from inside it.
- **3**: confirmed end to end on both editions, and wider than it was
  written down.
  - The mirror: with a real fetch of a packed repository, the fetch that
    forgets a `git` source failed after it had activated (`Access to the
    path 'pack-....idx' is denied`), and `repo.git` stayed. The suite had
    forgotten `git` sources before and never met it: over its mock's plain
    files git fetches a repository that is not packed an object at a
    time, and leaves those writable.
  - And any `local` source that holds a read-only file. `robocopy` copies
    attributes with the files, so such a source was fetched once: the
    copy made at its next check could not be removed, and that fetch and
    every one after it failed, until `cache\staging` was removed by hand.
  - `Remove-VigilTree` now takes the read-only attribute off whatever has
    it, in a tree the plain path could not remove. `Fetch.ps1`: nine
    checks. Five failed before, on 5.1 and on 7 alike; none after.
  - **bash had the twin**, for a directory its owner may not write to
    (`chmod 555`, or a whole source after `chmod -R a-w`): `cp` copies
    the mode, `rm -rf` takes nothing out of such a directory, and one
    cannot be moved to another place. With the source's own directory
    locked, its copy never reached the cache; with one inside it locked,
    the copy stayed in staging, the next one went into it, and at its
    third fetch the source's scripts were "not found", for good. `vigil
    uninstall` failed on such a cache. The copy's own directory is now
    made writable for its owner, and where `rm -rf` cannot remove a
    tree, its owner is given the right to write to all of it first.
    A mirror was never affected there: `rm` needs the directory's
    permission, not the file's.
- **4**: confirmed. On 5.1 `Remove-Item` removes nothing past 260
  characters, and the detached `rmdir /s /q` that finishes an uninstall
  gives up on a tree 64 directories deep whichever PowerShell started it:
  the root stayed, uninstall having said "removed Vigil; the last files
  go in a few seconds". What `Remove-Item` leaves goes by
  `Remove-VigilTree`, and the detached `rmdir` and `del` are given `\\?\`
  paths. `Init-Uninstall.ps1`: six checks, on a root with a tree a hundred
  directories down, with and without a file of it held open, and with
  `--keep-config`. Three failed before on 5.1, two on 7; none after. bash
  was not affected by depth.
- **5**: confirmed, on both editions and in bash. The reason of a copy
  that fails now keeps the first 80 characters and the last 115 of a
  line longer than 200, with ` ... ` between: what failed, and the end of
  the path, where the link is. For the copy only: the lines of git and
  sftp say the most first, and are cut as before. `Fetch.ps1`: four
  checks, on a link that points nowhere and one that loops, each three
  directories down; the two that look for the link's name failed before,
  on each edition; none after.
- **3 and 5 in bash, counted together**: `fetch.sh` has eight new checks,
  and `init-uninstall.sh` four. Before, on bash 5.3 and bash 3.2 alike:
  11 of `fetch.sh`'s 127 failed, the eight and three older ones that
  what was left in staging took with it, and 3 of `init-uninstall.sh`'s
  44. None after.
- **6**: explained, and it was a defect of Vigil's, on Windows, and an old
  one: not of #332.
  - **What it was.** A run past its `max_runtime` is stopped by reading its
    job's process tree and ending it from the root down. A program the job
    started while the tree was being read was in no list made before, and
    was not ended. With its parent gone it lived on, holding the run's
    token and the pipes of its output: the run's worker waited for that
    output and never wrote the final state, and the supervisor, which
    proves a run's processes through its job process, held the run as
    uncertain, "killing nothing". A script that runs one program after
    another, as the tests' jobs do with `ping`, does this within
    milliseconds.
  - **How it was found.** The test alone, 240 times, had not failed. So it
    was repeated on GitHub's Windows runners with what the root holds
    printed when it fails: the five tests around it, the whole suite, and
    twelve runs past their `max_runtime` at once, sixty rounds a job. Of
    4,320 such runs on PowerShell 7, 14 stayed `running`, 8 of them with
    the engine as it was before #332; none of 720 on Windows PowerShell
    5.1. The check that had failed in #332 failed again, once in 56 rounds,
    with the engine before #332. Every time the root held the same thing: a
    `ping` whose parent was the run's job process, started in the instant
    the tree was ended, its one thread waiting for an answer from a console
    host that had been ended with the tree. It would have waited for ever.
  - **The fix.** The tree is read again after it has been ended, and what
    was started meanwhile is ended too, until a reading finds nothing new.
    The members already ended are still held open, so their pids are still
    theirs, and a child is believed, as before, only once it is open,
    started after its parent, and still that parent's. Each reading waits,
    two seconds at most, for what was just ended to be gone, since a
    process ended in the middle of starting a program finishes that first;
    and a tree still growing at the eighth reading is said.
  - **The checks.** `Max-Runtime.ps1` ends the tree of a script that starts
    programs as fast as it can, while it is at it. Before, in three runs:
    69 to 108 of them left on PowerShell 7, 212 to 335 on Windows
    PowerShell 5.1. None after. On the runners, with the fix: no run left
    `running` in 5,760 on PowerShell 7 and 1,440 on 5.1, the five tests 56
    rounds without a failure, and the whole suite fifteen times.
  - **bash** was not affected: it signals the job's process group, with
    TERM and then with KILL.
    `max-runtime.sh` gains a job that keeps starting children, which is
    stopped with all of them, before and after (21 checks, both shells).

On the final tree every suite these touch passes on Fedora 44 (bash 5.3,
18 suites, 1,210 checks) and macOS 12 (bash 3.2, 17 suites, 1,160 checks).
The Windows suites ran in the pull request's checks, on both PowerShell
editions.

**Found on the way, and fixed here: two checks of `Supervise.ps1` that
depended on an instant.** Ten runs of the suite in a row showed each once.
The helper that writes the list of writes to refuse did so while Vigil had
the file open; and "one worker, one token" counted launch records in the
moment a worker deletes its own while still holding it. Neither is in
Vigil. The clean-up of `Fetch.ps1`, `fetch.sh` and `init-uninstall.sh` now
removes a root that holds what the new checks put there.

**An independent read.** A reviewer that had not seen the reasoning read
the branch before it was merged. Nothing that loses a run or reaches
outside the tree it is given, and four things in the fixes themselves,
all taken:

- A file of Vigil's own events could still be written over once a sender
  had moved it on: the name was looked for in `incoming/` only. With a
  backend that is down and a one-second tick, the first form of the fix
  moved the loss to the tick after. The second round of the check for
  item 1 is what shows it: 4 of the 14 failed on the branch as it was.
- On Linux and macOS a `local` source whose own directory cannot be
  written to was still never fetched: all six checks of that part failed
  on the branch as it was, once they locked the source's directory too.
- On Windows the reading that follows the ending of a tree could come
  before a program its root was in the middle of starting. Each reading
  now waits for what was just ended to be gone. Not shown: it is a few
  milliseconds wide, and the repeats on the runners had not met it.
- On Linux `chmod -R` follows a link it is given, so `vigil uninstall` of
  a root that is a link it cannot remove would have made what the link
  points to writable for its owner. A link is left alone.

It also made three tests say more exactly what they show: the tree of
`Max-Runtime.ps1` is known to be still growing when it is ended, and
`fetch.sh` reads a directory's mode and no longer looks for `cp`'s words
in English. Three things it found are not of this work: backlog 85, items
8 to 10.

**What a release's notes should say changed**, beyond the defects:

- On Windows, a job stopped at its `max_runtime` could stay `running`, and
  never run again, when its script was starting a program in that instant:
  one run in about three hundred in our repeats. It no longer can.
- Two supervisors that tick in the same second no longer cost the first
  one's counts.
- A `local` source that holds a read-only file (Windows) or a directory
  that cannot be written to (Linux, macOS) no longer stops being fetched
  after its first check or its second, and `vigil uninstall` removes a
  cache that holds one.
- On Windows, forgetting a `git` source removes its mirror.
- Windows PowerShell 5.1: a `local` source with files more than 260
  characters down is fetched whole, and `vigil uninstall` removes a tree
  that deep.
- The reason of a copy that failed can read `<its first 80 characters>
  ... <its last 115>`.
- The supervisor's log can say `its tree was still growing after eight
  readings; what it started last may be left`, of a run it stopped.

What fixing these found is backlog 85.
