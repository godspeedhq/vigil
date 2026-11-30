# The db2 pack

IBM Db2 for Linux, UNIX and Windows, 11.5 and 12.1, read with IBM's own CLI driver, as a user that has one role and nothing more. Whether the database answers and how it was started; its connections; who waits on whose lock, for how long, and the heads; deadlocks and lock escalations; its transactions; its buffer pools and package cache. Each tablespace, normal or why not, its space, and the file systems under it. The transaction log, and what holds it. Its backups and archived logs, from its own history. Its diagnostic log, read through SQL. And HADR: each standby, connected or not, in peer state or not, how far behind, and how long the primary's commits wait for it.

Db2 keeps going where trouble starts, and says so in places nobody reads. A lock wait has no time limit by default (`LOCKTIMEOUT -1`): the waiter waits until the holder ends. A transaction left open holds the log, which fills until every writer gets `SQL0964C`. A `LOAD ... COPY NO` leaves its tablespace waiting for a backup, writable no more. A standby that drops out of HADR in `NEARSYNC` makes the primary's commits wait, then lets the primary run on alone. And a database nobody activated starts with its first connection and stops with its last. The pack reads what tells: **the waits and their heads**, **what holds the log**, **each tablespace's state**, **the standby's state and the commits it cost**, and **how the database was started**.

**It only reads.** One role, `VIGIL_MONITOR`: `EXECUTE` on ten monitoring functions and `SELECT` on three administrative views. No `SYSMON`, `SQLADM`, `DBADM` or `DATAACCESS`.

1. As the instance owner (or a user with `SECADM`), in each database to watch, the role, and its user. The user is an account of the server's operating system, as Db2 authenticates against it:

   ```sql
   CREATE ROLE VIGIL_MONITOR;
   GRANT CONNECT ON DATABASE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_DATABASE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_INSTANCE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_TRANSACTION_LOG TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_TABLESPACE TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_CONTAINER TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_BUFFERPOOL TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_UNIT_OF_WORK TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_APPL_LOCKWAIT TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.MON_GET_HADR TO ROLE VIGIL_MONITOR;
   GRANT EXECUTE ON FUNCTION SYSPROC.PD_GET_DIAG_HIST TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.DB_HISTORY TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.DBCFG TO ROLE VIGIL_MONITOR;
   GRANT SELECT ON SYSIBMADM.ENV_INST_INFO TO ROLE VIGIL_MONITOR;
   GRANT ROLE VIGIL_MONITOR TO USER VIGILMON;
   ```

   With HADR, grant it on the primary: the standby takes it from the log. The test of this pack runs exactly these lines, read from this page.

2. On the Vigil machine, IBM's **Data Server Driver for ODBC and CLI** (the `clidriver`, with `db2cli`), which IBM publishes free, with no login, for [Linux](https://public.dhe.ibm.com/ibmdl/export/pub/software/data/db2/drivers/odbc_cli/linuxx64_odbc_cli.tar.gz), [macOS](https://public.dhe.ibm.com/ibmdl/export/pub/software/data/db2/drivers/odbc_cli/macos64_odbc_cli.tar.gz) and [Windows](https://public.dhe.ibm.com/ibmdl/export/pub/software/data/db2/drivers/odbc_cli/ntx64_odbc_cli.zip). Unpack it anywhere. On Linux it needs `libcrypt.so.1`, which Fedora and RHEL 9 and later no longer install by default: `dnf install libxcrypt-compat`.

3. `vigil pack enable db2`, give Vigil the password, and in `vigil.config` set each job's `DB2_HOST`, `DB2_PORT`, `DB2_DATABASE`, and `DB2_CLIDRIVER` (the driver's folder; add the env line) when `db2cli` is not on the `PATH`:

   ```console
   $ vigil secret set DB2_MONITOR_PASSWORD
   ```

   ```ini
   env         = DB2_HOST=db2.example.com
   env         = DB2_DATABASE=SALES
   env         = DB2_CLIDRIVER=/opt/clidriver
   ```

4. **Activate the database** (`db2 activate db SALES`), if no one has. A database nobody activated starts with its first connection and stops with its last: a monitor that connects every minute starts and stops it every minute, and logs are archived each time it stops. The pack says how it was started (`db2.activated`).

**The password never reaches a command line.** Each job writes it into a `db2cli.ini` of its own, in a folder only its own account may read, gone when the job ends. How it crosses the network is the server's to say: a server whose `AUTHENTICATION` is `SERVER_ENCRYPT` gets it encrypted, and `DB2_SSL_CERT` (the server's CA certificate) encrypts the whole connection. The client follows the server: forcing `SERVER_ENCRYPT` on a client whose server is `SERVER` is refused (`SQL30082N`, reason 17), and the other way round; set `DB2_AUTHENTICATION` only to match an unusual server.

**A database that does not answer is a reading**, `up 0 reason=unreachable`, and the run succeeds: alert on it in your backend. A login the database refuses, or a query it fails, fails the run, and says why.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `bash`, `awk`, IBM's CLI driver (and `libcrypt.so.1`) | `bash` (3.2 does), `awk`, IBM's CLI driver | Windows PowerShell 5.1 or PowerShell 7, IBM's CLI driver |
| Db2 | 11.5 and 12.1 (tested: 12.1.6.0 Community Edition) | the same | the same |
| Access | a user with the role `VIGIL_MONITOR` (above) | the same | the same |

The driver needs no Db2 instance, catalog or `db2` command line on the Vigil machine. It was tested at 12.1.4 on Linux and Windows, and at 11.5.9 on macOS (IBM's macOS driver is a release behind): an 11.5 driver reads a 12.1 server.

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `db2_status` | Up or not, and why not; the database, its instance and version; since the instance started; active, and activated or started by a connection; connections, and those working; applications waiting for a lock, the longest wait, and the heads; locks held and the lock list in use; transactions open and the oldest; and, since the database started, lock waits, lock timeouts, deadlocks, lock escalations, commits, rollbacks, sorts and their overflows, and the package cache's and each buffer pool's hit rate | minute |
| `db2_storage` | Each tablespace: normal or its state, its space in use and free, how near its most when it grows by itself, and the fullest file system under its containers; containers Db2 cannot reach; the transaction log in use, the secondary logs taken, and how long the transaction holding the oldest log has been open; whether the database waits for a backup, a restore or a rollforward | 5 minutes |
| `db2_backups` | From the database's own history: since the last full backup and the last of any kind, the last backup failed or not and how many in 24 hours, archive logging on or not, since a log was last archived, and archives failed in 24 hours | 15 minutes |
| `db2_diag` | The diagnostic log of the last 5 minutes (`PD_GET_DIAG_HIST`): its records by level, the administration notifications at warning and above, and each message, how often | 5 minutes |
| `db2_hadr` | The database's HADR role; and for each standby: connected, in peer state (with its sync mode), the log it has not received, the log it has not replayed, how far behind in time, heartbeats missed, its spool, and how long the primary's commits have waited for it | minute |

**`lock_waiting` and `blockers` are the waits nobody ends.** Db2 waits for a lock for ever unless `LOCKTIMEOUT` says otherwise: an application left with a transaction open holds its rows until someone ends it, and everyone who wants them waits. `longest_lock_wait_seconds` says for how long; `blockers` how many heads there are.

**`log_holder_seconds` is the transaction the log cannot pass.** Db2 cannot reuse a log file while the oldest open transaction is in it. One transaction left open is enough for the log to fill (`log_used_pct`, `secondary_logs`), and then every writer gets `SQL0964C`. The application holding it is named.

**`tablespace_used_pct` means what `auto_resize` says.** A tablespace that grows by itself is near 100 between growths, as it should be: watch `tablespace_max_used_pct` (when it has a most) and `filesystem_used_pct` for it. One that cannot grow is full at 100: its next insert gets `SQL0289N`.

**`db2_diag` reads the notifications, not the noise.** Db2's diagnostic log has many records at level error that are Db2's own: an internal return code on its way, a configuration file it could not open. The administration notifications (`ADM` messages) are what Db2 writes for its administrators: a log full, a tablespace full, a lock escalation, an archive failed. `notification_count` names each.

**`commit_wait_ms_count` is what a standby costs.** In `SYNC` and `NEARSYNC`, the primary's commits wait for the standby. A standby that stops answering stops them all, until `HADR_TIMEOUT` passes and the primary runs on alone (`connected 0`): the count is how long they waited.

**A standby is asked nothing.** Unless reads on standby are on, a standby takes no connection (`SQL1776N`): point `db2_hadr` at the primary. Pointed at the standby, it reads `role 1 role=standby`, and nothing more.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `db2.up`.

```text
+--------------------------------------------------------------------------------------------------+
| db2_status   db2.<metric>   every 1m                                                             |
+----------------------------+---------------------------------------------------------------------+
| up                         | 1 when the database answers; 0, with reason= unreachable, when it   |
|                            | does not                                                            |
| info                       | 1, tagged database=<its name>, instance=<its instance> and          |
|                            | version=<DB2 v12.1.6.0, as _>                                       |
| uptime_seconds             | since the instance started                                          |
| active                     | 1 when the database is active, else 0; tagged status=<ACTIVE,       |
|                            | QUIESCE_PEND, QUIESCED, ROLLFWD>                                    |
| activated                  | 1 when someone activated the database (ACTIVATE DATABASE), else 0:  |
|                            | it starts with its first connection, and stops with its last;       |
|                            | tagged activation=<explicit, none>                                  |
| connections                | the connections now                                                 |
| executing                  | of those, working now (this job among them)                         |
| lock_waiting               | applications waiting for a lock                                     |
| longest_lock_wait_seconds  | the longest of those waits                                          |
| blockers                   | applications holding a lock others wait for, themselves waiting for |
|                            | none (the heads)                                                    |
| locks_held                 | the locks held now                                                  |
| lock_list_used_pct         | of the lock list (locklist), in use; not read when locklist is      |
|                            | AUTOMATIC                                                           |
| transactions               | transactions open now, but this job's                               |
| oldest_transaction_seconds | the oldest of them                                                  |
| lock_waits_count           | since the database started (a running total)                        |
| lock_timeouts_count        | the same                                                            |
| deadlocks_count            | the same                                                            |
| lock_escalations_count     | the same: row locks turned into a table's                           |
| commits_count              | the same                                                            |
| rollbacks_count            | the same                                                            |
| sorts_count                | the same                                                            |
| sort_overflows_count       | the same: sorts that ran out of memory                              |
| package_cache_hit_pct      | of the package cache's lookups, those found                         |
| bufferpool_hit_pct         | of each buffer pool's reads (data and index), those found in        |
|                            | memory; tagged bufferpool=<its name>                                |
+----------------------------+---------------------------------------------------------------------+
| GOOD  up 1; active 1; activated 1; lock_waiting 0 or brief; oldest_transaction_seconds in        |
|       minutes; bufferpool_hit_pct above 95; package_cache_hit_pct above 95; deadlocks_count and  |
|       lock_escalations_count steady.                                                             |
| WATCH activated 0 (each first connection starts the database, each last stops it);               |
|       longest_lock_wait_seconds above 60; oldest_transaction_seconds above 600 (the log cannot   |
|       be reused past it); lock_list_used_pct above 60 (escalations come next); deadlocks_count,  |
|       lock_timeouts_count, lock_escalations_count or sort_overflows_count rising;                |
|       bufferpool_hit_pct below 90; uptime_seconds back near 0: the instance started again.       |
| BAD   up 0; active 0; longest_lock_wait_seconds above 300; oldest_transaction_seconds above 3600 |
|       while the log fills (db2.storage.log_used_pct).                                            |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| db2_storage   db2.storage.<metric>   cron 2/5 * * * *                                            |
+-------------------------+------------------------------------------------------------------------+
| tablespaces             | in the database                                                        |
| tablespace_normal       | 1 when the tablespace is NORMAL, else 0; tagged tablespace=<its name>  |
|                         | and state=<its state>                                                  |
| tablespace_used_pct     | of its usable space, in use (DMS and automatic storage); tagged        |
|                         | auto_resize=<yes, no>: one that grows by itself will be near 100       |
|                         | between growths                                                        |
| tablespace_free_bytes   | its usable space free                                                  |
| tablespace_max_used_pct | for one that grows by itself and has a most (MAXSIZE): the share of    |
|                         | that in use                                                            |
| containers_inaccessible | containers Db2 cannot reach                                            |
| filesystem_used_pct     | the fullest file system under a tablespace's containers                |
| log_used_pct            | of the transaction log it may use (primary and secondary), in use      |
| log_used_bytes          | in use                                                                 |
| log_available_bytes     | still free                                                             |
| secondary_logs          | secondary log files taken (the primary ones were not enough)           |
| log_holder_seconds      | how long the transaction that holds the oldest log has been open;      |
|                         | tagged application=<its name>                                          |
| backup_pending          | 1 when the database waits for a backup before it can be used, else 0   |
| restore_pending         | the same, for a restore                                                |
| rollfwd_pending         | the same, for a rollforward                                            |
| up                      | 0, with reason=unreachable, when the database does not answer (and     |
|                         | nothing else is printed)                                               |
+-------------------------+------------------------------------------------------------------------+
| GOOD  tablespace_normal 1; tablespace_used_pct below 80 (for one that does not grow by itself);  |
|       filesystem_used_pct below 80; log_used_pct below 50; secondary_logs 0; no pending.         |
| WATCH tablespace_used_pct above 80 where auto_resize=no; tablespace_max_used_pct above 80;       |
|       filesystem_used_pct above 80; log_used_pct above 50; secondary_logs above 0;               |
|       log_holder_seconds in minutes.                                                             |
| BAD   tablespace_normal 0; containers_inaccessible above 0; tablespace_used_pct above 95 where   |
|       auto_resize=no; filesystem_used_pct above 95; log_used_pct above 85 (SQL0964C, the log is  |
|       full, comes next); any pending 1.                                                          |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| db2_backups   db2.backups.<metric>   cron 12/15 * * * *                                          |
+--------------------------+-----------------------------------------------------------------------+
| last_full_backup_seconds | since the last full backup that succeeded ended (none in the history: |
|                          | no reading)                                                           |
| last_backup_seconds      | since the last backup of any kind that succeeded ended                |
| backup_failed            | 1 when the last backup failed, else 0; tagged sqlcode=<its SQLCODE>   |
| backups_failed_24h       | backups that failed in the last 24 hours                              |
| archive_logging          | 1 when logs are archived (LOGARCHMETH1 not OFF), else 0               |
| last_log_archive_seconds | since a log was last archived                                         |
| log_archives_failed_24h  | archives that failed in the last 24 hours                             |
| up                       | 0, with reason=unreachable, when the database does not answer (and    |
|                          | nothing else is printed)                                              |
+--------------------------+-----------------------------------------------------------------------+
| GOOD  last_full_backup_seconds within your schedule (a day, a week); backup_failed 0;            |
|       archive_logging 1 where you recover to a point in time; last_log_archive_seconds near your |
|       log's pace.                                                                                |
| WATCH last_full_backup_seconds past your schedule; backups_failed_24h above 0;                   |
|       last_log_archive_seconds far past your log's pace (archiving may have stopped).            |
| BAD   backup_failed 1; log_archives_failed_24h above 0; last_full_backup_seconds far past your   |
|       schedule.                                                                                  |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| db2_diag   db2.diag.<metric>   cron 4/5 * * * *                                                  |
+--------------------+-----------------------------------------------------------------------------+
| records            | of the last DB2_DIAG_SECONDS, in the diagnostic log                         |
| critical           | of those, critical                                                          |
| severe             | of those, severe                                                            |
| errors             | of those, at level error (many are Db2's own)                               |
| warnings           | of those, warnings                                                          |
| notifications      | administration notifications (ADM) at warning and above                     |
| notification_count | of each message (ADM, and others with a number), how many, tagged           |
|                    | message=<ADM1823 ...> and level=<critical, severe, error, warning>; the 20  |
|                    | most frequent                                                               |
| up                 | 0, with reason=unreachable, when the database does not answer (and nothing  |
|                    | else is printed)                                                            |
+--------------------+-----------------------------------------------------------------------------+
| GOOD  critical 0; severe 0; notifications 0.                                                     |
| WATCH notifications above 0: notification_count says which (look the message up: db2 ? ADM1823); |
|       warnings rising.                                                                           |
| BAD   critical above 0; severe above 0; a notification at level error or above.                  |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| db2_hadr   db2.hadr.<metric>   every 1m                                                          |
+----------------------+---------------------------------------------------------------------------+
| role                 | 1, tagged role=<standard, primary, standby>                               |
| standbys             | the standbys the primary has (0: no HADR)                                 |
| connected            | 1 when the standby is connected, else 0; tagged standby=<its host> and    |
|                      | status=<CONNECTED, DISCONNECTED, CONGESTED>                               |
| peer                 | 1 when it is in PEER state, else 0; tagged state=<PEER, REMOTE_CATCHUP,   |
|                      | DISCONNECTED ...> and syncmode=<SYNC, NEARSYNC, ASYNC, SUPERASYNC>        |
| log_gap_bytes        | the log the standby has not received yet                                  |
| replay_gap_bytes     | the log it has received and not replayed                                  |
| log_lag_seconds      | how far the log it has received trails the primary's, in time (0 once it  |
|                      | has caught up: just after it starts, the times can differ while the log   |
|                      | does not)                                                                 |
| replay_lag_seconds   | how far the log it has replayed trails the primary's: what a takeover now |
|                      | would not have                                                            |
| heartbeats_missed    | heartbeats it missed (a running total)                                    |
| spool_used_pct       | of its log spool, in use (when it spools)                                 |
| commit_wait_ms_count | how long the primary's commits have waited for it (a running total)       |
| up                   | 0, with reason=unreachable, when the database does not answer (and        |
|                      | nothing else is printed)                                                  |
+----------------------+---------------------------------------------------------------------------+
| GOOD  connected 1; peer 1 (in SYNC and NEARSYNC); gaps near 0; replay_lag_seconds in seconds.    |
| WATCH peer 0 with state=REMOTE_CATCHUP (catching up: commits do not wait for it meanwhile);      |
|       replay_lag_seconds in minutes; commit_wait_ms_count rising fast (the standby slows the     |
|       primary); heartbeats_missed rising.                                                        |
| BAD   connected 0 (the primary runs with no standby); log_gap_bytes growing; replay_lag_seconds  |
|       growing without end.                                                                       |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the databases in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `db2.up` | 1 |  | 0: `reason` says why | `reason=unreachable` with nothing listening |
| `db2.activated` | 1 | 0: each first connection starts the database |  | 1 for a database activated; `activation=explicit` |
| `db2.longest_lock_wait_seconds` | 0 or brief | Above 60 | Above 300 | 26, one application waiting for a row another held |
| `db2.blockers` | 0 | Above 0 for long |  | 1 |
| `db2.oldest_transaction_seconds` | Minutes | Above 600 | Above 3600 while the log fills | 29, the transaction left open |
| `db2.deadlocks_count` | Steady | Rising |  | 1, two sessions each holding the row the other wanted |
| `db2.lock_escalations_count` | Steady | Rising: the lock list is too small |  | 2, 3000 rows updated with a lock list of 50 pages |
| `db2.bufferpool_hit_pct` (by `bufferpool`) | Above 95 | Below 90 |  | 89.28 (a test database, cold) |
| `db2.storage.tablespace_normal` (by `tablespace`) | 1 |  | 0: `state` says why | 0 with `state=BACKUP_PENDING`, after a `LOAD ... COPY NO` |
| `db2.storage.tablespace_used_pct` (by `tablespace`) | Below 80 where `auto_resize=no` | Above 80 | Above 95 | 100.00 for a 2 MB tablespace that cannot grow (`SQL0289N`) |
| `db2.storage.filesystem_used_pct` (by `tablespace`) | Below 80 | Above 80 | Above 95 | the test machine's disk |
| `db2.storage.log_used_pct` | Below 50 | Above 50 | Above 85 | 98.91: a transaction inserted until `SQL0964C`, and held it |
| `db2.storage.secondary_logs` | 0 | Above 0 |  | 2, both taken |
| `db2.storage.log_holder_seconds` | Seconds | Minutes |  | 39, `application=db2bp` |
| `db2.backups.last_full_backup_seconds` | Within your schedule | Past it | Far past it | 145 |
| `db2.backups.backup_failed` | 0 |  | 1 | 1 with `sqlcode=-2036` (a backup to a folder that is not there) |
| `db2.backups.last_log_archive_seconds` | Near your log's pace | Far past it: archiving may have stopped |  | 6 |
| `db2.diag.notification_count` (by `message`) | None | Any warning | Any error | ADM1823 (the log full, error), ADM6044 (a tablespace full, error), ADM5502 (a lock escalation), ADM1822 (the log nearly full) |
| `db2.diag.severe` | 0 |  | Above 0 | 3 |
| `db2.hadr.connected` (by `standby`) | 1 |  | 0: the primary runs alone | 0 with `status=DISCONNECTED`, the standby cut off |
| `db2.hadr.peer` (by `standby`) | 1 | 0 with `state=REMOTE_CATCHUP` | 0 with `state=DISCONNECTED` | 1, then 0, then 1 again once the standby was back |
| `db2.hadr.replay_lag_seconds` (by `standby`) | Seconds | Minutes | Growing without end | 160 while cut off; 0 once caught up |
| `db2.hadr.commit_wait_ms_count` (by `standby`) | Steady | Rising fast |  | from 0 to 26667: the primary's commits waited 26 seconds for the standby cut off |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-29 by `tests/integration/backends/scripts/run-db2.sh`, against `compose.db2.yaml`: **IBM Db2 12.1.6.0 Community Edition**, as IBM publishes it (`icr.io/db2_community/db2`), on Red Hat Enterprise Linux 9.8, in Docker on Fedora 44. Two servers: `db2a` with `TESTDB`, and `db2b`, its **HADR standby** (`NEARSYNC`), restored from an online backup. On `db2a`, a second database, `TRBDB`, with logs of 3 + 2 MB, archived, put in trouble on purpose: a row held with its transaction open and a session waiting for it; two sessions that deadlock; 3000 rows updated with a lock list of 50 pages; a 2 MB tablespace that cannot grow, filled; a `LOAD ... COPY NO`; a backup to a folder that is not there; and a transaction that inserts until the log is full (`SQL0964C`), and holds it. Then the standby cut off (paused) while the primary writes, and back. The role was granted exactly as above, read from this page; the pack ran as `vigil`, with IBM's CLI driver 12.1.4, in a container of its own.

- **On Fedora**: each reading checked: the database by name and version, active and activated; one application waiting for a lock, for seconds, held by one head; the transactions open; the deadlock, the lock escalations and the lock waits counted; locks held and the lock list in use; the tablespace full, `auto_resize=no`; the one waiting for a backup, `BACKUP_PENDING`; the log 98.91% used, secondary logs taken, and the transaction holding it, named; the file systems; nothing pending; the last full backup, minutes ago; the failed one, `sqlcode=-2036`; logs archived; the notifications: the log full (ADM1823), nearly full (ADM1822), a tablespace full (ADM6044), a lock escalation (ADM5502); HADR in peer state; the standby cut off: not connected, `DISCONNECTED`, and the primary's commits waiting 26 seconds for it; the standby back, in peer state; the standby asked, saying so. Then a wrong password (the run fails, and says the login was refused, `SQL30082N`), nothing listening (`up 0`), a user with no grants (refused at its connection, `SQL1060N`), and the password on no process's command line. **29 passed, 0 failed**; then `service-packs.sh` through Vigil, in the client as `vigil` (enable, the secret it names, precheck, every job, a lock waited on, the log nearly full, the password in no log, metric or state file, the metrics in the backend): **14 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/fedora/pack-db2/console.txt)).
- **On macOS 12** (bash 3.2, IBM's macOS driver 11.5.9), against the same servers, held, through SSH tunnels: every job read the same trouble (the lock waited on, the deadlock and escalation, the full tablespace and the one pending, the log, the failed backup, the full log's notice, the primary and its standby, the standby asked), and a wrong password: **8 passed, 0 failed**; through Vigil: **14 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/macos/pack-db2-macos/console.txt)).
- **On Windows 11** (as an account that is not an administrator, IBM's Windows driver 12.1.4), the same, under **Windows PowerShell 5.1 and PowerShell 7**, and nothing listening: **18 passed, 0 failed**; through Vigil under each (with a wrong password, a database that does not answer, and the password written nowhere): **16 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/windows/pack-db2-windows/console.txt)).

**What the run taught the pack:**

- **`db2cli` exits 0 when a statement fails**: it carries on to the next, and says what failed in an `SQLState` line. The jobs read those lines, and fail when one is not a warning.
- **`TIMESTAMPDIFF` estimates**: Db2 counts 30-day months and 365-day years in it. Every age here is counted exactly, from `DAYS()` and `MIDNIGHT_SECONDS()`.
- **Db2 prints `.05`**, with no 0 before the point: the jobs add it.
- **A client that asks for `SERVER_ENCRYPT` is refused by a server set for `SERVER`** (`SQL30082N`, reason 17), and the other way round. The jobs leave the choice to the server, unless `DB2_AUTHENTICATION` says.
- **A database nobody activated starts and stops with each connection**: the first test server, with no `ACTIVATE DATABASE`, started its database 36 times in 10 minutes, archiving logs as it stopped, because the probe connected. `activated` reads it.
- **The diagnostic log's level `error` is mostly Db2's own noise** (an internal return code, a configuration export it could not open): the job counts the levels, and names the administration notifications, which are what matter.
- **HADR's log times can lag while its log does not**: just after the standby started, `PRIMARY_LOG_TIME` and `STANDBY_LOG_TIME` were 119 seconds apart with no byte between them. The time behind is counted only while the standby's position is behind the primary's.
- **A standby cut off in `NEARSYNC` stops the primary's commits** until `HADR_TIMEOUT` (30 seconds here): 26 seconds of waiting, in `commit_wait_ms_count`.
- **A table goes where Db2 puts it**: the test's table for filling the log, created with no tablespace named, went into the full 2 MB one, and filled that instead (`SQL0289N`, not `SQL0964C`). It names its tablespace now.
- **IBM's driver needs `libcrypt.so.1`**, which Fedora 44 no longer installs: `libxcrypt-compat`.
- **On Windows, a job started from PowerShell 7 runs in 5.1 with 7's module path**, and 5.1 cannot load `Get-Acl`'s module then: the first run through Vigil under PowerShell 7 failed every job before it connected. The jobs set their folder's access through .NET now.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
