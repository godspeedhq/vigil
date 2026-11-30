# The influxdb pack

An InfluxDB server, 1, 2 or 3, from what it says about itself. The pack reads whether it answers, its version, whether it says it is healthy and, for InfluxDB 2, ready. The points it writes, and those that fail or are dropped: outside their retention, past a series limit. Its write and query requests and those refused; its queries and those that failed; logins refused. Its series, the database with the most, its shards and the disk they take, its write-ahead log and cache, compactions and writes to them that failed. InfluxDB 2's task runs and those that failed; InfluxDB 1's continuous queries and subscriptions. InfluxDB 3's lines rejected, its query memory, and its object store's errors.

InfluxDB keeps answering while what is written to it goes nowhere. A point older than its retention, or a write that would pass InfluxDB 1's series limit, is dropped, and only the writer is told; a writer that logs its errors nowhere loses data with no one the wiser. A task or a continuous query whose bucket or database is gone fails each time it runs, and the downsampled data a dashboard reads simply stops (InfluxDB 1 logs that failure at level info). A subscription to a Kapacitor that is not there fails with every write. And InfluxDB 2 says on `/health` that it is healthy while it is still starting, refusing every write until it is ready. Each of these is in what it counts, and the pack reads it.

**Read-only: every request is a GET.** The pack reads InfluxDB's own pages and changes nothing, whatever its login would allow. It needs `curl` and `awk` on Linux and macOS, and nothing but PowerShell on Windows.

1. `vigil pack enable influxdb`, and, where it is not `http://localhost:8086`, set `INFLUXDB_URL` in the jobs' `env` lines (InfluxDB 3 listens on `8181`).
2. **InfluxDB 1 and 2 need no login**: their `/health`, `/ready`, `/metrics` and (InfluxDB 1) `/debug/vars` answer anyone, authentication on or not. That is also true for anyone else who can reach the port: `/debug/vars` names every database. Keep the port where only those who should can reach it. (InfluxDB 1 with `pprof-auth-enabled` asks a login there: set `INFLUXDB_USER` and a `secret = INFLUXDB_PASSWORD=secret:INFLUXDB_PASSWORD` line.)
3. **InfluxDB 3 asks a token for every page**, its health and metrics included, and InfluxDB 3 Core has only one kind of token: an admin token. Rather than give Vigil that, start it with `--disable-authz health,ping,metrics`, and the pack needs no token at all. Otherwise: `vigil secret set INFLUXDB_TOKEN`, and a `secret = INFLUXDB_TOKEN=secret:INFLUXDB_TOKEN` line on each job.

**InfluxDB that does not answer is a reading**, `up 0`, and the run succeeds: alert on it in your backend. A run fails only when the answer is wrong (a login refused on a page every job needs, or something that is not HTTP), and says why.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `curl`, `awk` | `curl`, `awk` (built in) | Nothing: PowerShell 5.1 or later, and .NET |
| InfluxDB | InfluxDB OSS 1.8 and later, InfluxDB OSS 2.x, InfluxDB 3 Core and Enterprise (tested: 1.11.8, 2.10.1, 3 Core 3.12.3) | | |
| Its address | reachable from the Vigil machine: `INFLUXDB_URL` (default `http://localhost:8086`) | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `influxdb_status` | Up or not; its version and line (1.x, 2.x, 3-core, 3-enterprise); healthy, and InfluxDB 2's checks that fail; InfluxDB 2 ready or still starting; since it started | minute |
| `influxdb_writes` | Points written, failed, and dropped (outside their retention, past a series limit); write requests and those refused; bytes; writes to its shards that failed or timed out | minute |
| `influxdb_queries` | Queries run, failed and running; on average, how long; requests refused (4xx) and failed (5xx); logins refused (InfluxDB 1); panics; InfluxDB 3's query memory and queries stopped for want of it | minute |
| `influxdb_storage` | Databases or buckets; series, and InfluxDB 1's database with the most; measurements; shards and the disk they take; the write-ahead log and cache; writes to them and compactions that failed; InfluxDB 3's Parquet cache and object store errors | 3/5 * * * * |
| `influxdb_tasks` | InfluxDB 2's task runs, failed and running, its workers and queue; InfluxDB 1's continuous queries and those that failed, its subscriptions and the sends that failed | 1/5 * * * * |

Each job's script says, in its header, what every metric means and what healthy, watch and bad look like.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `influxdb.up`.

```text
+--------------------------------------------------------------------------------------------------+
| influxdb_status   influxdb.<metric>   every 1m                                                   |
+----------------------+---------------------------------------------------------------------------+
| up                   | 1 when the server answered, else 0                                        |
| info                 | always 1, tagged version= and line=<1.x, 2.x, 3-core or 3-enterprise>     |
| health               | 1 when it says it is healthy (InfluxDB 1 and 2: "pass"; 3: "OK")          |
| health_checks_failed | InfluxDB 2: its checks that fail (bolt, sqlite, query, shards,            |
|                      | task-scheduler ...)                                                       |
| ready                | InfluxDB 2: 1 when it is ready; 0 while it starts (it refuses writes and  |
|                      | queries then)                                                             |
| uptime_seconds       | since it started                                                          |
+----------------------+---------------------------------------------------------------------------+
| GOOD  up 1; health 1; ready 1 on InfluxDB 2; uptime_seconds growing.                             |
| WATCH uptime_seconds small more than once a day: it restarts (out of memory, often: the base     |
|       pack's processes job shows it).                                                            |
| BAD   up 0; health 0, or health_checks_failed above 0 (InfluxDB 2 names the check in its         |
|       /health); ready 0 for more than a few minutes: a large server reads its shards at start,   |
|       and refuses writes until it has.                                                           |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| influxdb_writes   influxdb.writes.<metric>   every 1m                                            |
+-----------------------------+--------------------------------------------------------------------+
| up                          | 1 when InfluxDB answered, else 0 (and nothing more is read)        |
| points_written_count        | points (InfluxDB 3: lines) written and kept (a running total)      |
| points_failed_count         | points it failed to write, or (InfluxDB 3) lines it rejected (a    |
|                             | running total)                                                     |
| points_dropped_count        | points dropped: outside their retention, or past a series limit    |
|                             | (InfluxDB 1 and 2; a running total)                                |
| write_requests_count        | write requests (a running total)                                   |
| write_bytes_count           | bytes written to it (a running total)                              |
| write_requests_active       | InfluxDB 1: write requests being handled now                       |
| write_errors_count          | InfluxDB 1: writes to its shards that failed (a running total)     |
| write_timeouts_count        | writes to its shards that timed out (InfluxDB 1 and 2; a running   |
|                             | total)                                                             |
| write_requests_failed_count | InfluxDB 2 and 3: write requests refused or failed, any status but |
|                             | success (a running total; a token refused is not among them)       |
+-----------------------------+--------------------------------------------------------------------+
| GOOD  points_written_count moving at the rate your writers send; points_failed_count,            |
|       points_dropped_count and the failed requests flat.                                         |
| WATCH points_dropped_count moving: points older than their retention (a writer's clock, or a     |
|       backfill), or a series limit reached (InfluxDB 1: max-series-per-database);                |
|       write_requests_failed_count moving: a writer refused (a database or bucket not there, a    |
|       token that may not write, lines that do not parse).                                        |
| BAD   points_written_count flat while writers send: nothing is kept; points_failed_count or      |
|       write_errors_count moving: writes to its shards fail (disk full, or a shard that cannot be |
|       opened); write_timeouts_count moving.                                                      |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| influxdb_queries   influxdb.queries.<metric>   every 1m                                          |
+---------------------------+----------------------------------------------------------------------+
| up                        | 1 when InfluxDB answered, else 0 (and nothing more is read)          |
| queries_count             | queries run (a running total)                                        |
| queries_active            | queries running now (InfluxDB 1 and 2)                               |
| query_avg_ms              | a query, on average since it started, in milliseconds                |
| requests_count            | InfluxDB 1 and 3: HTTP requests (a running total; InfluxDB 2 counts  |
|                           | only those that succeed)                                             |
| client_errors_count       | requests refused, 4xx: lines or queries that do not parse, a         |
|                           | database or bucket not there (InfluxDB 2: its writes and queries; a  |
|                           | running total)                                                       |
| server_errors_count       | requests that failed, 5xx (InfluxDB 2: its writes and queries; a     |
|                           | running total)                                                       |
| auth_failed_count         | InfluxDB 1: logins refused, 401 (a running total; InfluxDB 2 and 3   |
|                           | count them nowhere this pack can read)                               |
| panics_count              | InfluxDB 1 and 3: panics it recovered from, or threads that panicked |
|                           | (a running total)                                                    |
| queries_failed_count      | InfluxDB 2 and 3: queries that failed: did not compile, failed as    |
|                           | they ran, or were refused (a running total)                          |
| query_memory_used_pct     | InfluxDB 3: its query memory pool in use, of its limit               |
| query_out_of_memory_count | InfluxDB 3: queries stopped for want of memory (a running total)     |
+---------------------------+----------------------------------------------------------------------+
| GOOD  queries_failed_count, server_errors_count and auth_failed_count flat; query_avg_ms steady. |
| WATCH client_errors_count or queries_failed_count moving: dashboards or tasks with queries that  |
|       no longer work (a measurement renamed, a bucket deleted); auth_failed_count moving: a      |
|       client with a stale token or password, or someone guessing; query_avg_ms rising.           |
| BAD   server_errors_count moving; panics_count moving; query_out_of_memory_count moving, or      |
|       query_memory_used_pct near 100: queries are stopped for want of memory.                    |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| influxdb_storage   influxdb.storage.<metric>   cron 3/5 * * * *                                  |
+---------------------------+----------------------------------------------------------------------+
| up                        | 1 when InfluxDB answered, else 0 (and nothing more is read)          |
| databases                 | InfluxDB 1: databases (with _internal)                               |
| series                    | series, over every database or bucket (InfluxDB 1 and 2)             |
| series_max_database       | InfluxDB 1: the series of the database with the most: what           |
|                           | max-series-per-database limits                                       |
| measurements              | InfluxDB 1: measurements                                             |
| shards                    | shards (InfluxDB 1 and 2)                                            |
| disk_bytes                | bytes its shards take on disk, their write-ahead logs included       |
|                           | (InfluxDB 1 and 2)                                                   |
| wal_bytes                 | bytes its write-ahead logs take on disk (InfluxDB 1 and 2)           |
| cache_bytes               | bytes of points in memory, not yet written to its shards (InfluxDB 1 |
|                           | and 2)                                                               |
| cache_writes_failed_count | writes to its cache that failed or were dropped (InfluxDB 1 and 2; a |
|                           | running total)                                                       |
| wal_writes_failed_count   | writes to its write-ahead log that failed (InfluxDB 1 and 2; a       |
|                           | running total)                                                       |
| compactions_failed_count  | compactions that failed (InfluxDB 1 and 2; a running total)          |
| buckets                   | InfluxDB 2: buckets (with _monitoring and _tasks)                    |
| compactions_queued        | InfluxDB 2: compactions waiting                                      |
| parquet_cache_bytes       | InfluxDB 3: bytes of Parquet files it keeps in memory                |
| object_store_errors_count | InfluxDB 3: requests to its object store that failed (a running      |
|                           | total)                                                               |
+---------------------------+----------------------------------------------------------------------+
| GOOD  series steady, or growing with your fleet; the failed counts flat; wal_bytes and           |
|       cache_bytes rising and falling as the cache is written out.                                |
| WATCH series growing without end: a tag with values that never repeat (a request ID, a           |
|       timestamp, a container ID); series_max_database near max-series-per-database (InfluxDB 1:  |
|       writes past it are dropped); compactions_queued staying up.                                |
| BAD   compactions_failed_count, wal_writes_failed_count or cache_writes_failed_count moving: a   |
|       disk full or failing; cache_bytes near cache-max-memory-size (InfluxDB 1 and 2 refuse      |
|       writes past it); object_store_errors_count moving (InfluxDB 3).                            |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| influxdb_tasks   influxdb.tasks.<metric>   cron 1/5 * * * *                                      |
+--------------------------------+-----------------------------------------------------------------+
| up                             | 1 when InfluxDB answered, else 0 (and nothing more is read)     |
| continuous_queries_ok_count    | InfluxDB 1: continuous queries run (a running total)            |
| continuous_queries_failed_coun | InfluxDB 1: continuous queries that failed (a running total)    |
| t                              |                                                                 |
| subscriptions                  | InfluxDB 1: subscriptions: where it sends a copy of what is     |
|                                | written                                                         |
| subscription_points_count      | InfluxDB 1: points sent to them (a running total)               |
| subscription_failures_count    | InfluxDB 1: sends to them that failed (a running total)         |
| task_runs_count                | InfluxDB 2: task runs finished (a running total)                |
| task_runs_failed_count         | InfluxDB 2: of them, those that failed (a running total)        |
| task_runs_active               | InfluxDB 2: task runs running now                               |
| task_workers_busy_pct          | InfluxDB 2: its task workers busy                               |
| task_queue_used_pct            | InfluxDB 2: its queue of task runs, full                        |
| task_schedule_failures_count   | InfluxDB 2: tasks it failed to schedule (a running total)       |
+--------------------------------+-----------------------------------------------------------------+
| GOOD  task_runs_failed_count and continuous_queries_failed_count flat;                           |
|       subscription_failures_count flat.                                                          |
| WATCH task_workers_busy_pct or task_queue_used_pct high for long: more tasks than workers;       |
|       subscription_points_count flat while points are written: a subscription that delivers      |
|       nothing.                                                                                   |
| BAD   task_runs_failed_count or continuous_queries_failed_count moving: downsampled data is no   |
|       longer written (a bucket or database renamed or deleted, a query that no longer compiles); |
|       subscription_failures_count moving: a Kapacitor or other subscriber that does not answer.  |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures each script's header explains; "In our tests" is what the stack in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now. Graph the `_count` totals as rates: "rising" means its rate is above zero, "flat" that it is zero.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `influxdb.up`, `health` | 1 |  | 0 | `up 0` where nothing listened; `health 1` on all four servers |
| `influxdb.ready` | 1 |  | 0 for minutes: it refuses writes until it has read its shards | 0 at InfluxDB 2's first start, with `health 1`; then 1 |
| `influxdb.writes.points_dropped_count` | Flat | Rising: points outside their retention, or past the series limit |  | 151 on InfluxDB 1: a point 3 days old in a 1 h policy, and 150 series past a limit of 100; 1 on InfluxDB 2 |
| `influxdb.writes.write_requests_failed_count` | Flat | Rising: a writer refused |  | 3 on InfluxDB 2 (a line that does not parse, a bucket not there, the old point; not the wrong token); 6 or more on InfluxDB 3 |
| `influxdb.writes.points_failed_count` | Flat |  | Rising: writes to its shards fail | 8 on InfluxDB 3: the lines it rejected, among them the two of three that did not parse |
| `influxdb.queries.queries_failed_count` | Flat | Rising: a dashboard or task whose query no longer works |  | 4 on InfluxDB 2 (a query that does not parse, and the failing task's runs) |
| `influxdb.queries.auth_failed_count` | Flat | Rising: a stale password, or someone guessing |  | 1 on InfluxDB 1, for a wrong password |
| `influxdb.storage.series`, `series_max_database` | Steady | Growing without end: a tag whose values never repeat; near max-series-per-database |  | 46 series, 26 in the largest database (InfluxDB 1) |
| `influxdb.storage.compactions_failed_count`, `wal_writes_failed_count`, `cache_writes_failed_count` | Flat |  | Rising: a disk full or failing | 0 |
| `influxdb.storage.object_store_errors_count` | Flat after start |  | Rising | 4 on a new InfluxDB 3, from the files it looks for at start (not there yet), and then flat |
| `influxdb.tasks.task_runs_failed_count` | Flat |  | Rising: downsampled data is no longer written | Every run of the task that reads a bucket not there (InfluxDB 2) |
| `influxdb.tasks.continuous_queries_failed_count` | Flat |  | Rising: the same, on InfluxDB 1 | 1 and rising: the continuous query into a database since dropped |
| `influxdb.tasks.subscription_failures_count` | Flat |  | Rising: a subscriber that does not answer | 6 and rising: the subscription to a host that is not there |

## How it was tested

**Tested** on 2026-11-29 by `tests/integration/backends/scripts/run-influxdb.sh`, against `compose.influxdb.yaml`: **InfluxDB 1.11.8** with authentication on and a limit of 100 series a database, **InfluxDB 2.10.1**, and **InfluxDB 3 Core 3.12.3** twice: as it ships, a token for every page (`i3`), and with its health and metrics pages open (`i3o`, `--disable-authz health,ping,ready,metrics`). Each put in trouble on purpose: on InfluxDB 1, points written in batches; a line that does not parse; a database not there; a point 3 days old in a 1-hour policy; 150 series written to a database that allows 100; a continuous query into a database since dropped; a subscription to a host that is not there; a query that does not parse; a wrong password. On InfluxDB 2, set up through its API, the same writes, a wrong token, a Flux task that reads a bucket not there every 10 seconds, and a query that does not parse. On InfluxDB 3, lines written, a batch with two lines of three that do not parse, writes with no token, and queries that fail. InfluxDB 3 needs a processor with AVX2 (x86-64-v3), which the Fedora test machine has not: it ran on the HP test machine's Docker, reached through SSH tunnels.

- **On Fedora** (Fedora 44, bash 5.3): every job against all four servers, and what each read: the versions and lines; the 151 points dropped and the shard write that failed (InfluxDB 1); the write requests refused, 3 of 4 (InfluxDB 2: the wrong token is not among them); the 2 lines rejected (InfluxDB 3); queries that failed, requests refused, the wrong password; databases, buckets, series, the database with the most, shards; the continuous query and the subscription failing; every run of the task failed. InfluxDB 2 read at its first start: healthy, and not yet ready. InfluxDB 3 with no token where it asks one (the run fails, saying so), and nothing listening. **47 passed, 0 failed**; then `service-packs.sh` through Vigil, against InfluxDB 1: **12 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/fedora/pack-influxdb/console.txt)).
- **On Windows**, on the HP test machine (Windows 11) as an account that is not an administrator, against the same servers: every job against all four under Windows PowerShell 5.1 and PowerShell 7, each printing the same metric names and tags as the Linux scripts just before (20 of 20 under each), the same readings checked, no token and nothing listening: **16 passed, 0 failed**; through Vigil, **10 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/windows/pack-influxdb-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own awk), the same, through SSH tunnels: **7 passed, 0 failed**, 20 of 20 the same as Linux; through Vigil, **12 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/macos/pack-influxdb-macos/console.txt)).

**Not tested:** InfluxDB 3 Enterprise, InfluxDB Cloud and InfluxDB Clustered; InfluxDB 1 Enterprise (its clusters' metrics); InfluxDB 1 with `pprof-auth-enabled`, where `/debug/vars` asks an admin's login; a compaction, a WAL or a cache write that fails (they need a disk that fails); InfluxDB 2's replications; InfluxDB 3's processing engine.

**What the tests found.** InfluxDB 2.10's `http_api_requests_total` counts only the requests that succeed: the four writes refused (400, 404, 422, and a wrong token's 401) were not there at all, so the pack reads InfluxDB 2's writes and queries from `http_write_request_count` and `http_query_request_count`, which carry the status; a refused token is in neither. A task that fails every run left `task_scheduler_total_execute_failure` at 0: its failures are in `task_executor_total_runs_complete{status="failed"}`. InfluxDB 2 says `pass` on `/health` while `/ready` says `starting`, and answers everything else 503 then. InfluxDB 1 counts points refused by its series limit as dropped, not failed; it checks that limit against a batch's lines before it merges duplicates (200 lines of 20 series were refused as `keys=200` past a limit of 100); it refuses a continuous query into a database not there, but one whose database is dropped later fails every run, and its log says so at level info. InfluxDB 1 answers `/debug/vars` with no login, authentication on. InfluxDB 3 Core asks a token even for `/ping` and `/health` as it ships; has only admin tokens; counts the files a new server looks for, not there yet, as object store errors (4 at start); answers `/ready` 404, though `--disable-authz` lists it; and stops at once on a processor without AVX2 (exit 132).

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
