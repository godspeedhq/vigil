# 86. What fixing backlog 85 found

Sixteen findings from fixing backlog 85, left for a branch of their own.
Six came from an independent read of that branch (1, 3 to 6, 13), six
from the helper that did the Windows fetcher's part (7 to 12), four from
the work itself (2, 14 to 16). None is new in 1.5.13 but the three that
follow from its own fixes (3, 4, 14). Some were run or seen, and say so;
the others were read in the code, and are to be shown first. Each is to
be shown with a test that fails first, then fixed or shown not to need a
change, in both engines where both are affected, and the specification is
to say which.

## Scope

1. **Two ticks in one second, the first already sent.** Since backlog 85
   a file of Vigil's own events named by a later second carries that
   second, so two files that are in the spool together never say two
   things of one second. Where a sender has delivered the first before
   the second tick, the name is free again, and the second tick writes
   the same second: a store that keeps one value for a series at one time
   (Prometheus) keeps the first. As it always was. It takes a restart, or
   the reload after an update, in the very second of a tick, with a
   sender quicker than the new supervisor. The supervisor keeping the
   second its last events carried would close it. Read; the naming shown.
2. **Two runs of one job that end in the same second** give the job's own
   gauges two values at one time, and such a store keeps the first. Counts
   are summed for an OTLP backend already. Read.
3. **Windows: where the worker cannot mark a token.** A program a job
   left running holds the run's token, and the worker marks it concluded
   (4.3). Not where the final state could not be written; nor where the
   worker was ended between its final state and the mark; nor where the
   mark could not be written. The token is then held and not marked: the
   run is alive for as long as the program lives (shown as `starting`
   where the state is final), and the job is not started. The supervisor
   marking a held token whose run's own final state is there would close
   the second and the third. Read.
4. **Windows: a mark that outlives its token.** With `vigil run` and no
   supervisor, token and mark stay after the program has gone, until a
   supervisor accounts for the job (seen). A mark whose token went another
   way stays for good: after `vigil resolve`, when the worker deletes its
   own token later; or when the worker's delete fails on a moment's open
   of the token and the supervisor then deletes the token by its ordinary
   path (read). Clutter: run ids are not used twice.
5. **A forgotten source's cache, removed in part.** Removing a tree
   removes what it can. Where a file inside an entry is what cannot go,
   the entry's folder stays without the rest. If the source is named
   again before a later fetch has removed it, both fetchers see the
   folder and take the entry for whole: `not found` for its scripts,
   which holds back the configuration until the cache is removed by
   hand. So it was before, and so it is for an entry the fetcher's
   clearing-out could remove only in part. Read.
6. **The last source taken out.** When the source removed was the
   configuration's last, the configuration is local again, no fetcher is
   started any more, and that source's cache and state stay for good.
   Read.
7. **Windows PowerShell 5.1: a configuration file from a source, more
   than 260 characters down in the cache.** `source.<name>: <file> not
   found`, where PowerShell 7 fetches and activates it. Nothing is started
   from it, so both could read it by a path taken at any length. Run, at
   391 characters.
8. **Windows: a local script, of no source, at 260 characters.** `vigil
   run` on Windows PowerShell 5.1 says `file not found`, and pre-flight
   fails; on PowerShell 7 it says `could not start`, and pre-flight
   passes. The same in a root whose own path is written with a short name
   (`C:\Users\RUNNER~1\...`): the fetcher counts the name written out
   since backlog 85, and the worker, the supervisor and pre-flight still
   look for the file as it is written. Run.
9. **Windows: a fetcher that throws, beyond `fetch.next`.** It loses the
   `vigil.source.failures` it had counted by then, and leaves
   `cache\staging` until the next fetch starts. Several ordinary things
   still throw where they could fail one source: a cached script that
   cannot be read, a staging folder that cannot be emptied, a staged tree
   that cannot be moved, a source's state that cannot be written. And its
   reason carries PowerShell's wrapper (`fetch error: Exception calling
   "OpenRead" with "1" argument(s): "..."`). Read; the staging seen.
10. **Linux and macOS: what a copy that failed left in staging, where it
    cannot be removed.** The fetcher removes `cache/staging/tree` before
    every copy and does not look at whether it went: where it did not,
    `cp -RL` copies into what is left. Read.
11. **`Doctor.ps1` and its checks of speed, and of one day's log.** On a
    slow machine doctor warns that the shell takes more than a second to
    start, and four checks that expect no warning fail; one expects a
    cost of 0.67 to 0.68 of a core and got 0.69; and one counts the run
    end lines of one day's log, and fails when its runs cross midnight.
    Seen on the laptop the helper worked on; they pass on the runners.
12. **`(1 scripts kept)`.** `vigil uninstall` says so of one script, in
    both engines.
13. **`service.sh`, `fetch.sh`: two tools read names in the account's
    locale.** `tr` on macOS stops at a name that is not valid in it, on a
    volume that allows one; the count of scripts is given `LC_ALL=C` since
    backlog 85, the other uses were not looked at. Read.
14. **Windows: the route through pipes is tested for an ordinary job
    only.** Where the two kernel calls that give a job its files cannot
    be built, a program a job leaves running keeps the run, as before
    1.5.13 (24). Nothing checks that it still does, or that a machine
    which allows no dynamic code takes that route by itself: the stand-in
    is what takes it. And on Windows Server 2016, where a file is not gone
    until its last holder lets go, the two files of the job's output stay
    listed, deleted, for as long as such a program has them open. Read;
    not run there.
15. **Windows: the first ending of a process tree in a process comes
    seconds late.** The helper that reads the tree is compiled first: 3.4
    to 5.0 seconds on a fresh runner with PowerShell 7, 0.6 to 0.9 with
    Windows PowerShell 5.1, and an ending was seen 13 seconds or more
    after it was announced. Ending the job's own process before the
    compile would end it on time; what it started would still wait. Not
    done: where the helper cannot be compiled the tree is ended by
    `taskkill` from its root, which must be alive for that. To be thought
    through, with that case.
16. **Windows: a caller that reads `vigil run`'s output through a pipe
    waits for a program the job left running.** The program has every
    handle the worker could pass on, the caller's pipe among them. Seen.
    Said in 24; whether the worker can start a job with its own three
    handles and no other is the question.

## Done when

Each is either fixed with a test that failed before it, or shown not to
need a change, and the specification says which.
