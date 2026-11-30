# The restic pack

A restic repository, wherever restic reaches it: a folder, SFTP, restic's REST server, S3 and the rest. It reports whether the repository answers, its snapshots and hosts, how long since each host's last snapshot, and what the last backup did; its locks, and one left behind by a process that died; and its size, compressed. It runs `restic` itself, reading **without a lock** (`--no-lock`), so it never waits on a backup, never holds up a prune, and changes nothing. Linux, macOS and Windows.

A backup that fails, or is cut short, makes no snapshot in restic: nothing in the repository says it was tried. **The time since each host's last snapshot is what says its backups have stopped**, and that is this pack's first job.

1. Install restic on the Vigil machine (it need not be the one that backs up): your system's package, or restic's own build from [its releases](https://github.com/restic/restic/releases).
2. Give Vigil the repository's password, as the account Vigil runs as: `vigil secret set RESTIC_PASSWORD`. The jobs pass it in `RESTIC_PASSWORD`, which restic reads for itself: never on a command line.
3. `vigil pack enable restic`, then set `RESTIC_REPOSITORY` in each job's `env` line in `vigil.config`: `/srv/restic/web`, `sftp:backup@nas:/srv/restic/web`, `rest:https://backup.example.com:8000/web`, `s3:s3.amazonaws.com/bucket/web`.
4. Whatever else the repository's place needs, add to each job the same way: a value in an `env` line, a password as a secret. For restic's REST server, `env = RESTIC_REST_USERNAME=monitor` and `secret = RESTIC_REST_PASSWORD=secret:RESTIC_REST_PASSWORD`, then `vigil secret set RESTIC_REST_PASSWORD`. For S3, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` as secrets.

**Read only, where the repository's place allows it.** The pack only reads, but restic's password opens the repository for writing too. Give the monitor a login that can only read where you can: an S3 key with a read-only policy, an SFTP account whose files are read-only to it. A folder on this machine: restic (0.14 on) makes a repository group-readable when its `config` is, so `chgrp -R <group> <repository>`, `chmod -R g+rX <repository>`, and put the account Vigil runs as in that group. restic's REST server has no read-only login: give the monitor a user of its own, so its password can be changed alone.

**restic's cache:** the jobs use restic's cache for the account Vigil runs as (on Linux `~/.cache/restic`), so they read only what changed since the last run. `RESTIC_CACHE_DIR` in the jobs' `env` lines puts it elsewhere.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| restic on the Vigil machine | 0.16 or later; 0.17 or later for the last backup's figures. Your system's package or restic's own build; `RESTIC_BIN` names it, when it is not on the `PATH` | The same: Homebrew's `restic`, or restic's own build | The same: `restic.exe`, restic's own build, or Scoop's or Chocolatey's |
| The repository | Any restic reaches; tested: a folder, and restic's REST server (0.15.0), with restic 0.16.5, 0.17.3, 0.19.1 and 0.20.0 | | |
| A secret | `RESTIC_PASSWORD`, set with `vigil secret set` as the account Vigil runs as (step 2), and the place's own (step 4) | | |
| Where | Each job's `env` lines: `RESTIC_REPOSITORY`, and the place's own | | |

## Its jobs

| Job | Reports | Linux | macOS | Windows |
| --- | --- | --- | --- | --- |
| `restic_snapshots` | Up, restic's version, snapshots, hosts, since the last snapshot of all and of each host; the last backup's time taken, files and bytes read, files new and changed, data added | Yes | Yes | Yes |
| `restic_locks` | Locks, exclusive ones, how long since the oldest was refreshed, and the stale ones: left by a process that died | Yes | Yes | Yes |
| `restic_stats` | What the repository stores, before and after compression, its blobs and snapshots (`restic stats --mode raw-data`) | Yes | Yes | Yes |

Each script's header says what its metrics mean and how to read them. Worth knowing:

- **A lock left behind stops restic until someone removes it.** A restic process refreshes its lock every 5 minutes, and calls one not refreshed for 30 minutes stale. But only `restic unlock` acts on that: a backup refuses a stale exclusive lock as it refuses a live one. In our test, a prune killed holding its lock refused every backup after it, still 31 minutes on, until `restic unlock` removed it. A backup killed (SIGKILL, a machine that lost power) leaves its own lock, which refuses every prune: the repository grows.
- **A lock the monitor cannot read still counts.** On a folder, restic writes a lock, renames it into place, and only then makes it readable to the repository's group. A process killed in between leaves a lock that its owner alone can read: the monitor, reading through the group, sees it listed but cannot open it. It is counted in `locks` and in `unreadable_locks`, and the run says which lock and why. One of our runs killed a prune at that very moment, and the first version of the pack, taking an unreadable lock for one already gone, read 0 locks while every backup was refused.
- **restic retries a repository it cannot reach for minutes.** The jobs stop as soon as restic says it is retrying a connection that failed (refused, no such host, timed out), and read `up` 0, `reason=unreachable`: in seconds, not at the end of `max_runtime`.
- **Each host is read apart**: `host_last_snapshot_seconds` tagged with its name. A repository shared by many machines shows the one that stopped backing up, where the time since the last snapshot of all would not.
- `restic_stats` reads the repository's index: it takes longer the larger the repository, hence once an hour, with a `max_runtime` of 30 minutes.
- restic 0.16 has no exit codes of its own and writes no backup summary: the jobs read its words instead, and leave the last backup's figures out.

A repository that cannot be reached, or is not there, reports `up` 0 with its `reason`, and the run succeeds: that is a reading. With no `RESTIC_REPOSITORY`, `up` 0 `reason=unset`. A wrong password, a login the repository's place refuses, and a repository the account cannot read fail the run, and its log says why, in restic's words.


<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `restic.up`.

```text
+--------------------------------------------------------------------------------------------------+
| restic_snapshots   restic.<metric>   cron 7/15 * * * *                                           |
+----------------------------+---------------------------------------------------------------------+
| up                         | 1 when the repository answers, else 0, tagged reason=<unreachable,  |
|                            | missing (no repository there), or unset: no RESTIC_REPOSITORY>      |
| info                       | always 1, tagged restic=<this restic's version>                     |
| snapshots                  | snapshots in the repository                                         |
| hosts                      | hosts with snapshots in it                                          |
| last_snapshot_seconds      | since the last snapshot, of any host                                |
| last_duration_seconds      | how long the last backup took (restic 0.17 on)                      |
| last_files                 | files the last backup read (0.17 on)                                |
| last_bytes                 | bytes it read (0.17 on)                                             |
| last_files_new             | files it found new (0.17 on)                                        |
| last_files_changed         | files it found changed (0.17 on)                                    |
| last_added_bytes           | data it added to the repository (0.17 on)                           |
| host_snapshots             | snapshots of each host, tagged host=<it>                            |
| host_last_snapshot_seconds | since each host's last snapshot, tagged host=<it>                   |
+----------------------------+---------------------------------------------------------------------+
| GOOD  host_last_snapshot_seconds under each host's interval (daily: 26 hours); last_files and    |
|       last_bytes steady from day to day; last_added_bytes small beside last_bytes.               |
| WATCH a host past its interval; last_duration_seconds growing; last_added_bytes jumping:         |
|       something large and new, or not excluded.                                                  |
| BAD   up 0; a host past twice its interval: its backups have stopped (failed, cut short, or not  |
|       run); last_files near 0: the source is empty or not mounted; hosts falling: a machine no   |
|       longer backs up here.                                                                      |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| restic_locks   restic.locks.<metric>   cron 2/5 * * * *                                          |
+---------------------+----------------------------------------------------------------------------+
| up                  | 1 when the repository answers, else 0, tagged reason=<unreachable,         |
|                     | missing, or unset>                                                         |
| locks               | locks in the repository                                                    |
| exclusive_locks     | of those, exclusive                                                        |
| oldest_lock_seconds | since the oldest lock was last refreshed (0 when there is none)            |
| stale_locks         | locks not refreshed for 30 minutes: left by a process that has gone        |
| unreadable_locks    | locks it cannot read, counted in locks but not in the rest: on a folder,   |
|                     | restic makes a lock readable to the repository's group only once it is     |
|                     | written, so a process killed in between leaves one that its owner alone    |
|                     | can read                                                                   |
+---------------------+----------------------------------------------------------------------------+
| GOOD  locks 0 between backups; while they run, oldest_lock_seconds under 600 (a running process  |
|       refreshes its lock every 5 minutes); stale_locks 0.                                        |
| WATCH exclusive_locks 1 for longer than your prune takes; oldest_lock_seconds past 600: a        |
|       process that stopped refreshing its lock; unreadable_locks above 0 for more than a run:    |
|       almost surely one left by a process that died.                                             |
| BAD   stale_locks above 0: a process died holding its lock. An exclusive one fails every backup; |
|       any one fails every prune, and the repository grows. Once nothing runs, restic unlock      |
|       removes them.                                                                              |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| restic_stats   restic.stats.<metric>   cron 37 * * * *                                           |
+--------------------+-----------------------------------------------------------------------------+
| up                 | 1 when the repository answers, else 0, tagged reason=<unreachable, missing, |
|                    | or unset>                                                                   |
| stored_bytes       | the data it stores, compressed, deduplicated                                |
| uncompressed_bytes | that data before compression (repository version 2)                         |
| compression_ratio  | uncompressed_bytes over stored_bytes (version 2)                            |
| blobs              | the blobs it holds                                                          |
| snapshots          | snapshots in it                                                             |
+--------------------+-----------------------------------------------------------------------------+
| GOOD  stored_bytes growing with your data, and falling after each prune.                         |
| WATCH stored_bytes growing faster than the data backed up: snapshots kept longer than meant, or  |
|       prunes that do not run (a lock left behind fails them: restic_locks).                      |
| BAD   stored_bytes near the space under the repository: backups fail when it is full.            |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the repositories in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `restic.up` (and each job's) | 1 |  | 0: `reason` says why | `reason=unreachable` for a port where nothing listened and a host not there, in seconds; `reason=missing` for a folder and a REST path with no repository |
| `restic.host_last_snapshot_seconds` | Under each host's interval (daily: 26 hours) | Past it | Past twice it: that host's backups have stopped | 172802 (2 days) for web02; seconds for web01; 259203 (3 days) for db |
| `restic.snapshots`, `restic.hosts` | Steady (your forget policy) |  | `hosts` falling: a machine no longer backs up here | 3, then 4, of 2 hosts in web: the backup killed part way made none |
| `restic.last_files`, `last_bytes` | Steady |  | Near 0: the source is empty or not mounted | 3 files, 400 KB |
| `restic.last_added_bytes` | Small beside `last_bytes` | Jumping: something large and new, or not excluded |  | 2305 bytes: one file changed, one new |
| `restic.locks.stale_locks` | 0 |  | Above 0: a process died holding its lock | 1 for the prune killed, 1859 seconds on; the backup still refused, until `restic unlock` removed it |
| `restic.locks.unreadable_locks` | 0 | Above 0 for more than a run: almost surely a lock left by a process that died |  | 1 for a lock left readable by its owner alone; the backup refused for it |
| `restic.locks.exclusive_locks` | 0 between prunes | 1 for longer than a prune takes |  | 1 for the prune killed; the next backup refused |
| `restic.locks.oldest_lock_seconds` | Under 600 while backups run (refreshed every 5 minutes) | Past 600: a process that stopped refreshing it | Past 1800: stale | 8 for the backup killed, seconds after; 1859 for the prune's lock, stale |
| `restic.stats.stored_bytes` | Growing with your data, falling after each prune | Growing faster than the data: prunes that do not run (a lock left behind) | Near the space under the repository |  |
| `restic.stats.compression_ratio` | Steady (version 2 repositories) |  |  | 69.27 for 2.3 MB of text (33.9 KB stored); 1.00 for random data |

## How it was tested

**Tested** on 2026-11-30 by `tests/integration/backends/scripts/run-restic.sh`, against `compose.restic.yaml`: restic's REST server (0.15.0, the official image), with a user for the backups and one for the monitor, and a client (`web01`) with Fedora's restic (0.19.1) and restic's own builds of 0.20.0, 0.17.3 and 0.16.5. In trouble on purpose: **web**, on the REST server, two hosts' snapshots, web02's dated two days back, a backup killed part way, and a backup run while the pack reads; **db**, a folder, its snapshot three days old, read through the group `restic`; **text**, data that compresses; **stuck**, a prune killed holding its exclusive lock; **half**, the same, its lock left readable by its owner alone; **private**, made without the group.

- **On Fedora** (Fedora 44, bash 5.3), as `vigil`, in the group `restic`: web's 3 snapshots of 2 hosts, web02 172802 seconds old, the last backup's figures; the killed backup's lock, no snapshot made by it, and the prune after it refused; a backup that ran while all three jobs read, and finished; db 3 days old; text compressed 69.27 to 1; stuck's lock exclusive and the next backup refused; half's lock counted as unreadable, and the backup refused for it too; private refused, in restic's words; a wrong password, a wrong login (401), repositories not there, nothing listening and a host not there (unreachable, in seconds), no repository set; restic 0.20.0, 0.17.3 and 0.16.5. Then, 1859 seconds on, stuck's lock stale, the backup still refused, and after `restic unlock` the backup ran: **35 passed, 0 failed**. Then `service-packs.sh` through Vigil, as `vigil`, web on the REST server as `monitor`, its login added as step 4 says: **12 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/fedora/pack-restic/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own `awk`), with restic's own macOS build (0.20.0): web through an SSH tunnel to the REST server held on Fedora; a repository on the Mac with a prune killed holding its lock, and the backup after it refused; a repository not there, a wrong password, nothing listening, a host not there, nothing set: **14 passed, 0 failed**; through Vigil, **12 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/macos/pack-restic-macos/console.txt)).
- **On Windows**, on the HP test machine (Windows 11), with restic's own Windows build (0.20.0), under Windows PowerShell 5.1 and PowerShell 7: the same as on macOS: **24 passed, 0 failed** (11 under each, the backup refused, and no restic left running); through Vigil, **10 passed, 0 failed** under each, the passwords by `env:` references, as a logon over SSH has no secret store ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/windows/pack-restic-windows/console.txt)).

**What the run taught the pack:**

- **restic retries a repository it cannot reach for minutes**: a port where nothing listened was still being retried at 2 minutes, the next try 80 seconds on. The jobs watch restic's own words, and stop at the first retry of a connection that failed.
- **A stale lock is no less a lock**: restic's own code (`internal/repository/lock_file.go`) refuses a backup for any exclusive lock, and keeps "stale" for `restic unlock`. The test waited 31 minutes to see it: the backup was still refused.
- **A process killed while it writes its lock leaves a half-written one** (`…-tmp-…`), which restic does not count; **killed a moment later, it leaves one its owner alone can read** (restic chmods it after the rename: `internal/backend/local/local.go`). The first version of `restic_locks` counted that lock as gone, and read 0 locks while the backups were refused: it now counts it as unreadable. The test kills its prune once the lock is group-readable, and makes a lock 0600 for the other case.
- **A user added to restic's REST server while it ran was refused** (401): the test writes its users before the server starts.
- **PowerShell 7 makes restic's times into its own DateTimes** as it reads the JSON, and restic writes a lock's JSON with spaces (`"time": "…"`): the Windows scripts keep the times as text, and read them to the nanosecond.
- **restic 0.16 has no exit codes for a missing repository or a wrong password**, and writes its error over several lines: the jobs read its words from its last `Fatal:` on.

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
