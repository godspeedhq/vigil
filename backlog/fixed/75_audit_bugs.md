# Bugs the docs audit found

The docs and comments audit (#311) compared every comment with its code and
the bash and PowerShell twins with each other. These are behaviour, not
words, so they were left for a branch of their own. Each one is to be
confirmed first: a test that fails, then the fix.

## Scope

### Vigil: the twins disagree

1. `logs.sh:511-512`: an unreadable checkpoint leaves the offset empty, so
   every run reports `checkpoint_reset` and forwards nothing. `Logs.ps1:584`
   starts again at 0, as SPECIFICATION 13.4.4 says.
2. `logs.sh:803-805` takes `failures` and `next_try` as they are;
   `Logs.ps1:500` checks them.
3. `logs.sh:330,388` reads an epoch of 0 as "no time"; `Logs.ps1:286` does not.
4. `fetch.sh:350`: `git archive | tar` has no time limit; `Fetch.ps1:366` has one.
5. `Fetch.ps1:71` and `fetch.sh:74` read an activation record line of fewer
   than four fields differently.
6. `Secrets.ps1:260`: `store:` without a `/` throws in Substring;
   `secrets.sh:160` does not (validation may catch it first).
7. `Prom.ps1:66` and `prom.sh:43`: a value such as `5-` is a counter in bash
   and a gauge on Windows; ties sort differently; awk's `%.0f` loses
   precision above 2^53.
8. `app/vigil:120`: the usage text leaves out `pack verify` (`vigil.ps1:169`
   has it).
9. `vigil precheck` shows the update notice in bash only (`app/vigil:159`,
   `vigil.ps1:211`).
10. `vigil status`: bash passes its exit code on (`app/vigil:368`); Windows
    always exits 0 (`vigil.ps1:403`).
11. `Supervisor.ps1:742`, `Worker.ps1:809,934` throw when a marker or state
    file cannot be written; bash logs it and goes on (`supervisor.sh:142`,
    `worker.sh:548,703`).
12. `worker.sh:571-588` and `Worker.ps1:831` check a missing program and a
    missing file in the opposite order.
13. `Worker.ps1:497-527` drops trailing empty output lines; bash keeps them.
14. `validate.sh:1099` and `Validate.ps1:1022` treat a repeated `type` in
    `[log_destination]` differently.
15. `stores.sh:886` sends a GCP payload raw, `Stores.ps1:738` as UTF-8.
16. `pack.sh:407` counts folders, `Pack.ps1:384` files only.
17. `precheck.sh:337` and `Precheck.ps1:269` check in a different order.
18. `vigil uninstall --keep-config` keeps `packs/` but says it kept only
    `config` and `scripts` (`service.sh:692-696`, and its Windows twin).

### Packs

19. jenkins `windows/status.ps1:88`: `-TimeoutSec 60` where Linux has
    `curl -m 30`; three requests can outlast `max_runtime` (50s).
20. jenkins `linux/status.sh:100`: an HTTP 403 is "login refused"; the other
    jobs say "may not read".
21. jenkins `plugins.sh:149` and its Windows twin: when `/updateCenter`
    fails, `sites` is dropped silently and the job still exits 0.
22. jenkins: jobs that never succeeded sort last, where the README says the
    longest without a success come first.
23. iis `windows/log.ps1:135`: an `IIS_LOG_DIR` that cannot be listed gives
    `log_readable 1` and `sites_logging 0`, not `log_readable 0`.
24. postgres `size.sh:41` (Linux, macOS) and `windows/size.ps1`: a database
    name with a space breaks the name and value apart.
25. rabbitmq `quorum.sh`: `role=member` can be printed, which the header does
    not name; an apostrophe missing in a quoted awk program.
26. wireguard `linux/peers.sh`: byte totals printed with awk `%d`; an old
    mawk may clamp past 2^31.
27. Unused helpers copied from other packs: `_haproxy.sh`, `_phpfpm.sh`
    (`*_ACCESS_LOG`, `*_CACERT` no job sets), `_iis.ps1`, and the awk
    `epoch` in restic `stats.sh:122-134`.
28. Runtime messages still pointing to `packs/README.md` for setup:
    `tools/jvm/_client.java:751`, `tools/kafka/_client.java:258` (a change
    rebuilds the clients' jars).
29. The `docs =` links in older packs point to `packs/README.md#<pack>` (base's
    anchor is dead); newer packs link their own page.

## Done when

Each is either fixed with a test that failed before it, both twins alike,
or shown not to be a bug, and the packs changed get a version.

## Found while fixing them

30. Windows: `Write-VigilFileAtomic` replaces a file with `File.Replace`, which
    carries the old file's ACL over. A log-forwarding checkpoint denied by an
    ACL stays unreadable after it is written again, so that file is sent from
    its start on every run (bash's rewrite makes it readable).
31. `tests/windows-server/Run-Iis.ps1`: on Server 2025 on 2026-11-30 its eight
    log checks (and "slow requests running") failed, on main as on the fix
    branch, while the log job read the same traffic correctly by hand after
    IIS had flushed its log. The test's timing, not the pack: to look at.

## Closed

2026-12-01. In #312, 28 of items 1 to 29 were fixed, both twins alike, each
with a test that failed before it where that could be shown (1 in WSL, as
Git Bash cannot make a file unreadable; 18 in CI only). Item 10 was not a
bug: both twins already exit as the specification says. The packs changed
got new versions (packs-2026.11.30.2, Vigil 1.5.5). Items 30 and 31, found while fixing
them, are open as backlog 76.
