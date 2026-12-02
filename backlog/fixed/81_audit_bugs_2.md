# Bugs the second docs audit found

The second docs and comments audit (2026-12-02) read what changed since the
first (#311): the code's comments, the documents and the Pages site. These
are behaviour, not words, so they were left for a branch of their own. Each
one is to be confirmed first: a test that fails, then the fix.

## Scope

### Vigil: the twins disagree

1. `Worker.ps1:519,523` (`Write-VigilJobLines`) drops every trailing carriage
   return of a line (`TrimEnd` of a CR); `worker.sh` drops one
   (`${value%$'\r'}`), as SPECIFICATION 13.1 says. A line ending CR CR LF
   loses both on Windows.
2. `Supervisor.ps1` (the sender batch's due test) reads a spool file's epoch
   with `[long]::TryParse`, which takes a leading zero or 19 digits;
   `supervisor.sh` treats those as unreadable, so the file is due at once.
   Spool names start with a plain `date +%s`, so Vigil never writes one.

### Packs

3. jenkins `windows/status.ps1` and `windows/plugins.ps1`: fix 19 (#312)
   stopped a second `metric up 0` after `metric up 1` on the HTTP-code path,
   but the 401 path and the "no X-Jenkins header" path of `Get-Json` still
   print `metric up 0` unconditionally. bash's `get` returns 1 there without
   printing `up`.
4. jenkins `windows/status.ps1`: a 403 for `/computer` or `/queue` says
   "could not be read", where bash says "this user may not read ...: give
   it Overall/Read, Job/Read and Agent/Read". Both exit 1.
5. haproxy `_haproxy.sh` (Linux, macOS): the shell `tag()` is not used by
   any job, and `now` is passed to awk but read by none. phpfpm
   `_phpfpm.sh`: `now` is not used. Bug 27 (#312) is not finished; the fix
   belongs in `tools/web/gen.py` (`DROP_SH` and the `now` line). Dead code
   only.

### Tests

6. `tests/integration/fetch.sh` checks that unpacking a slow `git archive`
   is bounded by the source's timeout and that the last valid configuration
   stays (four checks, from bug 4). `Fetch.ps1` has no twin of them, though
   `Fetch.ps1` has the same limit.

## Done when

Each is confirmed with a test that fails, then fixed in both twins, or shown
not to be a bug. A pack that changes gets a new version.

## Closed

2026-12-02. All six, each shown first:

- 1 and 2: a check in `run-job` and `supervise`, both twins, that failed on
  PowerShell 7 and 5.1 before the fix and passes after; bash passed both.
  `Worker.ps1` drops one trailing CR; `Supervisor.ps1` reads a spool
  file's epoch as `supervisor.sh` does. A 19-digit epoch has no check that
  tells the old code from the new: it is in the future, so it was due
  already.
- 3 and 4: jenkins `status` and `plugins` on Windows against a local mock
  Jenkins (401, 403, no X-Jenkins header, a dropped connection): bash,
  PowerShell 7 and 5.1 now print the same lines in all eight cases.
- 5: `tools/web/gen.py` leaves the unused `tag` and `now` out, and stops if
  a pack uses one. Regenerated, only haproxy and phpfpm change; their jobs
  print the same 248 lines as before, against a mock. haproxy and phpfpm
  1.0.2.
- 6: `Fetch.ps1` has the four slow-archive checks; with the limit taken out
  of `app/lib/windows/Fetch.ps1`, "timed out" fails.
