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
