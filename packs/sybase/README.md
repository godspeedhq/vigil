# The sybase pack

SAP ASE (Adaptive Server Enterprise, once Sybase ASE) 15.7 and 16.0, read with `isql`, as a login that has `mon_role` and nothing else. Whether the server answers, its connections and every resource against their limits, blocking, open transactions, deadlocks, its data and procedure caches, and the longest statement running. For each database: online or why not, its data and log space, a full log and the tasks waiting on it, its dumps, and the log a stopped Rep Agent holds. Its devices. Its error log, read through SQL. And what keeps it whole and accountable: `dbcc checkstorage`'s faults, a threshold procedure for full logs, and auditing still writing.

ASE keeps going where other servers stop, and that is what hides its trouble. A full log does not fail a transaction: by default it **suspends** it, and every task after it, until someone frees the log, while the server answers everything else. A Rep Agent that loses its replication server stops, and its database's log is **held** from then on: nothing can truncate it until the agent runs again. A transaction left open holds its log the same way. None of these stops the server or refuses a login. The pack reads what tells: **the tasks waiting on a log**, **what holds each log, and for how long**, **the Rep Agent**, and **the error log**, where ASE says it all first.

**It only reads**, as a login with `mon_role`: no `sa_role`, no `sp_sysmon` (which waits for its whole interval and clears the counters others read).

1. As `sa`, once, the login and what it reads:

   ```sql
   create login vigil_monitor with password '...'
   go
   grant role mon_role to vigil_monitor
   go
   sp_configure 'enable monitoring', 1
   go
   -- For sybase_errors: the error log, through SQL (monErrorLog).
   sp_configure 'errorlog pipe max messages', 1000
   go
   sp_configure 'errorlog pipe active', 1
   go
   -- For the statements running (sybase_status).
   sp_configure 'statement statistics active', 1
   go
   sp_configure 'per object statistics active', 1
   go
   sp_configure 'wait event timing', 1
   go
   ```

   And where you have them, for `sybase_maintenance`. In `dbccdb`, as `sa`, for `dbcc checkstorage`'s results:

   ```sql
   use dbccdb
   go
   sp_adduser vigil_monitor
   go
   grant select on dbcc_operation_log to vigil_monitor
   go
   grant select on dbcc_operation_results to vigil_monitor
   go
   ```

   In `sybsecurity`, as the System Security Officer, for auditing: the login as a user, and `select` on each audit table (`sysaudits_01` to however many your server has; the job reads the one in use). This lets the login read the audit records, logins and all: grant it where that is right.

   ```sql
   use sybsecurity
   go
   sp_adduser vigil_monitor
   go
   grant select on sysaudits_01 to vigil_monitor
   go
   ```

   Without these, those parts read `dbcc_readable 0` and `audit_readable 0`, and the rest runs.

2. `vigil pack enable sybase`, then give Vigil the password, and in `vigil.config` set each job's `SYBASE_SERVER`:

   ```console
   $ vigil secret set SYBASE_MONITOR_PASSWORD
   ```

   ```ini
   env         = SYBASE_SERVER=db1.example.com:5000
   ```

   `SYBASE_SERVER` is `host:port`, or a server's name in the interfaces file. Each job's `isql` is `SYBASE_ISQL` (add the env line), else the one on the `PATH`, else `$SYBASE`'s Open Client.

**The password never reaches a command line.** It goes to `isql` on its standard input, and `isql -X` encrypts it on its way to the server.

**A server that does not answer is a reading**, `up 0` with `reason=unreachable` or `timeout`, and the run succeeds: alert on it in your backend. A login the server refuses, or a query it fails, fails the run, and says why.

## What it needs

| | Linux |
| --- | --- |
| On the Vigil machine | `bash`, `awk`, `sort`, and `isql` from SAP Open Client 15.7 or later (the SDK for SAP ASE; every ASE server has it) |
| ASE | 15.7 and 16.0 (tested: 16.0 SP02 PL02 Developer Edition) |
| Access | a login with `mon_role` only. Without `mon_role`, the jobs still run and read what any login can: `monitoring 0`, and no resources, caches, waiting tasks, backups or error log |
| Settings | `enable monitoring`; for the error log, `errorlog pipe active` and `errorlog pipe max messages`; for the statements running, `statement statistics active`, `per object statistics active` and `wait event timing` |
| Optional | for `dbcc checkstorage`'s results, a user in `dbccdb` with `select` on two tables; for auditing, a user in `sybsecurity` with `select` on its audit tables |

**Linux only.** SAP ships no `isql` for macOS, and its Windows `isql` was not to hand to test the pack with. A Linux machine can read any ASE, wherever it runs, Windows included.

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `sybase_status` | Up or not, and why not; its name, version, uptime and engines; connections against the most it allows; sessions blocked, for how long, and the heads; open transactions and the oldest; each resource `sp_monitorconfig` counts, against its limit, and how often one was reused; and, since it started, transactions, deadlocks, lock waits, each data cache's hit rate and the procedure cache's; the statements running, and the longest | minute |
| `sybase_databases` | Each database: online, or suspect, offline, recovering, loading, read only, single user, for its owner only; its data and log space, from the counts ASE keeps now; a full log and the tasks waiting for it; since its last transaction dump; its oldest transaction; a replicated database's Rep Agent, and how long its log has been held; its backups. Each device: its size, and how much the databases took | 5 minutes |
| `sybase_errors` | The error log of the last 5 minutes (`monErrorLog`): its messages, errors, severe errors, tasks waiting for log space, and each error number and how often | 5 minutes |
| `sybase_maintenance` | Whether `sp_thresholdaction` exists; each database's last `dbcc checkstorage`, how long ago, and the hard faults, soft faults and checks aborted it counted; auditing on or not, its last event, and the failed logins of the last 15 minutes | 15 minutes |

**`log_suspended_processes` is a full log, felt.** ASE's default for a full log is to suspend the transaction, and each after it, at the log's last-chance threshold: they wait, they do not fail. `log_full 1` says the log is full; `log_suspended_processes` says how many tasks are stuck behind it.

**`replication_hold_seconds` and `rep_agent_running` are a stopped Rep Agent.** A replicated database has a replication truncation point, which only its Rep Agent moves on, as the replication server takes the log. With the agent stopped, the point stays, and the log behind it can never be truncated: `rep_agent_running 0`, `replication_hold_seconds` rising, and in time `log_full 1`.

**`sybase_errors` reads the error log without reading a file.** `monErrorLog` holds the server's last messages, in memory, so the job runs from any machine, and the log's turns (a new file each week) do not matter.

**`checkstorage_hard_faults` is damage.** `dbcc checkstorage` records what it counted in `dbccdb`, and the job reads those counts as `sp_dbcc_summaryreport` does: a hard fault is damage to a page; a soft fault may be, if the next check finds it again. `sp_dbcc_faultreport` says where.

**`threshold_procedure 0` is a full log that will wait for someone.** A log's last-chance threshold calls `sp_thresholdaction`, which a server does not have until someone writes it (dumping the log, say). Without it, the threshold only says so in the error log (2812), and the log's tasks wait.

**`audit_last_event_seconds` is auditing still writing.** Auditing can stop with no error, when the server runs short of locks or the audit device fills; the age of the audit table's last event is what shows it.

### What it does not read

- **Replication Server itself** (threads down, queues, latency): it is a server of its own, and SAP offers it to its customers only, so there was none to test with. The Rep Agent, on the primary, is read.
- **When the last good full dump was**: `sp_dump_history` keeps it, and needs `sa_role` or `sso_role` (even `oper_role` is refused). `last_backup_seconds` (since the server started), `backup_failed` and `tran_dump_seconds` are read instead.
- **Windows**: the jobs are for Linux; a Linux machine reads any ASE, wherever it runs.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `sybase.up`.

```text
+--------------------------------------------------------------------------------------------------+
| sybase_status   sybase.<metric>   every 1m                                                       |
+--------------------------------+-----------------------------------------------------------------+
| up                             | 1 when the server answers; 0, with reason= unreachable or       |
|                                | timeout, when it does not                                       |
| info                           | 1, tagged server=<its name> and version=<16.0 SP04 PL06, as _>  |
| uptime_seconds                 | since the server started                                        |
| engines                        | the engines online                                              |
| connections                    | the user connections                                            |
| connections_max                | the most it allows (number of user connections)                 |
| connections_pct                | connections against connections_max                             |
| blocked                        | sessions waiting for another's lock                             |
| longest_blocked_seconds        | the longest of those waits                                      |
| blockers                       | sessions holding a lock others wait for, themselves waiting for |
|                                | none (the heads)                                                |
| open_transactions              | transactions open now (systransactions)                         |
| oldest_transaction_seconds     | the oldest of them that holds a log (syslogshold), which cannot |
|                                | be truncated past it                                            |
| resource_used_pct              | of each resource sp_monitorconfig counts (locks, open objects,  |
|                                | ...): the share in use, tagged resource=<its name>              |
| resource_reuse_count           | of each: how often one was taken back from another to be reused |
|                                | (a running total; above 0, the resource is too small); both     |
|                                | need mon_role                                                   |
| monitoring                     | 1 when monitoring is on (enable monitoring) and the login has   |
|                                | mon_role; all below need it                                     |
| transactions_count             | since the server started (a running total)                      |
| deadlocks_count                | the same                                                        |
| lock_waits_count               | the same                                                        |
| cache_hit_pct                  | of each data cache, its reads found in memory, since the server |
|                                | started; tagged cache=<its name>                                |
| cache_logical_reads_count      | of each: its reads (a running total)                            |
| cache_physical_reads_count     | of each: those that went to disk                                |
| procedure_cache_hit_pct        | of the procedure cache's requests, those found in memory (not   |
|                                | loaded from disk)                                               |
| procedure_cache_requests_count | its requests (a running total)                                  |
| procedure_cache_loads_count    | those loaded from disk                                          |
| procedure_cache_stalls_count   | those that waited for room                                      |
| statement_monitoring           | 1 when statement statistics, per object statistics and wait     |
|                                | event timing are on too; the two below need them                |
| statements_running             | the statements running now, but this job's                      |
| longest_statement_seconds      | the longest of them, so far                                     |
+--------------------------------+-----------------------------------------------------------------+
| GOOD  up 1; connections_pct below 80; blocked 0 or brief; oldest_transaction_seconds in minutes; |
|       resource_used_pct below 80; resource_reuse_count steady; cache_hit_pct above 95;           |
|       procedure_cache_hit_pct above 95; longest_statement_seconds what your work takes.          |
| WATCH connections_pct above 80; longest_blocked_seconds above 60; oldest_transaction_seconds     |
|       above 600 (its log cannot be truncated past it); resource_used_pct above 80;               |
|       resource_reuse_count rising; deadlocks_count rising; cache_hit_pct below 90 (or the rate   |
|       of physical reads rising); procedure_cache_stalls_count rising (the cache is too small);   |
|       longest_statement_seconds far past what your work takes; uptime_seconds back near 0: it    |
|       restarted.                                                                                 |
| BAD   up 0; connections_pct near 100 (logins are refused); longest_blocked_seconds above 300;    |
|       oldest_transaction_seconds above 3600 while a log fills (sybase.database.log_used_pct).    |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| sybase_databases   sybase.database.<metric>   cron 2/5 * * * *                                   |
+----------------------------+---------------------------------------------------------------------+
| databases                  | on the server                                                       |
| online                     | 1 when the database is online, else 0; tagged db=<its name> and     |
|                            | state=<online, suspect, offline, recovering, loading, read_only,    |
|                            | single_user, dbo_only>                                              |
| data_used_pct              | of its data space, in use (with its log, when they share)           |
| data_free_bytes            | the data space free                                                 |
| log_used_pct               | of its log, in use (a log of its own)                               |
| log_free_bytes             | the log space free                                                  |
| log_full                   | 1 when the log is full: its transactions wait (or are refused:      |
|                            | abort tran on log full)                                             |
| tran_dump_seconds          | since its log was last dumped (never: since the database was made); |
|                            | a database whose log is kept for dumps only                         |
| oldest_transaction_seconds | its oldest open transaction, which keeps its log from being         |
|                            | truncated                                                           |
| replication_hold_seconds   | since the replication truncation point was last moved on: the log   |
|                            | the Rep Agent has not passed on yet, which cannot be truncated      |
| rep_agent_running          | 1 when the Rep Agent of a replicated database (one with a           |
|                            | replication truncation point) is running, else 0: stopped, its log  |
|                            | is held until it runs again                                         |
| device_size_bytes          | each device's size (not a dump device); tagged device=<its name>    |
| device_used_pct            | of it, taken by databases: what is left is what they can still grow |
|                            | by there                                                            |
| log_suspended_processes    | with monitoring on and mon_role: the tasks of each database waiting |
|                            | for space in its log (suspended, not failed)                        |
| backup_failed              | the same: 1 when its last backup (a dump of the database or its     |
|                            | log) failed                                                         |
| backup_running             | the same: 1 while one runs                                          |
| last_backup_seconds        | the same: since its last backup began, if one has since the server  |
|                            | started (when it last succeeded is sp_dump_history's, which needs   |
|                            | sa_role or sso_role: not this login's)                              |
| up                         | 0, with reason=unreachable or timeout, when the server does not     |
|                            | answer (and nothing else is printed)                                |
+----------------------------+---------------------------------------------------------------------+
| GOOD  online 1; data_used_pct below 80; log_used_pct below 50, falling after each dump;          |
|       tran_dump_seconds within your dump schedule; replication_hold_seconds in seconds.          |
| WATCH data_used_pct above 80; log_used_pct above 50, or not falling after a dump (something      |
|       holds it: oldest_transaction_seconds, replication_hold_seconds); tran_dump_seconds past    |
|       your schedule; replication_hold_seconds in minutes.                                        |
| BAD   online 0; log_full 1; log_suspended_processes above 0; backup_failed 1; rep_agent_running  |
|       0; log_used_pct above 85; data_used_pct above 95; device_used_pct at 100 for a device the  |
|       databases should grow on; replication_hold_seconds rising while log_used_pct rises (the    |
|       Rep Agent is down or the replication server is not taking the log: the log will fill).     |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| sybase_errors   sybase.errorlog.<metric>   cron 4/5 * * * *                                      |
+---------------+----------------------------------------------------------------------------------+
| readable      | 1 when the error log can be read (monitoring, the error log pipe, mon_role); 0,  |
|               | and nothing more, when not                                                       |
| messages      | of the last SYBASE_ERRORLOG_SECONDS                                              |
| errors        | of those, the errors (severity 11 and above)                                     |
| severe_errors | of those, the severe (severity 17 and above)                                     |
| log_suspends  | of those, tasks waiting for space in a log (7413), and logs at their last-chance |
|               | threshold                                                                        |
| error_count   | of each error number, how many, tagged number=<it> and severity=<the highest>;   |
|               | the 20 most frequent                                                             |
| up            | 0, with reason=unreachable or timeout, when the server does not answer (and      |
|               | nothing else is printed)                                                         |
+---------------+----------------------------------------------------------------------------------+
| GOOD  readable 1; errors 0; severe_errors 0; log_suspends 0.                                     |
| WATCH errors above 0: error_count says which (2812: a procedure not found, often                 |
|       sp_thresholdaction, which a server does not have until someone writes it).                 |
| BAD   severe_errors above 0 (1105: a segment full; 17 and above: a resource gone, or the server  |
|       itself); log_suspends above 0: a log is full and its tasks wait                            |
|       (sybase.database.log_full).                                                                |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| sybase_maintenance   sybase.maintenance.<metric>   cron 6/15 * * * *                             |
+--------------------------+-----------------------------------------------------------------------+
| threshold_procedure      | 1 when sp_thresholdaction exists, else 0                              |
| dbcc_readable            | 1 when dbccdb is there and the login may read it, else 0              |
| checkstorage_seconds     | since a database's last checkstorage ended; tagged db=<its name>      |
| checkstorage_hard_faults | the hard faults that check found                                      |
| checkstorage_soft_faults | the soft faults it found                                              |
| checkstorage_aborted     | the checks it could not finish                                        |
| auditing                 | 1 when auditing is on, else 0                                         |
| audit_readable           | 1 when sybsecurity is there and the login may read its audit table in |
|                          | use, else 0                                                           |
| audit_last_event_seconds | since the last event in that table                                    |
| audit_failed_logins      | failed logins in the last SYBASE_AUDIT_SECONDS (audited: sp_audit     |
|                          | 'login', 'all', ...)                                                  |
| up                       | 0, with reason=unreachable or timeout, when the server does not       |
|                          | answer (and nothing else is printed)                                  |
+--------------------------+-----------------------------------------------------------------------+
| GOOD  threshold_procedure 1; checkstorage_seconds within your check schedule (a week, say); no   |
|       faults; auditing 1, its last event seconds or minutes ago.                                 |
| WATCH checkstorage_soft_faults above 0 (check again: a soft fault that persists is a fault);     |
|       checkstorage_aborted above 0; checkstorage_seconds past your schedule; audit_failed_logins |
|       rising (a password guessed at, or an application's login broken).                          |
| BAD   checkstorage_hard_faults above 0 (damage: sp_dbcc_faultreport says where);                 |
|       threshold_procedure 0 on a server whose logs can fill; auditing 0 where it must be on;     |
|       audit_last_event_seconds far past what the server's activity makes (auditing stopped       |
|       writing).                                                                                  |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the server in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `sybase.up` | 1 |  | 0: `reason` says why | `reason=unreachable` with nothing listening |
| `sybase.connections_pct` | Below 80 | Above 80 | Near 100: logins are refused | 84 (21 of the 25 Developer Edition allows) |
| `sybase.longest_blocked_seconds` | 0 or brief | Above 60 | Above 300 | 65, one session waiting for a row another held |
| `sybase.oldest_transaction_seconds` | Minutes | Above 600 | Above 3600 while a log fills | 67, the transaction left open |
| `sybase.deadlocks_count` | Steady | Rising |  | 1, two sessions each holding the row the other wanted |
| `sybase.resource_used_pct` (by `resource`) | Below 80 | Above 80 | Near 100 | 100 for open databases (13 made, on a server set for 12), 84 for user connections |
| `sybase.resource_reuse_count` (by `resource`) | Steady | Rising: the resource is too small |  | 2 for open databases: one closed to open another |
| `sybase.cache_hit_pct` (by `cache`) | Above 95 | Below 90 |  | 98.18 |
| `sybase.procedure_cache_stalls_count` | Steady | Rising: the cache is too small |  | 0 |
| `sybase.longest_statement_seconds` | What your work takes | Far past it |  | 68, the transaction left open |
| `sybase.database.online` (by `db`) | 1 |  | 0 for a database in use: `state` says why | `state=loading` (made for load); 1 with `state=read_only` |
| `sybase.database.log_full` (by `db`) | 0 |  | 1 | 1 for the database whose log was filled, at 91.79% (its last-chance threshold) |
| `sybase.database.log_suspended_processes` (by `db`) | 0 |  | Above 0 | 1, the task that filled it, waiting |
| `sybase.database.log_used_pct` (by `db`) | Below 50, falling after each dump | Above 50, or not falling | Above 85 | 91.79 full; 1.01 for the database dumped |
| `sybase.database.rep_agent_running` (by `db`) | 1 |  | 0 | 0, the Rep Agent stopped (its replication server not there) |
| `sybase.database.replication_hold_seconds` (by `db`) | Seconds | Minutes | Rising while the log fills | 73 and rising |
| `sybase.database.tran_dump_seconds` (by `db`) | Within your dump schedule | Past it |  | 69 after a dump |
| `sybase.database.backup_failed` (by `db`) | 0 |  | 1 | 1 for a dump to a folder that is not there |
| `sybase.database.device_used_pct` (by `device`) | Room to grow | Above 90 | 100 for a device the databases grow on | 82.50 |
| `sybase.errorlog.severe_errors` | 0 |  | Above 0 | 1: the Rep Agent aborting (9261, severity 20) |
| `sybase.errorlog.log_suspends` | 0 |  | Above 0 | 3: the log at its last-chance threshold, and the task waiting (7413) |
| `sybase.errorlog.error_count` (by `number`) | None | Any |  | 2812 (`sp_thresholdaction` not found), 9214 (the Rep Agent's connection) |
| `sybase.maintenance.checkstorage_hard_faults` (by `db`) | 0 |  | Above 0 | 2, where 16 pages were written over on disk; 0 for a sound database |
| `sybase.maintenance.checkstorage_soft_faults` (by `db`) | 0 | Above 0: check again |  | 0 |
| `sybase.maintenance.checkstorage_seconds` (by `db`) | Within your check schedule | Past it |  | 75 |
| `sybase.maintenance.threshold_procedure` | 1 |  | 0 where logs can fill | 0, then 1 once one was made |
| `sybase.maintenance.auditing` | 1 where it must be on |  | 0 where it must be on | 1 |
| `sybase.maintenance.audit_last_event_seconds` | What the server's activity makes | Minutes on a busy server | Far past it: auditing stopped writing | 0 |
| `sybase.maintenance.audit_failed_logins` | 0 or few | Rising |  | 1, a wrong password |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-29 by `tests/integration/backends/scripts/run-sybase.sh`, against `compose.sybase.yaml`: **SAP ASE 16.0 SP02 PL02 Developer Edition** (from `datagrip/sybase`, as SAP's installer built it: SAP publishes no image), with its Backup Server, on CentOS 7, in Docker, **on Fedora 44**. The pack ran in the server's machine with its own `isql` (SAP CTISQL 16.0 SP02 PL02), as `vigil`, logged in as a login with `mon_role` only, a user in `dbccdb` and `sybsecurity` as the setup above says. On the server: monitoring, the error log pipe and statement statistics on; `dbccdb`, and `sybsecurity` auditing logins; a database, `sales`, with its log on a device of its own, dumped and its log dumped, checked by `dbcc checkstorage`, and with a Rep Agent for a replication server that is not there; one, `broken`, the middle of 16 of its pages written over on disk, then checked; one whose log was filled until it was full; one read only; one made for load; and a dump to a folder that is not there. While the jobs ran: a session holding a row with its transaction open, another waiting for it, two that deadlocked, and idle sessions taking 21 of the 25 connections Developer Edition allows.

- **Each reading checked**: the server by name and version; the connections near their limit; one session blocked, for seconds, by one head; the open transactions and the oldest; the deadlock counted; the data and procedure caches; the statements running and the longest; every resource against its limit; each database's state (online, read only, loading); data and log space, each from its own pieces, and data only for a database whose log shares them; the full log, read full at its last-chance threshold, with its waiting task; the dumps, seconds ago; the failed one, read failed; the Rep Agent stopped and its log held; a device's space; in the error log, the log at its threshold, the missing `sp_thresholdaction`, and the Rep Agent's failure, severe; `checkstorage` on `sales`, no fault, and on `broken`, hard faults; auditing on, its last event seconds ago, and a wrong password's failed login; `sp_thresholdaction` missing, then read once made. Then a wrong password (the run fails, and says the login was refused), nothing listening (`up 0`), a login without `mon_role` and in neither `dbccdb` nor `sybsecurity` (each job runs, and reads what it can), and the password on no process's command line. **43 passed, 0 failed**; then `service-packs.sh` through Vigil, in the machine as `vigil` (enable, the secret it names, precheck, every job, a session blocked, a full log, the password in no log, metric or state file, the metrics in the backend): **14 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/fedora/pack-sybase/console.txt)). The first three jobs ran the same in Docker Desktop on the HP test machine (Windows 11): 33 and 14 passed ([its console output](../../tests/integration/backends/reports/runs/2026-11-29/windows/pack-sybase/console.txt)).

**What the run taught the pack** (ASE is not SQL Server, though they share a past):

- **A table locks its pages, not its rows, unless told.** ASE's default lock scheme is `allpages`: two sessions updating two rows of one page wait for each other. The test's first deadlock was no deadlock at all, three sessions queued behind one (`blocked 3`, `deadlocks_count 0`); its table locks rows now (`lock datarows`). On your servers, `blocked` counts what page locks cause too.
- **`syslogshold` is one row per database**, its oldest transaction, the one that holds its log: not one per transaction. The open transactions are counted from `systransactions`.
- **`monErrorLog` is stateful**: a connection is given each message once. The first count in a batch used every message, and the rest read nothing. The job reads it once, into a table of its own session, and counts there.
- **No date styles of SQL Server's**: `convert(..., 120)` is `Msg 281` in ASE. The jobs report ages in seconds, with `datediff`.
- **A full log is not 100%.** ASE suspends a log's tasks at its last-chance threshold, here at 91.79%, and calls `sp_thresholdaction`, which a server does not have until someone writes it: the error log's `2812`.
- **A failed dump is not in the error log**: its error (8009) goes to whoever ran the dump, and the Backup Server writes its own log. `backup_failed` (`monOpenDatabases`) is what shows it.
- **`sp_monitorconfig` needs `mon_role`**, and failed the run of a login without it: the job runs it only when the login has the role.
- **A Rep Agent is configured from within its database** (`Msg 18381` from anywhere else), and **what a login with `mon_role` sees of it** is its task, and its database's replication truncation point: `sp_help_rep_agent` needs `sa_role` or `replication_role`.
- **Developer Edition allows 25 user connections**: enough to reach the limit on purpose.
- **Not every SQL Server function is there**: `has_dbaccess` is `Msg 14216` (no such function). ASE's is `valid_user(suser_id(), db_id(...))`, and the job asks it before it reads a database's own tables: even `dbccdb..sysusers` is closed to a login that is no user there (`Msg 10351`), and would fail the run.
- **A `#` table lasts the session, not the batch**: a second `create table #ok` in a later batch is `Msg 12822`.
- **`dbcc checkstorage` reads through a 128 KB buffer pool** (`Msg 9978` without one), which an 8 MB default data cache has no room for: the test grows the cache, and gives the pool 8 MB.
- **Damage to an allocation page stops `checkstorage`** (one page in 256 is one): the first test wrote over page 768, and `checkstorage` stopped there (`Msg 12315`, severity 21, a corrupt page) without recording its finish (`Msg 9970`), so no fault was counted. Damage to data pages is counted: 2 hard faults.
- **`sybsecurity` wants its log on a device of its own** (`Msg 1828`), and auditing runs only once the server has started again after `installsecurity`.
- **ASE takes logins before it has recovered every database**: just after a start, `dbccdb` answered `Msg 921` (not recovered yet). The test's start waits for the error log's `Recovery complete.`
- **A database made for load comes back offline** after the server starts again, `state=offline`, no longer `loading`.
- **`sp_dump_history` needs `sa_role` or `sso_role`**, even with `oper_role` (`Msg 10353`): the last good full dump is left out.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
