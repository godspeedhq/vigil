# Vigil — Technical Specification

| | |
| --- | --- |
| **Project** | Vigil |
| **Organisation** | GodspeedHQ |
| **Repository** | <https://github.com/godspeedhq/vigil> |
| **Licence** | Apache License 2.0 |
| **Status** | v1 Specification, implemented in Vigil 1.0 |

---

## 1. Overview

Vigil is a lightweight, cross-platform job scheduler and supervisor that runs your scripts, attaches metrics to every run and forwards them to the observability backends you already use.

It is built entirely from operating-system-native scripts. There is no compiled agent, no runtime to install and no central server. On a brand-new Windows, Linux or macOS machine, Vigil needs nothing beyond what the OS ships with, plus a short, honest list of prerequisites (§5).

Vigil:

- Runs any script or executable on a schedule: PowerShell, bash, SQL through a database client, Java, Perl, shell scripts under Cygwin, native binaries.
- Supervises every run as an independent OS process with its own state.
- Detects failures, crashes and overruns.
- Records structured logs and a live status view of every job.
- Publishes metrics about every run, plus any metrics the job itself prints, to one or many backends at once (Datadog, Splunk, OpenTelemetry, CloudWatch, Azure Monitor and others), and to a local flat file.
- Keeps working with no network and no backend.

Vigil does not interpret the metrics. It runs your scripts, adds metrics to them and forwards them. Alerting and dashboards belong to the backend the organisation already uses.

---

## 2. Design Philosophy

### 2.1 Simplicity

The supervisor must remain small, readable and maintainable by the operators who run it. Avoid frameworks, databases, background services and dependencies.

### 2.2 Native Scripts Only

Vigil is written in the scripting language each OS ships with:

| OS | Implementation language |
| --- | --- |
| Windows | Windows PowerShell 5.1 (also runs unmodified on PowerShell 7) |
| Linux | bash |
| macOS | bash (3.2 compatible — the version macOS ships) |

Vigil must not require Python, Node.js, Java, Go, containers, agents or any compiled binary of its own. The single exception is NSSM on Windows, used only to register the service (§18.1).

The motivation is adoption: plain-text scripts can be read, reviewed and approved by an IT or security team far more easily than a binary that needs scanning, whitelisting and change approval.

### 2.3 Failure Is Expected

Scripts crash, hang, exit with misleading codes or print malformed output. None of this may compromise the supervisor or unrelated jobs.

### 2.4 Bounded Execution

Every job runs at its time, however many are due at once: the configuration is the limit (§8). A job may declare a runtime limit; when it does, the limit is enforced (§10.3).

### 2.5 Observable Behaviour

Every significant state transition is observable through logs, the status file and metrics. A failed job must never silently appear successful.

### 2.6 Local Autonomy

Vigil keeps scheduling and supervising with no network, no backend and no control plane. Every backend is optional.

### 2.7 Predictable Recovery

Supervisor restarts, worker crashes and machine reboots have documented recovery behaviour that does not depend on undocumented assumptions.

### 2.8 Honest Limits

Where a platform cannot guarantee something, Vigil documents the limit instead of pretending. Known limits are listed in §24.

---

## 3. Non-Goals

Vigil is not:

- A replacement for Kubernetes, systemd, launchd or the Windows Service Control Manager.
- A distributed or fleet-wide job scheduler. Each host runs independently; there is no shared state between hosts.
- An alerting, notification or dashboard system. That is the backend's job.
- An observability backend or metrics database.
- A configuration-management or deployment platform.
- A secrets manager.
- A sandbox for untrusted scripts.
- A remote command-execution platform.

---

## 4. Architecture

Vigil has four logical components. They communicate only through files.

```text
            +-------------------- host --------------------+
            |                                              |
  config -->|  Supervisor (tick loop)                      |
            |    reads config + all worker state files     |
            |    decides: spawn / wait / kill / report     |
            |      |                       ^               |
            |      | spawns (detached)     | reads (only)  |
            |      v                       |               |
            |  Worker  ---- writes ---->  state/<job>      |
            |    runs the job (runner + file)              |
            |    writes metric events --> spool/           |
            |                               |              |
            |  Sender (drains spool) <------+              |
            |    file | datadog | splunk | otel | ...  ----+--> backends
            +----------------------------------------------+
```

### 4.1 Supervisor

The long-running process managed by the OS service manager. Responsible for:

- Loading, validating and hot-reloading configuration.
- Evaluating every job once per tick.
- Spawning workers when jobs are due.
- Detecting crashed workers and overrunning jobs.
- Enforcing `max_runtime` where declared.
- Writing the live status file (`jobs.log`).
- Publishing its own health metrics.

The supervisor is job-agnostic. It knows nothing about sqlcmd, psql, PowerShell, Java or any tool a job uses.

Only one supervisor may own a given state directory (VIGIL-001).

### 4.2 Scheduler

The scheduling logic inside the supervisor. It decides, per tick, whether each job is due. It is implemented by Vigil and never delegates to cron, Windows Task Scheduler or launchd calendar intervals.

### 4.3 Worker

One worker process per job run.

**Launch.** Evidence of a run must exist before its process does, so a supervisor that crashes mid-launch can never mistake a started worker for a job that never ran. The supervisor:

1. Generates a unique run id.
2. Writes a launch record, `state/locks/<job id>.<run id>.launch` (`[launch]` section: job, run id, boot id, launch time (`launch_epoch`), and the configuration the run uses, below), atomically.
3. Only then starts the worker, passing the run id on its command line (`--run-id`) and in the environment (`VIGIL_RUN_ID`), and its own state directory (`--state-dir`, §16.1).

**Claim.** The worker takes ownership of the run by claiming the launch record, an operation that can succeed for exactly one party (§11.2):

- **Linux/macOS:** open the launch record, then rename it to `<job id>.<run id>.token`. The open descriptor follows the file, so it is held under its new name without a gap.
- **Windows:** open the launch record exclusively, create and exclusively hold `<job id>.<run id>.token`, then close and delete the launch record — hand over hand, so one of the two is held at every moment.

If the claim fails because the launch record is gone, the supervisor has abandoned the launch (§11.3): the worker exits at once **without running the job**.

**The configuration a run uses** is the one the supervisor is running, named in the launch record as `config`: the last valid local configuration (`state/config.valid`, §16.3), or with sources the active one (§16.5). A rejected edit therefore never stops runs. With sources, the run gets exactly the configuration it was launched with, kept by its digest however many are activated meanwhile. Without them, `state/config.valid` is one file: a newer valid configuration saved between the launch and the worker's start (a few seconds at most) is the one the run gets, never an invalid one. A launch naming no configuration (`vigil run`, or an older supervisor) gets the local file, or with sources the active one, validated by the worker.

On Windows, where every run is a fresh PowerShell process and validating costs it more than a second, the record also carries `config_sha256`, the digest of that file as the supervisor validated it: a worker whose file still has that digest does not validate it again. The Windows worker also takes the boot id from the launch record rather than working it out again. Linux and macOS validate the file and read the boot id themselves, which costs little there.

The worker then:

1. Holds its run token open for its whole life (§11.2).
2. Writes its own state file: `status=running` with its identity, the boot id and its deadline (§11.1).
3. Starts the job through its runner (§6.4). The job inherits `VIGIL_RUN_ID` and the open run token (fd 9 on Linux/macOS, an inherited handle on Windows), so a job whose worker is gone still holds its run (orphaned, §11.3).
4. Records the identity of the job process it started.
5. Captures the job's stdout and stderr to the job log, parsing metric lines (§14.3) and, for Nagios jobs, performance data (§14.4).
6. Classifies the outcome from the exit code (§10).
7. Writes the run's events, including its outcome, to the spool.
8. Writes its final state.
9. Closes and deletes its run token, and exits.

Step 7 comes before step 8 on purpose: if the final state cannot be written, the spool file still proves how the run ended (§11.3).

**A run is its job's own process.** It ends when the process the worker started ends, whatever that process started and left running (`&`, `start /b`, a service started by hand). Such a program is not the run's: it is left alone, its time is not the run's, and the job is due again as after any run. It has what the job had: its output and the run token (step 3). The output is two files on every platform, so what the program writes still has somewhere to go when the worker has gone: the worker deletes the two files when it has read them, and they are gone once the program lets go of them. On Windows the worker makes the two files its own standard output and error for the instant it starts the job, which is what a process is given whose output is not redirected. Before 1.5.13 the Windows worker read the job's output through two pipes: it waited for them to end, so a program the job left running kept the run `running`, and its job from being due, for as long as it lived; and a pipe whose reader has gone fails whoever still writes to it, which ends a batch file at its next line. On Linux and macOS the token is deleted while the program still has it open. A file that is held cannot be deleted on Windows: there the worker marks the token it cannot delete as concluded, `locks/<job id>.<run id>.resolved`, as the token of a resolved run is marked (§11.4). A marked token is no run's: the supervisor and every launcher pass over it, a run's events are not kept waiting for it (§4.5), the fetcher does not take it for a run in progress (§16.5), a run that was replaced is over although its marked token is held (§11.4), and the supervisor deletes the token and its mark once the program lets go. A token is marked where the worker has recorded the run, also where it left the job's state file to a later run (§12.3). It is not marked where the final state could not be written: that run is still the supervisor's to conclude, from its events (§11.3), which it does once the program has let go of the token. Where the worker was ended between its final state and the mark, or could not write the mark, the supervisor marks the token, as the worker would have: a held token whose run's final state is there and whose run id no process carries. A mark whose token has gone another way (by `vigil resolve`, or by the supervisor's ordinary path after a worker's delete failed on a moment's open of it) goes at the supervisor's next look at its job. The job does not inherit the worker's own standard input, output and error: for the instant it is started, none of the three is inherited, so a caller that reads `vigil run`'s output through a pipe has all of it when the run ends, not when a program the job left running ends. On PowerShell 7; on Windows PowerShell see §24. Where the two kernel calls that give the job its files cannot be made (a machine that allows no dynamic code), the Windows worker reads the job's output through pipes, as before (§24).

Workers are independent OS processes, not threads or child jobs of the supervisor. **Stopping or crashing the supervisor does not stop running workers.** A worker that finishes while the supervisor is down still records its outcome; the supervisor reads it when it returns.

### 4.4 State

Each worker owns its job's state file and is its only writer. The supervisor only reads worker state while a run may be alive, and takes over writing only once the worker provably cannot write (VIGIL-005, §12.3). There is no shared memory, socket, pipe or callback between supervisor and worker. The state file is the contract.

This is what allows workers to survive supervisor restarts, upgrades and crashes, and what lets a restarted supervisor know the exact state of every job immediately.

### 4.5 Spool and Sender

The spool is a local outbox: a directory of small text files. There is no broker and no extra software.

Workers never talk to backends. A worker writes its run's metric events to one spool file and exits, so a slow or unreachable backend can never delay a job, cause it to overrun its next run, or lose its metrics.

**Producers.** At the end of a run, the worker writes all of the run's events to `spool/incoming/<epoch>-<job id>-<run id>.events`. The supervisor writes its own events (heartbeat, `.running`, `invalid_config`, …) once per tick to `spool/incoming/<epoch>-vigil_supervisor.events`, and the sender its own (spool size, drops, backend failures) to `<epoch>-vigil_sender.events`; job ids cannot start with `vigil_`, so these names never collide with a job's. The fetcher and the log forwarder write theirs the same way (`<epoch>-vigil_fetch.events`, `<epoch>-vigil_logs.events`). A file of Vigil's own events is never written over: a supervisor that stops and one that starts can tick in the same second, and where the name of that second is still taken, in `incoming/` or further on in the spool (in `fanout/`, in a backend's queue, where a sender would put the next file of that name over it), the file is named by the first second after it that is free. Its events then carry that second too, as the events of every file in the spool carry the second their file is named by: two files of one kind that are in the spool together never say two things of one second. A store that keeps one value for a series at one time (Prometheus) keeps the first it is given and says nothing, so what the later tick said of that second, a zero that lowers a gauge for one, was lost there. Where a sender has delivered the first file before the second is made, the name is free again and the second carries the same second: that is as it always was (§24). Files are written to a temporary name and renamed, so a reader never sees a partial file. A job's events go to the job's `backends` (§6.6); Vigil's own go to every enabled backend.

**Event file format.** One event per line: a Unix timestamp, the full metric name, the value, its type (`gauge` or `count`), then every tag already applied, in order: `host`, `os`, `instance`, `job`, then `[tags]` and the job's tags (§6.6), then the event's own (a metric line's tags replace same-named ones in place):

```text
1793282403 db.backup_full.duration_seconds 867 gauge host=db01 os=windows instance=db-windows job=backup_full environment=production
```

**Sender.** The sender is a worker like any other, with one fixed job id, `vigil_sender`:

- On each tick where no sender is alive and a file in the spool has waited 30 seconds or three ticks, whichever is less, the supervisor starts one, exactly as it starts a job: detached, with its own state file, identity check (§11) and log. A file's wait is from the epoch its name starts with; a name whose epoch is in the future (a clock set back, or a file of Vigil's own that was named by the second after its own, above) or cannot be read counts as waited. What arrives in the meantime goes in the same run: the spool is never empty for long (the supervisor writes its own events every tick, and each sender run its own), so starting one at every tick with anything in the spool started one at every tick, which on Windows is a PowerShell process every tick. Batched, a 10-second tick starts a sender every 30 seconds instead of every 10; a 60-second tick still starts one every tick.
- **With no backend enabled** (no `[backend.*]`, or every one `enabled = false`), nothing would receive events, so none are sent: the supervisor writes none of its own and starts no sender. At each tick it deletes what a sender would have taken instead: a run's events file once the run is concluded (until then the file may be the only record of how the run ended, §11.3), and whatever a backend since removed left in `fanout/` or `backends/`. Runs, their state and their logs are unchanged: Vigil runs scripts reliably with no monitoring backend at all (§1). A backend added later receives events from its first tick, not before.
- **While the configuration waits for its first fetch** (§16.5), no sender is started: the configuration that says where events go is not here yet. The supervisor still writes its own events, and nothing else would bound them, since only a sender applies the limits below. So at each tick it deletes from `incoming/` what has waited longer than `[spool] max_age` (`0s`: nothing), except a run's file whose run is not concluded. The spool is bounded however long the sources stay away (VIGIL-014). What goes then is not counted, there being no sender to count it; it is said once in the supervisor's log.
- Only one sender runs at a time. It has a fixed internal `max_runtime` of 5 minutes: its state records the deadline, and the sender as its own job process, so the supervisor ends it past that as it ends a job (§10.3), recorded `timed_out`. On Linux and macOS it is started in its own process group, as a worker starts a job, so what it started (`curl`, subshells) is ended with it (§11.6). What it was sending is not retired, so the next sender sends it again: at least once, never lost.
- Like every worker, it keeps running if the supervisor stops, and is never started while the supervisor is down.

**Fan-out.** The sender copies each incoming file into `spool/backends/<name>/` for every enabled backend that should receive it (respecting each job's `backends` key). An interrupted fan-out must never silently lose a destination, so it follows a write-ahead protocol:

1. **Claim:** rename `incoming/<f>` to `fanout/<f>` (atomic). A run's file is left in `incoming/` while that run still has its token (`state/locks/<job id>.<run id>.token`): its worker has not finished, or it died and the supervisor has not yet concluded the run (§11.3). A token marked concluded (Windows, §4.3 and §11.4) is no run's any more, and keeps no file waiting. It is left there too while the job's state still says `running` under that run id: a worker that could not write its final state lets go of its token all the same, and the supervisor has still to conclude the run from this file.
2. **Fix the targets:** write `fanout/<f>.targets`, the list of destination backends, atomically. A resumed fan-out uses this list, never the current configuration, so a reload in between cannot change where events go.
3. **Place, per target:** copy to a temporary name in `backends/<name>/`, rename it into place, then create the empty marker `fanout/<f>.<name>.done`.
4. **Retire:** once every target has its marker, delete `fanout/<f>`, then the targets file and markers.

On every sender start, unfinished fan-outs in `fanout/` are resumed before new incoming files are taken: targets with a marker are skipped, the rest are placed. A target whose backend has since been removed or disabled is dropped and counted in `vigil.spool.dropped` with `reason=backend_removed`, never silently. A crash between placing a copy and writing its marker places it again: a possible duplicate, consistent with at-least-once delivery, never a loss. A crash mid-copy leaves only a temporary file, which is never sent; it is left behind. A copy that fails, on a full disk for one, removes its temporary file and leaves the fan-out unretired; the sender carries on with the other targets and files, and the next sender places it again. Copies, not links, are used: event files are small, and copies keep size accounting exact on every filesystem.

**Delivery.** For each backend in turn, the sender:

1. Takes the oldest queued files, up to 500 per run (an HTTP backend: up to 160 KB of events per request, and up to 10 requests per run, §15.3).
2. Sends them as **one request** for the whole batch, with the backend's timeout.
3. On success, deletes those files.
4. On failure, leaves them, records the failure (`vigil.backend.failures`), and backs off for that backend only: 5 seconds after the first failure, doubling, capped at 5 minutes, kept in `state/backends/<name>.state` so it survives restarts. It then moves on to the next backend.

So a dead Datadog delays only Datadog's queue; Splunk and the local file still receive everything on time.

**Limits and guarantees.**

- **Delay:** normally at most 30 seconds or three ticks, whichever is less, plus a tick (§4.5): about 40 seconds at a 10-second tick, and at most one tick at the default 60 seconds. Every event carries the time it was taken, so the delay moves only when it arrives. (An event of Vigil's own in a file named by a later second than its own carries that second, above: a second later, as a rule.)
- **At-least-once delivery:** a crash between "sent" and "deleted" can resend a batch. Gauges are unaffected; a count may occasionally be duplicated.
- **Age limit:** queued files older than `[spool] max_age` (a duration, default `6h`; `0s` is no limit) are dropped before delivery and counted in `vigil.spool.dropped` with `reason=too_old`, tagged by backend. The age is the epoch the file's name starts with. Most backends refuse samples that old anyway (Prometheus beyond its out-of-order window, Datadog beyond an hour), so after a long outage the sender does not spend hours on them before current metrics.
- **Size cap:** while the backends' queues together are over `max_mb`, their oldest (or newest, per `when_full`) files are dropped, whichever queue they are in, and counted in `vigil.spool.dropped`, tagged by backend.
- **Removed or disabled backends:** their queues are discarded on the next sender run and counted as dropped.
- **Old timestamps:** backends limit how old an accepted timestamp may be. Events older than a backend accepts are rejected; they are then dropped and counted, never retried forever.
- **Supervisor down:** workers keep writing to `spool/incoming/`, and delivery resumes when the supervisor returns. The missing `vigil.supervisor.up` heartbeat is how the backend learns of the outage.
- **Throughput:** one sender delivers to every backend in turn, so a backend that is slow to accept, but does not fail, delays the others by the time it takes, within the sender's 5-minute limit. The `file` backend merges about a thousand series a second (1000 events in about a second on Linux and Windows, two and a half on macOS's bash 3.2, measured on 2011-era hardware). An HTTP backend is bounded by its `timeout` per request, at most 10 requests a run. A job printing the most metric lines a run allows (§14.3) every few seconds can outrun that; ordinary jobs print a few a run.

A failing or unreachable backend therefore never blocks a job, the scheduler or another backend (VIGIL-009), and its events survive the outage within the spool's age limit and size cap. One that accepts slowly delays the others only as the throughput above allows.

---

## 5. Supported Platforms and Prerequisites

### 5.1 Prerequisites

Vigil is honest about what it needs:

| OS | Required |
| --- | --- |
| Windows client and server | Windows PowerShell 5.1 (inbox on Windows 10 / Server 2016 and later). NSSM (vendored, §18.2) for system-mode service installation. |
| Linux | bash, curl, systemd. |
| macOS | bash (the shipped 3.2 is sufficient), curl (shipped), launchd (shipped). |

PowerShell 7 is supported on Windows but never required.

Windows support floor: Server 2016, the first Windows Server with PowerShell 5.1 built in. "Intended" is what Vigil is written for; "Tested" is what a run has shown, as recorded in [`windows-compatibility.md`](tests/integration/backends/reports/windows-compatibility.md). A version not tested is expected to work, not known to:

| Windows | Intended | Tested |
| --- | --- | --- |
| Windows 11 | Supported. PowerShell 5.1 built in. | Yes: every suite, real backends, the service. |
| Server 2025 | Supported. PowerShell 5.1 built in. | GitHub's `windows-latest` runner: the suites in CI. And on a physical machine, as Server 2022 below, with the console run too. |
| Server 2016 | Supported. PowerShell 5.1 built in. The floor. | Yes, with caveats, on a physical machine and a VM: install and service from the README's command, and conformance, pass. Run as an ordinary account over SSH, the integration suites that need nothing installed pass, except where Windows refuses DPAPI or the service manager to an SSH logon (backlog 48); the suites that need Python or Git Bash were not run. |
| Server 2019 | Supported. PowerShell 5.1 built in. | Yes, with caveats, on a physical machine: as Server 2016 above. Every integration suite run over SSH passes except where Windows refuses DPAPI or the service manager to an SSH logon. Slow until .NET's compile queue ran after the install. |
| Server 2022 | Supported. PowerShell 5.1 built in. | Yes, with caveats, on a physical machine: as Server 2019; and at the console, where Windows allows DPAPI and the service manager, Secrets, Precheck and Base-Pack pass too. |
| Windows 10 | Supported. PowerShell 5.1 built in. | Not tested. |
| Server 2012 / 2012 R2 | Not supported: below the floor. PowerShell 4.0 built in, and past every support date. | Not applicable. |
| Server 2008 R2 / Windows 7 | Not supported: below the floor. PowerShell 2.0 built in; out of vendor support. Tried on 2026-11-12 and given up (backlog 49). | Not applicable. |
| XP / Server 2003 | Not supported: PowerShell 2.0 at most and no TLS 1.2, so HTTPS backends are unreachable. | Not applicable. |

Some backends carry an extra prerequisite, documented with the backend (for example openssl for Google Cloud when not running on GCP, §15.4).

Remote sources (§6.9) likewise need a tool only when one of that type is configured: the git command-line client for `git` sources, and the OpenSSH `sftp` client for `sftp` sources (built into Windows 10 1809 and Windows Server 2019 and later, and installable on older Windows). `https` and `local` sources need nothing extra. A host with only local configuration needs none of them.

Jobs may need their own tools (sqlcmd, psql, java, Cygwin). Those are the job's prerequisites, not Vigil's, and are checked by pre-flight validation (§16.4).

### 5.2 Language Constraints

- **PowerShell:** code must run unmodified on Windows PowerShell 5.1. Known 5.1 pitfalls (BOM on `Set-Content -Encoding UTF8`, function output pollution, `$PSScriptRoot` empty under `Start-Process`, `GetTempFileName()` exhaustion, case-insensitive variable collisions) are documented in the contributor guide and must not be reintroduced.
- **bash:** code must run on bash 3.2. No associative arrays, `mapfile`, `${var,,}`, `declare -n` or `wait -n`. Use only tools present on a default install of every supported distribution and macOS; where GNU and BSD tools differ (`date`, `sed -i`, `stat`), use the portable subset.
- **Files:** all files Vigil writes are ASCII or UTF-8 without BOM, with LF line endings on Linux/macOS.

### 5.3 Portability

Platform-specific operations live behind explicit internal interfaces:

- Process creation and detachment.
- Process identity lookup (name, start time).
- Process-tree termination.
- Single-instance locking.
- Service installation.
- Atomic file replacement.

The same configuration semantics produce the same behaviour on every platform wherever the OS permits. Differences are documented in §24.

---

## 6. Configuration

### 6.1 Format

Vigil uses its own small INI dialect, parsed identically in PowerShell 5.1 and bash 3.2. The file extension is `.config`.

Rules:

- One `key = value` per line. Whitespace around `=` is trimmed.
- `[section]` and `[section.name]` headers.
- A line starting with `#` or `;` is a comment. There are no inline comments; `#` inside a value is literal.
- No quoting, no escaping, no variable expansion. Values are literal. The only substitution is the `{file}` token in runner arguments (§6.4).
- Repeating a key appends to a list (used for `arg`, `env`, `tag` and `require_env`).
- Lists inside one value are comma-separated.
- Durations: `30s`, `5m`, `2h`, `7d`. There are no months; `m` is always minutes. Numbers are decimal whatever their digits: `08m` is eight minutes on every platform, never an octal number.
- Times: `HH:MM`, 24-hour, local wall-clock.
- Days: `mon` … `sun`, case-insensitive.
- Relative paths resolve against the install root — the folder that contains `config/` (§12.1). So `file = scripts/disk.sh` points at `<root>/scripts/disk.sh`.
- Keys may begin with `.` (used by `[runners]`).
- ASCII only.

XML and JSON were rejected because neither can be parsed reliably in bash without non-native tools.

A config file is not tied to an OS. Backends, tags and schedules are portable; runners and paths are usually OS-specific, so in practice each OS has its own file.

### 6.2 Sections

| Section | Purpose |
| --- | --- |
| `[vigil]` | Instance name, state directory, where the configuration comes from (§6.8), and the Vigil release to run (§18.11). |
| `[scheduler]` | Tick interval and late-start window. |
| `[log]` | Log directory, stdout mirroring, retention, file size cap. |
| `[tags]` | Tags attached to every metric. |
| `[spool]` | Spool directory, age limit, size cap, overflow policy. |
| `[backend.<name>]` | One metrics destination (§15). |
| `[secret_store.<name>]` | An external secret store, for `store:` references (§6.5.3). |
| `[log_forward]` | Optional forwarding of Vigil's logs (§13.4). |
| `[log_destination.<name>]` | One log destination (§13.4.1). |
| `[runner.<name>]` | A reusable command prefix (§6.4). |
| `[runners]` | File extension → runner map (§6.4). |
| `[source.<name>]` | A place the configuration or scripts are fetched from (§6.9). |
| `[defaults]` | Default values for overridable job keys (§6.6). |
| `[job.<id>]` | One scheduled job (§6.3). |

### 6.3 Job Definition

| Key | Required | Description |
| --- | --- | --- |
| `file` | Yes | Script or executable to run. |
| `source` | No | `[source.*]` the script is fetched from; `file` is then a path inside that source (§6.9). Default: none, `file` is local. |
| `sha256` | No | Expected SHA-256 digest of the script, 64 hex digits. Required for `https` and `sftp` sources (§6.9). |
| `runner` | No | `[runner.*]` that runs `file`. Overrides the extension map. |
| `arg` | No | Extra argument after `file`. Repeat per argument. |
| `metric_name` | No | Base metric name. Default: the job id. |
| `run_every` | One of | Fixed interval. |
| `run_at` | One of | One or more local times of day. |
| `cron` | One of | A standard five-field cron expression, in local time (§7.10). |
| `run_on_days` | No | Restricts `run_every` or `run_at` to weekdays. |
| `max_runtime` | No | Runtime limit. Absent means unlimited. |
| `grace` | No | Time between polite stop and forced kill. |
| `overlap` | No | `skip` (default) or `queue_one`. |
| `exit_codes` | No | `standard` (default), `nagios` or a success list such as `0-7`. |
| `enabled` | No | `false` keeps the job defined but unscheduled. Default `true`. |
| `on_uncertain` | No | `wait` (default), `replace` or `manual`: what to do when a previous run's liveness cannot be established (§11.4). |
| `backends` | No | Comma-separated backend names. Default: all enabled backends. |
| `tag` | No | Extra metric tag, `key=value`. Repeat per tag. Merged with `[tags]` (§14.6). |
| `env` | No | Environment variable for the job, `NAME=value`, literal. Repeat per variable. Merged with the runner's `env`. Never a secret. |
| `secret` | No | A secret for the job's environment, `NAME=<reference>` with an `env:`, `secret:` or `store:` reference, resolved when the run starts (§6.5.4). Repeat per variable. Merged with the runner's `secret`. |
| `require_env` | No | Comma-separated variables that must exist before the job may start. Combined with the runner's `require_env`. |
| `late_start_window` | No | Overrides `[scheduler] late_start_window` for this job (§7.7). |
| `log_retain_days` | No | Overrides `[log] retain_days` for this job's log (§13.1). |
| `forward_output` | No | `false` keeps this job's stdout and stderr out of log forwarding (§13.4). Default `true`. |
| `working_dir` | No | Working directory of the job process. Default: the install root. |

Where each key may also be set, and which value wins, is defined in §6.6.

The job id (`[job.<id>]`) names the state file, the log folder and the `job` tag. Ids are restricted to `[a-z0-9_]`. Ids starting with `vigil_` are reserved for Vigil's own workers (such as `vigil_sender`).

The smallest valid job:

```ini
[job.disk_usage]
file      = checks/disk_usage.sh
run_every = 5m
```

A disabled job remains visible as `DISABLED` in `jobs.log` and is still validated, so a mistake in it is caught before it is re-enabled.

### 6.4 Runners

A runner is a reusable command prefix. Vigil builds the job's command line as:

```text
runner.command  runner.arg...  job.file  job.arg...
```

If any runner `arg` contains the token `{file}`, the file path is substituted there and not appended. This supports clients that take the script inside another argument (`sqlplus @{file}`, `mysql --execute=source {file}`).

Runner keys: `command`, `arg` (repeatable), `env` (repeatable `NAME=value`, literal, never secrets), `require_env` (variables that must exist before any job using the runner may start).

Runner resolution, first match wins:

1. The job's `runner` key.
2. The file extension looked up in `[runners]`.
3. No runner: the file is executed directly (native executables, `.bat`/`.cmd` on Windows, scripts with a `#!` line and the executable bit on Linux/macOS).

A file that matches nothing and cannot run directly is rejected by pre-flight (§16.4), never discovered at first run.

**Paths.** `file`, `working_dir` and a runner `command` that contains a directory separator resolve against the install root when relative; a bare command name (`java`, `sqlplus`) is found on `PATH` when the job starts. On Windows, `/` in these paths becomes `\`, and drive (`C:\`), UNC (`\\server\`) and rooted (`\dir`) paths are absolute. Runner and job `arg` values are passed literally and never resolved. `arg` may be empty: some tools take an empty argument.

**Arguments are an argument vector, never a shell command line.** No quoting is needed in the config, and no shell expansion occurs:

- **Linux/macOS:** the vector is passed to the program as is.
- **Windows** has no argument vector: every program receives one command-line string and splits it itself. Vigil builds that string by the Microsoft C runtime's rules, which most programs use, quoting every argument, and starts the job with `ProcessStartInfo` (never `& $cmd @args`, which in Windows PowerShell 5.1 drops empty arguments and does not escape embedded quotes). Quoting every argument also stops Cygwin programs from expanding `*` and `?`, which they do to unquoted arguments when started from a Windows process. Programs that split their command line by other rules may see different arguments; this is documented (§24).
- **Batch files are the exception.** When the program is a `.bat` or `.cmd` file, `cmd.exe` parses the command line and interprets some characters even inside quotes. Arguments are then quoted only when they contain a space or tab or are empty, and an argument or batch file path containing `"`, `%`, `!`, `&`, `|`, `<`, `>` or `^` makes the job invalid (`E_BATCH_ARG`, `E_BATCH_PATH`). Such values are rejected, never escaped: no escaping for `cmd.exe` is reliable. Wrap the work in a PowerShell script or executable instead.

The encoding is verified on every change: `tests/Test-CommandLineRoundTrip.ps1` parses each generated command line back with Windows' `CommandLineToArgvW` and requires the original vector exactly.

### 6.5 Secrets

Secrets are never written in configuration. Every credential is a **reference** that names where its value comes from:

| Reference | The value lives in | A changed value takes effect | Typical use |
| --- | --- | --- | --- |
| `env:NAME` | Vigil's environment | Windows: at the next run. Linux/macOS: when Vigil is next started. | The simplest setup; values set by the service definition |
| `secret:NAME` | Vigil's own secret store on the host (§6.5.2) | At the next run | Rotating secrets without a restart on any platform |
| `store:STORE/NAME` | An external secret store (§6.5.3) | At the next run | Secrets kept off the machine, even when everything else is local |

```ini
[backend.datadog]
api_key = env:DATADOG_API_KEY

[backend.splunk]
token = secret:SPLUNK_HEC_TOKEN

[backend.datadog_eu]
api_key = store:ops_kv/datadog-eu-api-key

[secret_store.ops_kv]
type  = azure_keyvault
vault = https://ops-kv.vault.azure.net/
auth  = managed_identity
```

The source is always explicit: Vigil never searches several sources for a name, so a reviewer can tell where every secret comes from, and one source can never silently shadow another.

Credential keys (`api_key`, `token`, `username`, `password`, `*_secret`, `*_key`, `header_value`, …) reject any value that is not one of the three references. A pasted raw secret fails validation; the rejected value is never echoed in errors or logs.

#### 6.5.1 Environment: `env:`

`env:NAME` is read from Vigil's environment when it is needed: when a worker starts its run, or when the sender starts a delivery.

- **Windows:** the user scope, then the machine scope, are read from the registry at that moment, as a new logon would see them (an empty value counts as unset), falling back to the inherited environment. A variable changed with System Properties, `setx` or `[Environment]::SetEnvironmentVariable` is used by the next run, without a restart. `require_env` reads the registry the same way, and a variable found there is passed to the job.
- **Linux and macOS:** the environment the service was started with: the systemd unit's `Environment=` and `EnvironmentFile=`, or the launchd plist's `EnvironmentVariables`. These systems keep no live store a running process could read again, so **a changed value takes effect only when Vigil is next started.** Restarting Vigil never stops running jobs (§10.4), but the new value reaches only runs started after it. Use `secret:` or `store:` for anything that will be rotated.

#### 6.5.2 Vigil's secret store: `secret:`

A store on the host, managed with the `vigil secret` command and read afresh by every worker and sender when it starts, so a changed value is used by the very next run on every platform.

| Command | Purpose |
| --- | --- |
| `vigil secret set <NAME>` | Prompts for the value without echoing it, so it never reaches shell history. With `--stdin`, reads it from standard input instead, for scripts and deployment tools (Ansible, Puppet, Jamf, Intune). An empty value is refused (exit 1) and what was stored is kept: it is a pipe that failed, not a secret. |
| `vigil secret list` | The names and when each was last changed. Never the values. |
| `vigil secret delete <NAME>` | Removes one. |

- **Names:** `[A-Za-z_][A-Za-z0-9_]*`, like environment variables.
- **Linux and macOS:** one file per secret, `config/secrets/<NAME>`. The folder is `0700` and each file `0600`, owned by the service account. Vigil refuses to read a secret, and says why without the value, when the folder or file is accessible to anyone else or owned by another account, except as root: root can read any file, and with `--update-by` (§18.7) root reads the release secret the service account set. `vigil secret set` as root refuses a configuration owned by another account, naming it, rather than leave a file the service cannot read.
- **Windows:** one file per secret, `config\secrets\<NAME>`, holding the value encrypted with DPAPI (no extra software). On a user install, for the account that set it (`ConvertFrom-SecureString`), in a folder whose ACL is owner-only, with inheritance removed. On a system install (its root closed to SYSTEM and Administrators, §17), whose service runs as LocalSystem, which nobody signs in as: set from an elevated prompt, encrypted for the machine (`ProtectedData`, `LocalMachine`; the file starts `machine:`), in a folder whose ACL gives SYSTEM and Administrators full control and nobody else anything, with inheritance removed. Any process on the machine could decrypt it, so the folder's ACL protects it, as a `0600` file's mode does on Linux. Only those who can open the folder on that machine can decrypt it; a secret it cannot decrypt is refused with a reason saying so. Windows refuses DPAPI to a logon without a password (an SSH session with a key, a scheduled task without a stored password), even as the right account: there `vigil secret set` fails, and a secret cannot be read, with the reason `Windows refuses its data protection to this logon, which has no password (an SSH key, or a task without a stored password): set and check secrets from a console or remote desktop session as this account, or use env: or store:`. A service, which runs as LocalSystem or an account with its password, is not affected.
- `vigil secret set` writes a temporary file and renames it over the old one, so a run reads either the old value or the new one, never part of one. A single trailing newline is not part of the value.
- Run `vigil secret` as the service account (`sudo -u vigil` on Linux, `sudo` on macOS, where it is root), so the files belong to the account that reads them; on Windows, from an elevated prompt for a system install, as yourself for a user install.
- **Filesystems without Unix permissions:** Git Bash and Cygwin on Windows cannot enforce them, so the check is skipped there; they are for development only, and Windows runs the PowerShell implementation. Under WSL, a Linux filesystem (ext4) enforces them, but Windows drives under `/mnt/c` show every file as accessible to all by default, so Vigil refuses secrets kept there: install Vigil inside the Linux filesystem.

#### 6.5.3 External secret stores: `store:`

`store:STORE/NAME` names a `[secret_store.<STORE>]` section and a secret in it. Everything after the first `/` is the secret's name or path in that store, passed as written.

| Type | Keys | Authentication |
| --- | --- | --- |
| `helper` | `command`, `arg` (repeatable) | Whatever the command does. Vigil runs `command arg… get <NAME>` directly, never through a shell, and reads the value from its stdout; exit 0 means success. The usual adapter for a store Vigil does not support natively (CyberArk, 1Password CLI, an internal tool). |
| `azure_keyvault` | `vault` (the vault URL), `authority` (default `https://login.microsoftonline.com`; another cloud's, such as `https://login.microsoftonline.us`), `ca_file` | `auth = managed_identity` (no secret on the host; `client_id` picks a user-assigned identity), or `service_principal` with `tenant_id`, `client_id` and `client_secret` |
| `hashicorp_vault` | `url`, `mount` (default `secret`), `field` (default `value`), `ca_file` | `auth = token` with `token`, or `approle` with `role_id` and `secret_id`. KV version 2. |
| `aws_secrets_manager` | `region`, `field` (one key of a secret stored as JSON; default: the whole `SecretString`), `endpoint` (default `https://secretsmanager.<region>.amazonaws.com`; a VPC or FIPS endpoint, scheme and host only), `ca_file` | `auth = instance_profile` (no secret on the host), or `access_keys` with `access_key_id` (not secret: written as is, or as an `env:` or `secret:` reference) and `secret_access_key` |
| `gcp_secret_manager` | `project`, `endpoint` (default `https://secretmanager.googleapis.com`; a Private Service Connect endpoint), `ca_file` | `auth = metadata` (no secret on the host), or `service_account_key`: a reference to the contents of the account's JSON key file, as Google issues it (`vigil secret set GCP_KEY --stdin < key.json`) |

Every store also takes `timeout` (default `10s`), the limit for each request; the three cloud types also take `client`, the vendor's CLI or Vigil's own HTTPS (below). Every type but `helper` needs `auth`, and the keys its method lists.

- **A store's own credentials** (`client_secret`, `token`, `secret_id`, …) must be `env:` or `secret:` references, never `store:`: one store cannot unlock another, so there is never a chain to untangle.
- **Fetched fresh** when each run or delivery starts, held in memory only for that run, never written to disk. A rotated secret is used by the next run. A sign-in token is fetched with it and never kept.
- **Failure:** a job whose secret cannot be fetched fails before its command starts, with a reason that names the reference and the kind of failure, never a value (`secret store:ops_kv/backup-api-token unavailable: not found (HTTP 404)`). A backend whose credential cannot be fetched fails that delivery and backs off (§4.5).
- **`https` only**, with certificate verification never disabled. Secret store credentials are sent in headers or request bodies, never in URLs.
- `helper`, `hashicorp_vault`, `azure_keyvault`, `aws_secrets_manager` and `gcp_secret_manager` are all implemented.


##### `client`: the vendor's CLI, or Vigil's own HTTPS

`azure_keyvault`, `aws_secrets_manager` and `gcp_secret_manager` take `client`, which says what fetches their secrets. The vendor's CLI is preferred; Vigil's own HTTPS client (below) is the fallback that needs nothing installed.

| `client` | Fetches with | Needs on the host |
| --- | --- | --- |
| `auto` (default) | The vendor's CLI (`az`, `aws`, `gcloud`) when it is on Vigil's `PATH` and can sign in with the store's `auth`, otherwise Vigil's own HTTPS. | Nothing more than `http` does; the CLI only if it is to be used. |
| `cli` | The vendor's CLI, always. | **The vendor's CLI, installed for and on the `PATH` of the account Vigil runs as, and signed in where it needs to be.** Without it, every fetch fails, and `vigil precheck` says so. |
| `http` | Vigil's own HTTPS, always. | Linux and macOS: `curl`, and `openssl` for AWS and GCP. Windows: nothing. |

A CLI is used only where it signs in without keeping a credential on disk:

| Type | `auth` the CLI can use | Run as |
| --- | --- | --- |
| `azure_keyvault` | `managed_identity` | `az keyvault secret show --id {vault}/secrets/{NAME} --output json`. az must be signed in as the service account: run `az login --identity` once as that account (`--username <client_id>` for a user-assigned identity). `ca_file` is given as `REQUESTS_CA_BUNDLE`. |
| `aws_secrets_manager` | `instance_profile`, `access_keys` | `aws secretsmanager get-secret-value --secret-id {NAME} --region {region} --output json`, with `--endpoint-url` and `--ca-bundle` when set. Access keys are given in its environment (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`), never its arguments; with `instance_profile`, the CLI's own credential chain applies. |
| `gcp_secret_manager` | `metadata` | `gcloud secrets versions access {version} --secret={NAME} --project={project} --format=json`, as the account gcloud is configured with (by default the instance's service account). `endpoint` and `ca_file` are given in its environment. |

`client = cli` with `service_principal` (az login would keep the client secret on disk) or `service_account_key` (gcloud reads a key only from a file) is rejected (`E_STORE_CLIENT`); `auto` uses Vigil's own HTTPS for them.

- The CLI runs directly, never through a shell, with no input and within the store's `timeout`; its answer is read exactly as the API's. On Windows, `az` and `gcloud` are `.cmd` files, which cmd.exe runs: an argument with a character cmd.exe would interpret (`" % ^ & | < > !`) is refused.
- **Failure:** `the <cli> CLI failed (exit code <n>)`, `the <cli> CLI was stopped after <n>s`, or `the <cli> CLI is not installed (client = cli)`.
- `vigil precheck` prints which one each store uses, and why: `uses the az CLI (client = auto)`, or `uses Vigil's own HTTPS client (client = auto; gcloud is not installed)`.

##### The built-in stores

The four built-in types speak each service's HTTPS API directly, so nothing but Vigil goes on the host: no vendor command-line tool, SDK or agent.

- **Linux and macOS:** `curl`, which every supported system has, and for `aws_secrets_manager` and `gcp_secret_manager`, `openssl`, for signatures. Everything sensitive (tokens, `secret_id`, `client_secret`, AWS keys, GCP private keys) reaches curl and openssl through pipes (curl's configuration on `curl -K -`, a private key on `/dev/fd/3`), never on a command line or in a file, where other accounts could see it. `curl -q` keeps any `.curlrc` from changing how Vigil connects. **Windows:** .NET's HTTP client and cryptography, built in.
  A GCP `service_account_key` needs Linux or macOS here: under Git Bash and Cygwin, for development only, openssl is a Windows program that cannot read a key from a pipe, and Windows runs the PowerShell implementation anyway.
- The system's proxy settings apply, except to the instance metadata endpoint. Redirects are never followed.
- **`ca_file`:** a PEM certificate authority that the store's certificate must chain to, instead of the system's, for a store behind a private CA. Its certificates are not checked for revocation. On Windows PowerShell 7 it needs 7.3 or later.

| Type | Requests |
| --- | --- |
| `hashicorp_vault` | `GET {url}/v1/{mount}/data/{NAME}` with the token in `X-Vault-Token`; the value is the secret's `field`. With `approle`, first `POST {url}/v1/auth/approle/login`, `role_id` and `secret_id` in the body; the token it returns expires on Vault's own schedule. A path with an empty, `.` or `..` segment is refused without a request. |
| `azure_keyvault` | A token, then `GET {vault}/secrets/{NAME}?api-version=7.4` with it as `Authorization: Bearer`. `NAME` is a Key Vault secret name, optionally `/<version>`. The token is for the vault's cloud (`vault.azure.net` for `ops-kv.vault.azure.net`). `managed_identity`: from the Azure VM instance metadata endpoint, `http://169.254.169.254`, plain HTTP to a link-local address that never leaves the host, never through a proxy, carrying no credential. `service_principal`: `POST {authority}/{tenant_id}/oauth2/v2.0/token`, the client secret in the body. |
| `aws_secrets_manager` | `POST {endpoint}/` with `X-Amz-Target: secretsmanager.GetSecretValue` and `{"SecretId":"<NAME>"}`, signed with AWS Signature Version 4 (HMAC-SHA256 from the host's clock, so it must be within five minutes of the right time). `NAME` is a secret name or ARN. The value is the `SecretString`; a binary secret is not supported. `instance_profile`: IMDSv2 on `http://169.254.169.254`, like Azure's endpoint: a session token (`PUT /latest/api/token`), the instance's role, then its temporary credentials, whose session token is sent as `X-Amz-Security-Token`. |
| `gcp_secret_manager` | A token, then `GET {endpoint}/v1/projects/{project}/secrets/{NAME}/versions/{version}:access` with it as `Authorization: Bearer`. `NAME` is a secret ID, optionally `/<version>` (a number, or `latest`, the default). The value is the payload, decoded from base64, exactly as stored (a trailing newline is kept); a value that is not UTF-8 text, or holds a NUL, is not supported. `metadata`: from the instance metadata server, `http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token` with `Metadata-Flavor: Google`, like Azure's endpoint. `service_account_key`: a JWT for the key's `client_email`, scope `cloud-platform`, signed RS256 with its `private_key` and valid for an hour, exchanged at its `token_uri` (`https` only; default `https://oauth2.googleapis.com/token`). |

Managed identities of App Service, Azure Functions and Azure Arc use other endpoints, not supported yet: use `service_principal`, or `helper` with the Azure CLI.

What a failure reads as, after `secret <reference> unavailable:` (a failure signing in starts with `sign-in failed:`):

| Reason | Meaning |
| --- | --- |
| `not found (HTTP 404)`, `not found (ResourceNotFoundException)` | No such secret, or for Vault, no such path. |
| `permission denied (HTTP 401)`, `(HTTP 403)`, `(<AWS error type>)` | The credential is wrong, expired, or not allowed to read it. For AWS, a wrong secret key reads `permission denied (InvalidSignatureException)`; another AWS error is shown as its type, such as `DecryptionFailure (HTTP 400)`. |
| `HTTP <code> from <host>` | Any other answer, such as a sealed Vault (503). |
| `unexpected answer: <what>` | The answer is not JSON, or lacks the value (`no data.data.password`: no such `field`). |
| `the secret's value: <what>` | AWS, with `field`: the secret is not JSON, or has no such key. |
| `cannot resolve <host>`, `cannot connect to <host>`, `no answer from <host> within <n>s` | The network. |
| `the certificate of <host> is not trusted`, `no secure connection to <host>` | TLS. For a private CA, set `ca_file`. |
| `cannot read ca_file <path>`, `curl is not installed`, `openssl is not installed` | The host. |

#### 6.5.4 Secrets for Jobs

A job (or runner) receives secrets in its environment with the repeatable `secret` key:

```ini
[job.backup]
file   = sql/backup.sql
env    = PGHOST=db01.example.com
secret = PGPASSWORD=secret:PGPASSWORD
secret = API_TOKEN=store:ops_kv/backup-api-token
```

- `secret = NAME=<reference>` resolves the reference when the run starts and sets `NAME` in the job's environment only. It is merged with the runner's `secret` entries like `env` (§6.6); the same `NAME` in a job's `env` and `secret` is a validation error.
- `env` entries stay literal and are never secrets. An `env` value starting with `env:`, `secret:` or `store:` is a validation error: use `secret` instead.
- `require_env` is checked after secrets are added, so it can name a variable a `secret` entry provides.
- Jobs also receive the service environment, as before. Tools with their own credential stores (Windows integrated authentication, pgpass, MySQL option files, Oracle Wallet) need none of this.
- Secrets never go on a job's command line, where other users can see them in the process list. A job receives them in its environment, readable while it runs only by its own account and administrators: that is the nature of environment variables, and the window lasts one run.

#### 6.5.5 Handling

Vigil resolves a secret only at the moment it needs it, and never logs it, persists it outside the stores above, writes it to state or the spool, or passes it on a command line. On Linux/macOS secrets are passed to curl on stdin (`curl -K -`), never as arguments. Secrets go in headers or request bodies, never in URL query strings.

### 6.6 Precedence and Overrides

A setting that describes how a job runs can be set on the job, in `[defaults]`, or left to its built-in default. A setting that describes the host or Vigil itself is global only.

For a single-valued key the first value found wins, in this order:

1. The job (`[job.<id>]`).
2. The key's global source: `[defaults]`, or the section named below.
3. The built-in default.

| Job key | Global source | When both are set |
| --- | --- | --- |
| `runner` | `[runners]` extension map | Job wins |
| `max_runtime`, `grace`, `overlap`, `exit_codes`, `on_uncertain`, `backends`, `enabled`, `working_dir` | `[defaults]` | Job wins |
| `late_start_window` | `[defaults]`, then `[scheduler]` | Job wins |
| `log_retain_days` | `[defaults]`, then `[log] retain_days` | Job wins |
| `tag` | `[tags]` | Merged by key; the job's value wins on a clash |
| `env` | The resolved runner's `env` | Merged by name; the job's value wins on a clash |
| `secret` | The resolved runner's `secret` | Merged by name; the job's value wins on a clash |
| `require_env` | The resolved runner's `require_env` | Combined |

Rules:

- `backends` replaces the global choice; it is not merged. A job that lists backends sends only to those.
- Job-only keys may not appear in `[defaults]`: `file`, `source`, `sha256`, `arg`, `metric_name`, `run_every`, `run_at`, `cron`, `run_on_days`, `runner`, `tag`, `env`, `secret` and `require_env`. A default schedule would silently schedule every job that forgot its own; a default runner, tag or environment belongs in `[runners]`, `[tags]` or a runner. Setting one is a validation error.
- Global-only settings cannot be set on a job: `[vigil]` (instance, state directory), `[scheduler]` `tick`, `[log]` `dir`, `stdout` and `max_file_mb`, `[spool]` and the `[backend.*]` definitions. A job chooses *which* backends receive its metrics, not how they connect.
- In `env`, `secret` and `tag`, a repeated name within the same section is a validation error, and so is a name in both `env` and `secret`; repeating one across layers is an override.
- Relative `working_dir` paths resolve against the install root; the directory must exist (checked by pre-flight).
- Merged `tag` and `env` lists keep the global order: a job value with the same name replaces the global one in place, and the job's other names follow in job order. `require_env` lists the runner's names, then the job's, each once.
- The runner from the extension map is found by the file's extension, compared case-insensitively, after the last `/` or `\`.

Built-in defaults, used when no layer sets a key:

| Key | Built-in |
| --- | --- |
| `metric_name` | the job id |
| `max_runtime` | none (unlimited) |
| `grace` | `30s` |
| `overlap` | `skip` |
| `exit_codes` | `standard` |
| `enabled` | `true` |
| `on_uncertain` | `wait` |
| `backends` | every backend not disabled, in file order |
| `late_start_window` | `15m` |
| `log_retain_days` / `[log] retain_days` | `7` |
| `working_dir` | the install root |
| `runner` | none: the file is executed directly |

`vigil precheck <job>` prints a job's effective settings and where each came from:

```text
job.legacy_export
  file              = jobs\LegacyExport.jar  (job)
  runner            = java8                  (job)
  metric_name       = legacy_export          (built-in)
  run_at            = 02:00                  (job)
  max_runtime       = 2h                     (job)
  grace             = 30s                    (defaults)
  overlap           = skip                   (built-in)
  exit_codes        = standard               (built-in)
  enabled           = true                   (built-in)
  on_uncertain      = wait                   (built-in)
  backends          = file                   (built-in)
  late_start_window = 3h                     (job)
  log_retain_days   = 7                      (log)
  working_dir       = .                      (built-in)
  tag               = team=dba               (tags)
  tag               = database=orders        (job)
  env               = JAVA_TOOL_OPTIONS=-Xmx4g (job)
  secret            = ORACLE_PWD=secret:ORACLE_PWD (job)
  require_env       = ORACLE_HOME            (runner)
```

### 6.7 Example

Annotated example configurations live in `tests/mocks/`, one tier per folder, each for Windows and for Linux/macOS:

| Tier | Folder | Shows |
| --- | --- | --- |
| Simple | `simple/` | Everything local: every runner, schedule, override, exit-code mode and backend, with local scripts only. |
| Mixed | `mixed/` | A local configuration whose jobs fetch some scripts from sources, every source type and form. |
| Advanced | `advanced/` | Pointer files for every source type, and the fetched configurations they name (`advanced/fetched/`). |

They are part of the conformance suite (§22.1), so every example always validates, with identical results on both implementations.

### 6.8 Where the Configuration Comes From

Each Vigil instance has one configuration file, `config/vigil.config`. It is used in one of two ways:

- **Local:** the file is the configuration.
- **Remote:** the file says only where the configuration is, and Vigil fetches it from a source (§6.9):

```ini
[vigil]
config_source = central
config_file   = hosts/db01.config

[source.central]
type        = git
url         = git@git.example.com:ops/vigil-config.git
ref         = main
check_every = 5m
```

| Key | Description |
| --- | --- |
| `config_source` | The `[source.*]` holding the configuration, defined in the same file. |
| `config_file` | The configuration file inside that source: a relative path with `/` separators, without `..` segments. |

`config_source` and `config_file` are set together or not at all. With them, the local file is a *pointer file*:

- It holds only `[vigil]` with `config_source`, `config_file` and optionally `state_dir`, and the one `[source.*]` they name. Anything else is `E_POINTER_ONLY`. A setting therefore always has exactly one place it can come from.
- The fetched file is a complete configuration in the same format, validated the same way (§16.3). It may define its own `[source.*]` sections for scripts.
- The fetched file cannot set `config_source`, `config_file` or `state_dir` (`E_NOT_FROM_SOURCE`): where the configuration comes from, and where Vigil keeps its state, are decided on the host. Configuration is never chained.
- A new version of the fetched file is picked up every `check_every`. It is validated as a whole and becomes active only when it, and every script it names, is present and verified (§16.5). A broken or unreachable configuration never replaces a working one.
- The fetched file can name the Vigil release to run, `[vigil] version`, so a fleet is updated by changing one line (§18.11).
- Vigil never edits it, nor the pointer file: `vigil pack enable` and `disable` refuse on such a host, and a pack's jobs are added at the source, from `vigil pack config` (§18.10).

Jobs are the same in both modes: each job names a script, local or from a source (§6.9). The three common layouts are:

| Layout | Configuration | Scripts |
| --- | --- | --- |
| Everything local | `vigil.config` | Local files. |
| Mixed | `vigil.config` | Some local, some from sources. |
| Everything remote | Fetched from a source; `vigil.config` is a pointer file. | Local files or sources, as the fetched configuration says. |

### 6.9 Sources

A source is a place Vigil fetches the configuration or scripts from. Sources are optional: with none, everything is local.

```ini
# Scripts from a Git repository, at a release tag.
[source.scripts]
type = git
url  = https://git.example.com/ops/monitoring.git
ref  = v2.3.1

# Single scripts from an HTTPS file server.
[source.files]
type         = https
url          = https://files.example.com/vigil/
header_name  = Authorization
header_value = env:VIGIL_FILES_AUTH

[job.disk_usage]
source    = scripts
file      = checks/disk_usage.sh
run_every = 5m

[job.cert_expiry]
source    = files
file      = cert_expiry.ps1
sha256    = 9f2c4e...(64 hex digits)
run_at    = 06:00
```

| Key | Types | Description |
| --- | --- | --- |
| `type` | all | `local`, `git`, `https` or `sftp`. Required. |
| `path` | `local`, `sftp` | The source directory: a local path or a network share for `local` (relative paths resolve against the install root), a remote directory for `sftp`. Required for those types. |
| `url` | `git`, `https` | The repository URL for `git`: `https://`, `ssh://` or `user@host:path`. The base URL for `https`, which must use `https://`. Plain `http://` is accepted only for this host (`localhost`, `127.0.0.1`, `[::1]`), as for a metrics backend (§15.3). Credentials in a URL are rejected. Required for those types. |
| `host`, `port`, `user` | `sftp` | Server, port (default `22`) and login. Authentication uses the service account's SSH key; `user` is not a secret. `host` is required. |
| `ref` | `git` | The tag, commit or branch everything from this source is taken at. Required. Looked up as a tag first, then as a branch, then as a commit (7 to 64 hex digits); only branches and tags are fetched, so a commit must be on one of them. |
| `check_every` | all | How often the source is checked for changes. Default `5m`. |
| `timeout` | all | Limit for one fetch from the source. Default `60s`. |
| `header_name`, `header_value` | `https` | An authentication header. `header_value` is a credential: an `env:`, `secret:` or `store:` reference (§6.5). |

**Scripts.** A job with `source` runs a script from that source; `file` is then a relative path inside it, with `/` separators and without `..` segments. Its `runner`, `arg`, `{file}` substitution and extension mapping work as for a local file, applied to the locally cached copy. A job without `source` runs a local file.

**Versions.** The version is set once, on the source; a job only names the file. Upgrading every job from a source is a one-line change to its `ref`. To run two versions side by side, for example to trial a release candidate on one job, define a second source with the other `ref`.

| Source type | Fixed by |
| --- | --- |
| `git` | A commit or a tag in `ref`. A tag is held to the commit it first named: if the tag is later moved, the fetcher keeps that commit and logs `W_TAG_MOVED` at each check until `ref` is changed. Only a commit can never be moved. A branch follows the branch: changes are picked up every `check_every`, and the script is reported as unpinned (`W_SCRIPT_UNPINNED`) unless the job sets `sha256`. |
| `https`, `sftp` | The job's `sha256`, required: these sources have no versions. |
| `local` | The job's `sha256` if set; otherwise changes in the directory, and in what its symbolic links point to (§16.5), are picked up every `check_every`, and the script is reported as unpinned. |

A job's `sha256` always wins: if the content in its source changes, the new content is rejected and the last verified copy keeps running until the digest is updated (§16.5).

**Single files.** `https` and `sftp` sources deliver the one file named, so a script that needs files beside it should come from a `git` or `local` source. A `git` reference delivers the repository's whole tree at that commit.

---

## 7. Scheduling

### 7.1 Tick Model

The supervisor evaluates every job once per tick (default `60s`). A job becomes due at the first tick at or after its scheduled time. Scheduling resolution is therefore one tick; Vigil is not intended for sub-tick precision.

### 7.2 Interval Scheduling

```ini
run_every = 5m
```

Intervals use scheduled-time semantics: the next run is due one interval after the previous **scheduled** time, not after the previous run finished. A long run does not shift the schedule; overlap is handled by the overlap policy (§9).

Interval slots are aligned to the Unix epoch, plus a shift of the job's own: a job with `run_every = 5m` is scheduled at every UTC time that is its shift past a whole multiple of five minutes since 1970-01-01T00:00:00Z. This makes the schedule independent of when the job was added or the supervisor started, the same on every host, and unaffected by daylight saving, since intervals measure elapsed time. In a time zone whose offset is not a whole number of hours, `run_every = 1h` therefore runs about half past the local hour; use `run_at` for times tied to the local clock.

**The shift** spreads jobs that share an interval, so that they do not all start at the same second: on Windows each run starts PowerShell processes, and ten of them at once kept a 4-core server at 100% for ten seconds a minute. It is the job id's 32-bit FNV-1a hash (offset basis 2166136261, prime 16777619, over the id's bytes), modulo the smaller of the interval and 5 minutes, in whole seconds. A job with `run_every = 1m` therefore runs somewhere in each minute, always at the same second, and one with `run_every = 1h` or `1d` within the first 5 minutes of its hour or day. The same id gets the same shift on every host, and `jobs.log`, which `vigil status` shows, has the times it gives (under `WAITING`, §13.2). Changing a job's interval can change its shift; renaming a job always can. `run_at` and `cron` are not shifted: their times were chosen.

### 7.3 Time-of-Day Scheduling

```ini
run_at = 01:00
run_at = 03:00, 09:00, 15:00, 21:00
```

`run_at` accepts a list, so several fixed times need no interval arithmetic.

### 7.4 Day Selection

```ini
run_at      = 18:00
run_on_days = mon, wed, fri, sun
```

### 7.5 Valid Combinations

| Combination | Valid |
| --- | --- |
| `run_every` | Yes |
| `run_at` | Yes |
| `run_every` + `run_on_days` | Yes |
| `run_at` + `run_on_days` | Yes |
| `run_every` + `run_at` | No — list the times in `run_at` |
| `cron` | Yes |
| `cron` + `run_every`, `run_at` or `run_on_days` | No — one schedule per job; cron takes its days in its fifth field |
| `run_on_days` alone | No — nothing says when to run |
| none of `run_every`, `run_at` and `cron` | No |

### 7.6 New Jobs

A job seen for the first time runs at its next scheduled time, never immediately. A job added at 14:00 with `run_at = 20:00` first runs at 20:00.

### 7.7 Missed Runs

The default and only v1 missed-run policy is skip. If the supervisor was down when a run was due:

- If it returns within `late_start_window` (default `15m`, overridable per job; §6.6) of the scheduled time, the run fires.
- Otherwise the run is recorded as missed and the job waits for its next scheduled time.

A restart never triggers a backlog of historical runs (VIGIL-008).

A worker that crashed is not respawned immediately; the job runs again at its next scheduled time. Immediate respawn would turn a crash loop into a tight restart loop.

### 7.8 Clock Behaviour

- Calendar scheduling uses local wall-clock time.
- Elapsed durations are measured from wall-clock timestamps (epoch seconds), in both engines; a clock change moves them (§24).
- A backwards clock change never re-runs a run that already completed for the same scheduled time.
- A forwards jump is treated as missed runs, subject to §7.7.
- Daylight-saving: a `run_at` time that does not exist on the transition day fires at the first tick after it; a time that occurs twice fires once.

### 7.9 Schedule Decisions

Each tick, the supervisor reaches exactly one decision per job. The decision is a pure function of the inputs below, so it is tested as a table (§22.1) without waiting for real time to pass.

**Slots.** A scheduled time is a *slot*. `run_every` slots are UTC instants (§7.2). `run_at` and `cron` slots are local wall-clock times: the local date and time with no offset, so a time that occurs twice is the same slot both times. `run_on_days` keeps only slots whose local date falls on a listed day; for `run_every` the day is taken at the current UTC offset.

**Cursor.** The last slot the job has dealt with — run, skipped, queued or missed — in the same form as its slots. A slot is due when it is at or before now and after the cursor; when several are due, only the latest counts and the earlier ones are passed over (VIGIL-008). The cursor is supervisor-owned, kept in `state/schedule/<job id>.cursor` and written atomically (§12.3) whenever it moves. It is moved before anything else is done for the slot: a cursor that cannot be written leaves the slot not dealt with, so nothing is started, counted or logged for it, and the next tick decides it again (§21). A job with no cursor is new; a disabled job's cursor is deleted, so re-enabling it makes it new again, and a change between `run_every` and `run_at` does the same.

**Inputs.**

| Input | Meaning |
| --- | --- |
| now | Current UTC time and UTC offset. |
| previous tick | UTC time and offset of the supervisor's previous tick, or none after a start. |
| cursor | As above, or none. |
| active | `none`, `running` (a run of the job is active) or `queued` (active, and one run held by `queue_one`). |
| settings | The job's effective `run_every` or `run_at`, `run_on_days`, `late_start_window`, `overlap` and `enabled` (§6.6), and `[scheduler] tick`. |

**On time.** A due slot is on time when the supervisor was ticking normally — a previous tick exists, at most two ticks ago, not in the future — and the slot came after that tick; this is the first tick at or after the slot (§7.1). Otherwise the supervisor was down or the clock jumped, and the slot is on time only when it is at most `late_start_window` old, measured in elapsed time. A local slot's age uses the current UTC offset. So a `run_at` time skipped by a daylight-saving change fires at the next tick, while a forwards clock jump or a resume from sleep is subject to the window.

**Decisions.** Evaluated in this order:

| Decision | When | Cursor afterwards |
| --- | --- | --- |
| `disabled` | `enabled = false` | deleted |
| `new` | No cursor (§7.6) | now |
| `wait` | No slot is due | unchanged |
| `missed` | The due slot is not on time | the slot |
| `run` | On time, and no run of the job is active | the slot |
| `queue` | On time, a run is active, `overlap = queue_one` and none is queued | the slot |
| `skip` | On time and a run is active, otherwise | the slot |

Every decision except `disabled` also reports the next slot that can run — the first after both now and the cursor — shown under `WAITING` in `jobs.log` (§13.2). `run` and `queue` hand the slot to admission (§8).

### 7.10 Cron

`cron` is a third way to write a schedule, for what `run_every` and `run_at` cannot say: a day of the month, hours of the day, or a line copied from a crontab. Those two stay the plain way; nothing they can express needs cron.

```ini
# 02:00 on the 1st of every month.
cron = 0 2 1 * *
# Every 15 minutes from 09:00 to 17:45, Monday to Friday.
cron = */15 9-17 * * 1-5
# Midnight: the same as 0 0 * * *.
cron = @daily
```

It is standard five-field cron, read by Vigil's own scheduler: no cron daemon is involved (VIGIL-012).

| Field | Values | Names |
| --- | --- | --- |
| Minute | 0-59 | |
| Hour | 0-23 | |
| Day of the month | 1-31 | |
| Month | 1-12 | `jan` to `dec` |
| Day of the week | 0-7, Sunday being 0 and 7 | `sun` to `sat` |

Each field is `*`, a value, a range `a-b`, a step `*/n` or `a-b/n`, or `a/n` (from `a` to the end of the range, every `n`), or a comma-separated list of these. Names are case-insensitive. The shorthands are `@hourly`, `@daily` (or `@midnight`), `@weekly`, `@monthly` and `@yearly` (or `@annually`).

- **The two day fields combine as cron has it.** When both are restricted, a day matches if either does: `0 9 1 * mon` runs on the 1st of the month and on every Monday. Validation warns when it sees that (`W_CRON_DAYS`). When either starts with `*`, both must match.
- **Local time**, as for `run_at`: slots are local wall-clock times (§7.9), so new jobs, missed runs, the late-start window and daylight saving (§7.6 to §7.8) behave as they do for `run_at`.
- **Rejected** (`E_CRON`): any other number of fields (so no seconds or year field), the extensions of other crons (`L`, `W`, `#`, `?`), `@reboot` and any other `@` word, a value out of range, a step below 1, and a day of the month that none of the chosen months has (`0 0 30 2 *`).
- **A job's only schedule:** not with `run_every`, `run_at` or `run_on_days` (`E_SCHEDULE_BOTH`), and not in `[defaults]`.

---

## 8. Concurrency

Vigil runs every job the configuration names, at its time, however many are due at once. It never delays or skips a run to limit how many run together: how much a server can take is its operator's decision, and the configuration is the limit. A job has at most one run active at a time (§9), so N jobs never need more than N workers. A run whose launch fails (its launch record cannot be written, or its worker cannot be started) is lost, not retried: the failure is logged against that job, the other runs due in the same tick start, and no job already started is ever started again for it.

**Two launchers.** The supervisor is not the only one that starts a run: `vigil run` starts one by hand, and takes no part in the tick. So no launcher trusts what it saw before it wrote. Each writes its own launch record first, then looks in `state/locks` for another launch record or token of the job, launch records first, then tokens: a worker has its token before its launch record goes (§4.3), so a run that is not in the first list is in the second. Of two launchers the second to write always sees the first. One that sees another removes its own record and starts nothing: it gives way, as a second supervisor does (§12.4). A name that was listed counts even if it has gone since. The supervisor says so in its log and counts the slot `skipped`. `vigil run` waits a moment whose length is its own (from 1 to 1.9 seconds, by its process id), looks once more, and launches again only if nothing is there; otherwise it says another run is being started, and exits 4. So two that gave way to each other seldom both stay away: only when their waits are the same length, and they give way to each other a second time, does neither start. Under `on_uncertain = replace` (§11.4) the supervisor passes over the uncertain run's token, which is there on purpose, and counts every other: a run `vigil run` started since the tick looked is one. Before 1.5.18 it passed over every token then. Vigil's own workers are started by the supervisor alone, and are not looked for.

Each run has a worker of its own: a bash process on Linux and macOS, a PowerShell process on Windows. Jobs that share an interval are spread over it by their shift (§7.2), not started at the same second; that is a fixed time of each job's, never a delay. Many jobs due in the same tick still start that many processes together. `vigil precheck` reports the minute of the next 24 hours at which the most jobs start, and how many (§16.4), so it can be seen before it happens. It is information, never a failure.

Runs that `queue_one` holds (§9) survive a supervisor restart, in `state/pending`, because their jobs' cursors have already moved past them (§7.9). The file is saved before the tick's runs start, so it never names a run that is starting: a supervisor that crashes after launching a held run cannot start it a second time, and one that crashes just before loses that run rather than doubling it. Because workers outlive the supervisor, a restarted supervisor accounts for the workers that are still alive (from their state files) before it starts anything.

---

## 9. Overlapping Runs

Each job has an overlap policy:

- **`skip`** (default): if the previous run is still active when the next is due, the new run is skipped and recorded as skipped.
- **`queue_one`**: at most one run is held pending until the active run finishes. A held run whose job's file is missing when the active run finishes is not started, and the supervisor's log says so (`its run is not started: its file is missing`).

A skipped run is never reported as a failure. Queued runs survive a supervisor restart (§8).

---

## 10. Run Outcomes

### 10.1 Lifecycle

```text
waiting --> pending --> running --+--> succeeded
                                  +--> warning      (nagios exit 1)
                                  +--> failed
                                  +--> unknown      (nagios exit 3)
                                  +--> timed_out    (max_runtime)
                                  +--> crashed      (worker vanished)
```

`skipped`, `missed`, `invalid_config` and `file_missing` are recorded events, not run states.

`uncertain` is the supervisor's assessment of a run whose liveness it cannot establish (§11.3). It is reported, never written into the state file of a run that may still be live.

### 10.2 Exit Code Classification

| `exit_codes` | Succeeded | Warning | Failed | Unknown |
| --- | --- | --- | --- | --- |
| `standard` | 0 | — | any other | — |
| `nagios` | 0 | 1 | 2 | 3 and any other |
| list, e.g. `0-7` | listed codes | — | any other | — |

`nagios` lets existing Nagios-compatible plugins run unmodified, including their performance data (§14.4). Explicit lists cover tools with unusual conventions (robocopy exits 1–7 on success).

A job that cannot start (missing runner, missing file, permission denied) is `failed` with a reason.

### 10.3 Runtime Limit

`max_runtime` is optional. A job without it runs until it finishes, however long that takes; its climbing `.running` metric is the signal that something is wrong.

When `max_runtime` is set, the worker records the deadline (`deadline_epoch`) and the supervisor checks it every tick. It counts from the run's start in the worker, once its shell has started and it has written the run's state, not from the launch. On expiry, once the job process is proven to be the run's (§11.5), the supervisor writes a timeout marker, `state/locks/<job id>.<run id>.timeout`, then stops the job's process tree (§11.6). The worker sees the marker when its job ends and records `timed_out` (reason `stopped after max_runtime <duration>`) and `<m>.timeouts` instead of a failure; if the worker has gone too, the supervisor records it. Enforcement is therefore accurate to one tick, and a tick is only as quick as the machine: on Windows a tick starts PowerShell processes (each run's worker, the sender), so where starting PowerShell is slow, ticks run long and `max_runtime` is enforced that much later. On an unpatched Server 2016 VM, starting PowerShell took 1 to 26 seconds and ticks up to a minute (backlog 48); on Windows 11, 0.3 seconds. And the first time a supervisor process ends a process tree it compiles the helper that reads the tree (§11.6), before anything is ended. On fresh GitHub runners the first compile on a machine took 0.6 to 0.9 seconds on Windows PowerShell 5.1 and 3.4 to 5.0 on PowerShell 7, and each one after it about a tenth of a second and three tenths; in one run of the checks an ending came 13 seconds or more after the supervisor's log had announced it (backlog 85). A supervisor compiles the helper once; `vigil supervise --once` is a process each time.

The supervisor kills only processes whose identity matches the state file (§11). It never kills by PID alone.

While the supervisor is down, `max_runtime` is not enforced. It is enforced on the first tick after the supervisor returns. This is a deliberate simplicity trade-off (§24).

### 10.4 Supervisor Shutdown

Stopping the supervisor:

1. Stops scheduling.
2. Leaves running workers alone. They finish and record their own outcome.
3. Exits. The spool is left as it is: the next sender delivers it.

Service managers are configured not to kill the worker process tree on stop (§18).

`vigil uninstall` (§18.8) is the only operation that terminates running workers.

---

## 11. Process Identity and Recovery

**State is evidence, not authority over a process.** A corrupt or missing state file is a metadata failure. It is never, by itself, proof that a run has ended, and never, by itself, a reason to kill or replace anything (VIGIL-018).

Vigil keeps two separate concerns apart:

- **State recovery** — repairing or replacing unreadable run metadata.
- **Run recovery** — deciding whether a run is alive, finished or safe to replace.

Recovering the state never implies the run has been recovered. Deleting a state file terminates nothing.

### 11.1 Evidence

Each run leaves several independent pieces of evidence. Losing one does not lose the others.

| Evidence | Where | What it proves |
| --- | --- | --- |
| **State file** | `state/jobs/<job id>.state` | What the worker last recorded: run id, PIDs, names, start times, boot id, deadline. Useful, but only as trustworthy as the file. |
| **Boot id** | In the state file; compared with the running system's | A run recorded during a previous boot is over — every process in it died with the reboot — unless its token is held: a held token is a process alive now, so it wins over the boot id. |
| **Launch record** | `state/locks/<job id>.<run id>.launch`, written by the supervisor before the worker starts | A run was launched. Until it is claimed, the run is *launching*: it may be starting, so the job is held (§11.3). |
| **Run token** | `state/locks/<job id>.<run id>.token`, created by the worker's claim and held open by it | Held open means alive. The OS releases it however the process dies, so a token that exists but is not held proves its worker has gone. On Windows a token with its mark beside it (`.resolved`) is a concluded run's, held by what could not be made to let go of it, and is no evidence of a run (§4.3, §11.4). |
| **Run id on the command line** | The worker's `--run-id` argument | A process whose command line carries this run id is this run's worker. A reused PID belongs to a process with a different command line, so it can never match. |
| **Run id in the environment** | `VIGIL_RUN_ID`, inherited by the job's processes | Ties the job's processes (sqlcmd, java, …) to the run, even after the worker has died. |
| **Process identity** | PID + process name + start time | Supporting evidence; never sufficient alone (VIGIL-007). |
| **Spool file** | `spool/…-<job id>-<run id>.events`, written before the final state | The run finished, and how — even if its final state was never written. |

Boot id sources: `/proc/sys/kernel/random/boot_id` on Linux, `sysctl kern.boottime` on macOS, the last boot time on Windows. The last two are the boot time in seconds, which both kernels give as now minus the uptime: setting the clock moves it, and on macOS it drifts by milliseconds as the clock is corrected, so it can cross a second without a reboot. That is why a held token is checked first (backlog 54: a live run concluded crashed, and its job started again beside it).

### 11.2 How Evidence Is Read

| Platform | Run token | Run id on command line | Run id in environment | Start time |
| --- | --- | --- | --- | --- |
| Linux | `/proc/<pid>/fd` links to the token: names the exact holder, worker or inherited child | `/proc/<pid>/cmdline` | not relied on | `/proc/<pid>/stat` |
| macOS | `lsof -t <token>` lists every holder, worker or inherited child | `ps -axww -o args=` | not relied on | not recorded (`*_start` empty, §12.2) |
| Windows | An exclusive open fails while the worker or the job holds it: the job inherits the open handle, and so does whatever it starts | Process `CommandLine` | not relied on | `Get-Process` `StartTime` |

The resulting guarantees are deliberately not conflated:

- **Linux and macOS:** the token identifies the worker and every job process that inherited it, so "worker dead, psql still running" is visible without knowing psql's PID. A job process that deliberately closes inherited files (a self-daemonising program) escapes this and is tracked only by its recorded identity. A program that has a token open only to read it (an indexer, a backup) counts as holding it for as long as it does: a run is taken for alive a moment longer, never the reverse.
- **Windows:** a held token proves the run is alive, the worker or a job process that inherited it, but does not name which, and something else (antivirus, backup software) briefly opening the file reads as "held": a conservative error. Which of them is alive is told by the recorded worker pid and the job's recorded identity (§11.3, Orphaned).

**Claim and abandonment are a single race with one winner.** The worker's claim and the supervisor's abandonment act on the same launch record, and the filesystem lets only one succeed:

| Platform | Worker claims | Supervisor abandons | Why only one wins |
| --- | --- | --- | --- |
| Linux/macOS | rename `.launch` → `.token` (after opening it) | rename `.launch` → `.abandoned` | `rename` of a name that no longer exists fails |
| Windows | open `.launch` so that nobody else can read it, create the token, delete `.launch` while still holding it, then let go | open `.launch` so that nobody else can open it, deleted when closed | Opening a file another holds fails; opening one that is gone, or being deleted, fails. The record is never there and nobody's between the two |

A worker that loses exits without running the job. A supervisor that loses treats the run as Alive.

### 11.3 Recovery Decisions

Each tick, for each job, the supervisor gathers the evidence and reaches exactly one of five conclusions. That includes a job removed from the configuration, or made invalid in it, while a run of it was active or held: its run is still accounted for each tick, held to the `max_runtime` it started with, and its outcome recorded, until it ends. It is never started again, and `jobs.log` lists it under `RUNNING` with `(no longer in the configuration, or invalid in it)`.

| Conclusion | Established by | Action |
| --- | --- | --- |
| **Alive** | Run token held, or a process carrying the run id is running | Treat as running. Post `.running`. Never start another run (overlap policy applies). Enforce `max_runtime` only when ownership is proven (§11.5). |
| **Orphaned** | Worker gone, but a job process of the run is still alive | As Alive: no replacement while it runs. Reported as `ORPHANED`. |
| **Finished** | No token held, and the boot id changed; or no token held, no process carrying the run id, and a terminal state or spool file shows the outcome | Record the outcome (reconciled from the spool if the state is unreadable), then schedule normally. |
| **Crashed** | No token held, and the boot id changed or no process carrying the run id, and no outcome anywhere | Record `crashed`, post `.crashes`, schedule at the next scheduled time (§7.7). Never treated as success (VIGIL-006). |
| **Uncertain** | The evidence conflicts or cannot be read (permission denied, a probe failed, identity partly matches) | Do not kill. Do not replace (unless `on_uncertain = replace`, §11.4). Report every tick until resolved. |

Applying the table to damaged or absent state:

| State file | Evidence | Conclusion |
| --- | --- | --- |
| Readable, `running` | Token held / run id process found | Alive |
| Readable, `running` | Worker gone, job process found | Orphaned |
| Readable, `running` | Nothing alive, spool has outcome | Finished (reconciled) |
| Readable, `running` | Nothing alive, no outcome | Crashed |
| Readable, `running` | Previous boot | Finished or Crashed — nothing can be alive |
| **Unreadable** | A token for this job held, or a process carries this job's run id | Alive. The worker's final write repairs the file. |
| **Unreadable** | Nothing held, nothing running | Finished (from spool) or Crashed; the bad file is quarantined. |
| **Missing** | A token for this job held, or a process carries this job's run id | Alive — **not** a new job. |
| **Missing** | Nothing held, nothing running | New job (§7.6). |
| Any | Probes fail or conflict | Uncertain |

**Launching runs.** A launch record is checked before anything else, whatever the state file says — this is what stops a restarted supervisor from mistaking a just-started worker for a job that never ran:

| Launch record | Evidence | Conclusion |
| --- | --- | --- |
| Present, held (worker is claiming) | — | Alive |
| Present, not held, younger than the launch grace (30 seconds) | — | Launching: hold the job, start nothing |
| Present, not held, older than the grace | A process carries the run id | Launching: the worker is slow; keep holding |
| Present, not held, older than the grace | No process carries the run id | Abandon (§11.2). If the supervisor wins, the run never started: record it, post `<m>.abandoned_launches`, and treat the scheduled time under §7.7. If it loses, Alive. |
| Present, from a previous boot | — | Abandon immediately: nothing from that boot can claim it |

An abandoned launch is not a crash and not a failure: the job never ran. `<m>.abandoned_launches` makes a repeated launch problem visible.

A worker that cannot start at all never claims its launch, and nothing carries its run id. The commonest cause is a worker started at the moment an update swaps `app/` (§18.7): for an instant there is no `app/` to run. The job is held for the launch grace, then the launch is abandoned and the job runs at its next slot. The grace only has to cover starting a process, because a started worker carries its run id however slow it is to claim.

When the state file is unreadable or missing, the run id is recovered from the name of the launch record or the token for that job. Spool file names are not used for it: files of earlier runs may still be queued for a slow backend, and the newest of them does not say which run the lost state was for.

**The outcome in a spool file** is the worker's own line, the one written straight after the run's `runs` line (§4.3). What the job printed follows it and is never read as an outcome: a metric of the job's own named `steps.succeeded` or `rows.failures` cannot change how its run is recorded.

**The spool file stays until the run is concluded.** A worker that dies after writing its spool file and before its final state leaves that file as the only record of how the run ended. The sender does not take a run's file while the run's token exists (one marked concluded aside, §4.3), or while the job's state still says `running` under that run id (§4.5), so a sender already running cannot deliver and delete it before the supervisor's next tick has read it; with no backend, the supervisor does not delete it either. A run is concluded when its outcome is in its state file, written by its worker or, once the worker cannot, by the supervisor, which removes the token only after that. The file is delivered then: at most a tick later, or, for a run held as uncertain (§11.4), once it is resolved. A supervisor that cannot write the outcome (a full disk) has not concluded the run: it counts and logs nothing of how the run ended, keeps the token, the timeout marker and the file, holds the job, and concludes the run again at the next tick, from the same evidence (§21).

The process scan for a run id is only done in these cases and for launch records past their grace, not every tick.

**Quarantine.** An unreadable state file is moved to `state/quarantine/<job id>.<epoch>.state` only once the run is concluded Finished or Crashed, never while it might be alive. Quarantined files are kept until removed by hand. Corruption is always recorded: `<m>.state_corrupt` and a `jobs.log` entry.

**Damaged numbers.** A state file is unreadable when it is empty, has no `[state]` header, has another schema, or holds a number that is not one: every number Vigil writes is digits with no leading zero, at most 18 (9 for a pid). None of an unreadable file's numbers is used. Other numbers Vigil reads back are checked the same way, and one that is damaged is never used in arithmetic: a launch record's `launch_epoch` makes the launch past its grace (so the run id is looked for, and the job held while anything carries it); a timeout marker's starts the grace before KILL again (Linux and macOS; Windows reads no number from it); `fetch.next` makes a fetch due; the log forwarder's makes it due; a source's `ok_epoch` is not reported. One damaged file never stops the tick or another job.

**Stale tokens.** A run token that exists but is not held was left behind by a claimed worker that was killed. It is deleted once the run is concluded. An `.abandoned` file is deleted at once; a launch record that is not held is never "stale" — it is handled as a launching run above.

### 11.4 Uncertain Runs

An uncertain run holds its job: no new run starts and nothing is killed. It is shown as `UNCERTAIN` in `jobs.log` with the reason, and `<m>.uncertain = 1` is posted every tick, so a stalled job is loud, never silent.

It resolves:

- **Automatically**, as soon as the evidence becomes conclusive — the token is released, the process exits, or the boot id changes.
- **By an operator**, with `vigil resolve <job>`, which records that the operator confirmed the run is over. It never kills anything.

The `on_uncertain` policy chooses between these:

| Policy | While uncertain | When the evidence becomes conclusive |
| --- | --- | --- |
| `wait` (default) | Hold the job; report every tick. | Conclude the run (§11.3) and resume scheduling. |
| `replace` | Keep scheduling; each run started posts `<m>.possible_duplicates`. For cheap, idempotent checks (ping, disk, HTTP probes). | Conclude the run. |
| `manual` | Hold the job; report every tick. | Conclude the run but keep the job held until `vigil resolve`. For jobs where a run of unknown fate may have left half-done external effects (dumps, loads, transfers) that someone should inspect first. |

No policy ever authorises killing anything; termination always requires proven ownership (§11.5).

**Recovery record.** The supervisor never writes uncertainty into the worker's state file, because the worker may still be alive and writing it. Each held job instead has a supervisor-owned record, `state/recovery/<job id>.recovery`, in the same `key = value` format with a single `[recovery]` section:

```ini
[recovery]
job          = dump_databases
run_id       = 20261029T200000Z-4821
conclusion   = uncertain
reason       = run token held but no process carries the run id
first_seen   = 1793305200
last_checked = 1793308800
policy       = wait
resolved_by  =
resolved_at  =
```

The record survives supervisor restarts, so a held job stays held without re-deriving why. `vigil resolve` writes `resolved_by` (the operator's user name) and `resolved_at` to a file of its own, `state/recovery/<job id>.resolved`, so the supervisor rewriting the record every tick can never lose them; the supervisor reads both. At its next tick the supervisor concludes the run (finished from its spool file, else `crashed` with reason `concluded by vigil resolve (<user>)`), releases the job and deletes both files. On Windows a worker that is still alive holds its token open, so it cannot be deleted then: the supervisor marks it concluded (`locks/<job id>.<run id>.resolved`), never concludes it again, and deletes it and the mark once its holder has let go. A record is also deleted when the run is concluded automatically, except under `manual`, where the conclusion is written into the record and the job stays held until resolved. `vigil resolve` on a job that is not held fails and changes nothing.

Each held job appears under `UNCERTAIN` in `jobs.log` with its reason (for example `past max_runtime, but its job process cannot be proven to be the run's`), or, under `manual` once the evidence has cleared, as `run <id> crashed; held until vigil resolve`. The supervisor log records when a run first becomes uncertain, each run started beside one under `replace`, and each release.

**A run that was replaced.** The run started beside an uncertain one under `replace` takes the job's state file, which holds one run. From then on the uncertain run is *set aside*: it is no longer the job's latest run, and the supervisor accounts for it apart, from its recovery record and its token. It is set aside once the job has a launch record or a token of another run, or a state file that names another. Nothing of it is derived again, the state that said why it was uncertain being a later run's by now: it stays uncertain while its token is held or a process carries its run id, or while either cannot be told. For as long as it does, the job is listed under `UNCERTAIN` with the reason first recorded, `<m>.uncertain = 1` is posted every tick, the job is scheduled like any other, and each run started posts `<m>.possible_duplicates`. A record that could not be written starts nothing beside its run (§21): it is all that tells the two runs apart at the next tick. The job's `on_uncertain` is read at every tick, as for any uncertain run: changed from `replace`, it holds the job for as long as the run that was replaced is uncertain, and `manual` keeps the job held once that run is over, until `vigil resolve`.

The run is over once nothing holds its token and nothing carries its run id. It is concluded then, once, without the state file: as its own final state says, where the file is still its own; as ended by its worker, where its token is gone, since a worker removes its token last (§4.3) and has counted the run in its own events; from its events, which stay for as long as its token does (§11.3); else as `crashed` (`timed_out` where its marker is there), counted like any run the supervisor concludes. Its token and its record are deleted, and the supervisor's log says that it is over, and how. `vigil resolve` concludes it sooner, in the same way; on Windows a token still held is marked, as any resolved run's is. While the later run has not written its state yet, and the file is still the uncertain run's, nothing is concluded: the conclusion and that run's first write would cross in the one file. The next tick finds the later run's state, or, that run never having started, the uncertain run as the job's latest again. A worker that lives on after its run was set aside ends the run as any worker does, except that it leaves the state file to the later run (§12.3).

**One at a time.** `replace` starts one run beside an uncertain one, never a third beside two. While a run that was replaced is still uncertain, a later run that becomes uncertain too holds its job, as `wait` does. Both are listed under `UNCERTAIN`, the later as `run <id> is uncertain too (<reason>); held until run <id>, replaced before it, is over or resolved`, and the supervisor's log says so once for each supervisor process. The record stays the first run's, so `vigil resolve` resolves that one; the second is then replaced in its turn. A job under `replace` therefore never has more than two runs alive, however often its check hangs.

### 11.5 Ownership Before Termination

Vigil terminates a process only for `max_runtime` or `vigil uninstall`, and only when it has proven the process belongs to the run:

- **Worker:** its command line carries the run id, which is made for one launch and never given to another.
- **Job process:** on Linux/macOS it holds the run token; on Windows (where it holds the token too) its PID, name and start time match the state file and, while the worker lives, its parent is the worker.

What was proven is proven again at the moment a process is ended, because a PID can change hands in between. On Windows the process is opened first, which keeps its PID from being given to another while it is open; the start time that was proven is then checked on the open process, and one that is not the same is left alone and reported. A child is believed only once it is open too, and still its parent's. `vigil uninstall` proves its list again after its question is answered, and on Linux and macOS once more before KILL.

If ownership cannot be proven, Vigil does not terminate. The run is treated as uncertain (§11.4), with the reason `past max_runtime, but its job process cannot be proven to be the run's`, under the job's `on_uncertain` policy: held and reported every tick, never killed. A run whose token is no longer held by then is not uncertain: it ended while the tick was looking, and the next tick concludes it from its final state.

Deadlines: `deadline_epoch` is recorded at start and compared with the wall clock at each tick, in both engines, whether or not the supervisor has restarted since. A clock change therefore moves a deadline (§24).

### 11.6 Process-Tree Termination

Used only for `max_runtime` and `vigil uninstall`, after §11.5.

- **Windows:** the ownership-checked job process and every process it started, read from the kernel first and ended from the root down, so a `cmd.exe` parent cannot run its next line between its children's ends. The tree is then read again, and what was started while it was being read is ended too, until a reading finds nothing new: with the root gone, nothing left could be proven to be the run's, and a program left behind would hold the run's token and its output for as long as it lived. Each reading first waits, two seconds at most, for what was just ended to be gone, since a process ended in the middle of starting a program finishes that first. There are eight readings at most; a tree still growing at the eighth is said in the supervisor's log. `taskkill /T /F` only where the kernel cannot be asked. Windows has no equivalent of `TERM` for console programs, so the tree is ended at once and `grace` does not apply. The worker is not killed: it records the outcome itself.
- **Linux/macOS:** the worker starts the job in its own process group (`set -m`); termination signals the group: `TERM`, then `KILL` on the first tick at least `grace` later if it is still running. If the job's own process ends on the `TERM` while others in its group live on, its worker, still holding the token, sends the group `KILL` once `grace` has passed, then records the run: while the group has a member its id cannot be reused, so it is still the run's. Ownership is proven by the job process holding the run token, which it inherits from the worker. The worker is not signalled: it records the outcome itself. The sender is its own job process (§4.5), so no worker is left once it has gone: the supervisor sends its group `KILL` itself after `grace`, to the group only, never to its bare process id, which may have been reused.

Processes that deliberately escape their group or tree may survive. This limit is documented (§24).

Vigil does not guarantee exactly-once execution of a job's external effects. Jobs that need stronger guarantees implement idempotency, transactions or external coordination themselves.

---

## 12. State

### 12.1 Layout

Everything lives under one install root (§18.6 gives the root per platform). A program installed by a package manager keeps `app/`, `vendor/` and the packs it carries in the package's own folder, read-only, and everything else here (§18.6):

```text
<root>/
  app/                    Vigil's own scripts - replaced on upgrade
    vigil, vigil.ps1        the vigil command (Linux/macOS, Windows)
    bin/vigil.cmd           runs vigil.ps1 as "vigil" from cmd.exe and PowerShell (Windows); app\bin, not app\, is on the PATH
    VERSION                 the release, in installed copies
    lib/posix/              the bash implementation (Linux, macOS)
    lib/windows/            the PowerShell implementation (Windows); each file has a twin of the same name in lib/posix
  vendor/nssm/            Windows only
  config/
    vigil.config          the configuration, or a pointer to it (§6.8); never overwritten
    secrets/<NAME>        Vigil's secret store (§6.5.2): owner-only (SYSTEM and Administrators on a Windows system install); encrypted with DPAPI on Windows
  scripts/                the operator's job scripts - never overwritten
  packs/<name>/           scripts of the packs installed here (§18.10); Vigil-owned, replaced whole by an update
  packs/.index            the pack repository's signed index, fetched last, with .index.sig
  cache/                  fetched configuration and scripts (§16.5); Vigil-owned, safe to delete
    <source>/repo.git       git: bare mirror, never checked out
    <source>/<commit>/      git: the tree at one commit, never written to again once complete
    <source>/<sha256>/<file>   https, sftp: one file, by the digest of its content
    <source>/<sha256>/      local: a copy of the directory, by the digest of its contents
    staging/                fetches in progress
  state/
    config.active                 the activation record (§16.5)
    config.previous               the record it replaced, whose cache entries are kept for a rollback
    configs/<sha256>.config       each configuration the records name, by content
    configs/<sha256>.checked      Windows: that the configuration passed validation under this Vigil, with the jobs found invalid, so an unchanged one is not validated again at each check
    config.valid                  a copy of the last valid local configuration, kept active while a newer one is rejected (§16.3), or until the first fetch after a source is added (§16.5)
    config.fetched                empty: a fetched configuration has been in force, so config.valid is from before it and is not gone back to (§16.5)
    config.history                each revision the supervisor activated, with its tags, and when: the last 50, so a forwarded log line carries the revision it was written under (§13.4.2)
    sources/<name>.state          each source's last check: when, what it found, and its last error
    fetch.next                    when the fetcher is next due, and the local file it last read
    supervisor.lock               held open by the live supervisor
    gauges.raised                 the jobs' state gauges the supervisor last posted as raised (§14.2)
    pending                       runs that queue_one holds (§8)
    format                        the data format of state/ and spool/ (§18.7)
    supervisor.version            the version the running supervisor started as (§18.7)
    update.state                  the last update to the configuration's version (§18.11)
    jobs/<job id>.state
    jobs/vigil_sender.state
    jobs/vigil_fetch.state
    jobs/vigil_logs.state
    jobs/vigil_update.state
    backends/<name>.state        a failing backend's backoff (§4.5)
    backends/<name>.totals       an otel backend's running totals (§15.3)
    logs/<encoded file path>.checkpoint   log forwarding progress (§13.4.4)
    logs/forwarder.state          the forwarder's destination, backoff and last run (§13.4.3)
    locks/<job id>.<run id>.launch  written by the supervisor before the worker starts
    locks/<job id>.<run id>.token held open by the live worker after its claim
    locks/<job id>.<run id>.timeout  written by the supervisor before it stops an overrunning run (§10.3)
    locks/<job id>.<run id>.resolved  Windows: beside a token still held once its run is concluded, by its worker (a program the job left running holds it, §4.3) or by vigil resolve (§11.4)
    quarantine/<job id>.<epoch>.state   unreadable state, kept as evidence
    recovery/<job id>.recovery    supervisor-owned record of a held job (§11.4)
    recovery/<job id>.resolved    written by vigil resolve: who confirmed the held run is over, and when
    schedule/<job id>.cursor      the last slot the job dealt with (§7.9): one line, the slot
  spool/
    incoming/<epoch>-<job id>-<run id>.events
    fanout/<file>, <file>.targets, <file>.<backend>.done   fan-out in progress (§4.5)
    backends/<backend name>/<same file names>
  logs/
    supervisor/yyyy-MM-dd.log
    supervisor/jobs.log
    jobs/<job id>/yyyy-MM-dd.log
  metrics/vigil.prom      when the file backend is enabled
```

Relative paths in the config resolve against the root (§6.1). The state, spool and log locations can be overridden in the config.

### 12.2 Format

State files use the same `key = value` format as the configuration, with a single `[state]` section, so the same parser reads both on every platform with no special mode. JSON is not used: writing it from bash is easy, but the bash supervisor must also *read* every state file each tick, and bash has no native JSON parser.

Example of a completed run:

```ini
[state]
schema_version   = 1
job              = dump_databases
run_id           = 20261029T200000Z-4821
instance         = ops-windows
status           = succeeded
reason           =
boot_id          = 6f1c0e2a-9b4d-4a57-8e0f-2c1d3b5a7e90
started_epoch    = 1793304003
deadline_epoch   =
ended_epoch      = 1793304870
started_at       = 2026-10-29T20:00:03Z
ended_at         = 2026-10-29T20:14:30Z
duration_seconds = 867
cpu_seconds      = 14.20
exit_code        = 0
worker_pid       = 4821
worker_name      = powershell.exe
worker_start     = 1793304002
job_pid          = 4830
job_name         = sqlcmd.exe
job_start        = 1793304003
metric_lines     = 0
invalid_lines    = 0
spool_file       = 1793304870-dump_databases-20261029T200000Z-4821.events
```

Field rules:

- **Status** is one of `running`, `succeeded`, `warning`, `failed`, `unknown`, `timed_out` or `crashed`. `reason` holds a one-line explanation for anything other than success (for example `exit code 2`, `runner not found`, `worker vanished`).
- **Times are stored twice.** `*_epoch` fields are Unix seconds in UTC and are what Vigil computes with. `*_at` fields are ISO 8601 UTC, for humans. Both are needed because converting an ISO date back to a number is not portable between GNU and BSD `date`, while printing both is trivial on every platform.
- **Process identity:** `*_pid`, `*_name` and `*_start` (epoch) for the worker and for the job process it started (§11.1). `*_name` is the process's own name (`cmd.exe` for a `.cmd` job), which is what ownership is checked against. On platforms where a start time is unavailable, `*_start` is empty.
- **A running file** has `status = running` and no `ended_*`, `duration_seconds` or `exit_code`.
- **`run_id`** is generated by the supervisor before the worker starts and also appears on the worker's command line, in `VIGIL_RUN_ID`, in the run token's name and in the spool file's name (§11.1).
- **`boot_id`** identifies the system boot the run started in. On Linux it is the kernel boot id; on macOS and Windows it is derived from the boot time.
- **`deadline_epoch`** is `started_epoch + max_runtime`, empty when the job has no `max_runtime`.
- **Run summary:** `metric_lines`, `invalid_lines` and `dropped_lines` count the metric lines and Nagios perfdata items accepted, rejected and dropped over the cap (§14.3); `spool_file` names the spool file holding the run's events, so a missing metric can be traced from state to spool.
- **`cpu_seconds`** is the CPU the run used, user and system, in seconds with two decimals, as the kernel counts it when the run ends: on Linux and macOS the worker and every process it waited for (its job, and what the job waited for); on Windows the worker and its job process, not the job's own children (counting those would take a Job Object). On every platform, a process the job starts and does not wait for is not counted. Every run writes it, Vigil's own included. A run of `vigil run` counts the whole command, since the worker is the command itself. The `run end` line of the job log carries it too (§13.1), and `vigil doctor` adds those up (§16.7).
- **Values are single-line.** Line breaks in a reason or error are replaced by spaces, and values are truncated to 500 characters. Full detail belongs in the job log, not the state file.
- **Unknown keys are ignored**, so a newer Vigil can add fields. A higher `schema_version` than the running Vigil understands is reported as unsupported state (§12.3).
- **Never secrets.** State files never contain credentials or environment values.

### 12.3 Rules

- **Atomic publication.** Every state and recovery-record write goes to a temporary file in the same directory, `<name>.tmp.<pid>`, which is then renamed over the target: `mv -f` on POSIX; on Windows `File.Replace`, or `File.Move` when the target does not exist yet (`File.Replace` requires it). Same directory, so the rename never crosses filesystems. Readers only ever open the exact target name, so a temporary file is never mistaken for state. A write that fails before the rename (a full disk) is not published: the file that was there stays, the worker says so in the job's log, and the supervisor takes the run's outcome from its spool file (§11.3). Events that cannot be written to the spool are said in the job's log too, and the final state is written all the same. The supervisor's own files (cursors, launch records, timeout markers, recovery records, held runs, `jobs.log`, its events) are published the same way, each from text put together first and written in one piece, so one that fails part-way is never published short or empty; what the supervisor does when one fails is in §21.
- **Durability.** On Windows the temporary file is flushed to disk (`FileStream.Flush($true)`) before the rename. bash has no portable per-file flush, so on Linux/macOS a power loss can leave an empty or truncated state file; that is handled as unreadable state (§11.3), never trusted. Atomic replacement prevents partially published state; it does not prevent every corruption, which is why state is evidence, not authority (§11).
- **Leftover temporary files** of a worker or the sender (from a writer that died mid-write) are left where they are: nothing reads or sends them. The supervisor's own temporary files (cursors, launch records, `config.valid`, `jobs.log`, its events) are deleted when it starts, once it holds the supervisor lock.
- **One writer at a time (VIGIL-005).** While a run may be alive, its worker is the only writer of the job's state file. The supervisor writes it only to record a concluded run (`crashed`, `timed_out`, or an outcome reconciled from the spool, §11.3) — and only after it has established that the worker can no longer write: the run token is no longer held **and** no process carries the run id on its command line. A passed deadline, a missing PID or an unreadable state file is never, by itself, that proof. While ownership is uncertain, the supervisor writes only its own recovery record (§11.4). A worker writes its final state only while the file is still its own run's: one that finds a later run's there (its run was replaced under `on_uncertain = replace`, or concluded by `vigil resolve`, and it lived on) leaves the file alone, and says so in the job's log. The later run's deadline is in that file; the earlier run's outcome is in its events and its log. A worker that never managed to write the file writes it all the same: what it finds there is the run before it.
- An unreadable or unsupported state file is reported and handled per §11.3: never silently discarded, and quarantined only once the run is concluded.
- Deleting a state file resets the job to "new" only when no run of it is alive (§11.3). Deleting the state of a live run changes nothing: the run is still found through its token and run id, and its final write recreates the file. Editing a state file is not supported.
- Configuration is the source of truth for scheduling. State records what happened.

### 12.4 Single Supervisor

The supervisor holds `state/supervisor.lock` open for its whole life, the same way a worker holds its run token (§11.2), and records its PID in it, and on Linux and macOS its start time too. At startup it refuses to run if another live supervisor holds the lock. A lock file that exists but is not held is stale and is taken over.

The lock is held by a process that has it open for writing, as a supervisor does. A program that only reads the file is not a supervisor, and does not stop one starting: an indexer, a backup, a virus scanner. (On macOS, Spotlight opens the file for a moment each time it is written; under a folder it indexes, a supervisor that started at that moment used to give way to it.) How a file is open is read from `/proc/<pid>/fdinfo` on Linux and from `lsof -F a` on macOS. On Windows the lock is opened for writing and shared for reading, so a second supervisor cannot open it, and a reader that lets others write, as a scanner or an indexer does, does not stop a supervisor starting. One that does not let others write does, for as long as it has the file open.

---

## 13. Logging

### 13.1 Logs

- **Supervisor log:** `logs/supervisor/yyyy-MM-dd.log`, one line per event: `<UTC time> <level> supervisor <message>`, the level being `INFO`, `WARN` or `ERROR`: configuration loaded or rejected, runs started, slots missed or skipped, launches abandoned, runs reconciled or crashed, start and stop.
- **Job log:** one daily file per job, `logs/jobs/<job id>/yyyy-MM-dd.log`, append-only. Every line is `<UTC time> <run id> <stream> <text>`, so each line names its run and can be read, grepped or forwarded on its own (§13.4):

  ```text
  2026-10-30T15:07:34Z 20261030T150733Z-16052 run start
  2026-10-30T15:07:35Z 20261030T150733Z-16052 out metric rows 5 table=orders
  2026-10-30T15:07:35Z 20261030T150733Z-16052 err to stderr
  2026-10-30T15:07:35Z 20261030T150733Z-16052 run end succeeded in 1s, cpu 0.84s
  ```

  While a run is active, its output so far is in two files of its own beside the job log, `<run id>.out` and `<run id>.err` (on Windows, `<run id>.out.raw` and `<run id>.err.raw` while the job writes them). When the run ends, its worker copies them into the job log and deletes them. A run whose worker did not live to do so (`crashed`) leaves them there: what the job printed before the crash.

  `run` lines are Vigil's own (`start`, then `end <outcome> [(<reason>)] in <n>s, cpu <cpu_seconds>s`, the CPU being the run's `cpu_seconds`, §12.2, and the last thing on the line, so a reason never hides it); `out` and `err` lines are the job's stdout and stderr, one line each, unchanged except that a trailing carriage return is removed.
- **stdout mirroring:** optional, so service managers (NSSM, journald, launchd) capture the supervisor's output.

Retention (`retain_days`) and a per-file size cap (`max_file_mb`) apply to every log file (VIGIL-014). A job may keep its own log for a different number of days with `log_retain_days` (§6.6); the size cap is global. The cap defaults to 50 MB, and is checked when a run starts and at each tick, so a file can pass it by one run's output. A file that reaches the cap is never truncated or renamed: writing continues in a new file with the next sequence number, `yyyy-MM-dd.1.log`, `yyyy-MM-dd.2.log` and so on. Log files are therefore append-only and their names are never reused; retention deletes whole files only. The supervisor applies it when it starts and once a day: a file goes when the date in its name is more than `retain_days` before today. A crashed run's `.out` and `.err` files go the same way, by the date their run id starts with, unless the run still holds its token. The log of a job the configuration no longer names follows `[log] retain_days`.

### 13.2 Status File

`logs/supervisor/jobs.log` is rewritten every tick and is the primary operator view. One that cannot be written leaves the last one in place, and the supervisor's log says so (§21). While an edit is rejected it first says `CONFIGURATION REJECTED - the last valid configuration is active` (§16.3). With sources (§6.9), it then shows `SOURCES`: the active revision and where it came from, or `waiting for the first fetch`, or `waiting for a fetch: the stored configuration is damaged (its content does not match its name)` (or `is missing`, §16.5), and the reason the last fetch failed, if it did. When the configuration names a version that is not installed (§18.11), `VERSION` says which and why. It then groups jobs into sections:

- `FILE MISSING`
- `UNCERTAIN` (with the reason; §11.4)
- `CRASHED` / `ORPHANED`
- `INVALID` (with the validation reason)
- `RUNNING` (PID, elapsed, time to `max_runtime`; `starting` until the worker has written the run's state). A job held after its run ended, until `vigil resolve` (§11.4), is listed under `UNCERTAIN` only, as is one held because its run's outcome could not be written (§21).
- `WAITING` (next scheduled time)
- `DISABLED`
- `LAST RUN` (outcome, end time, duration)

A healthy system shows only `WAITING`, `RUNNING` and `LAST RUN`.

### 13.3 Log Safety

Vigil never writes secret values or environment values to its logs. A job's own output is logged as the job printed it (§13.4.7). A full disk or unwritable log location is reported and never crashes the supervisor.

### 13.4 Log Forwarding

Vigil can forward the logs it writes to an organisation's logging service, so its activity is visible without logging in to each host. It forwards only its own logs; it is not a host log collector. Forwarding is off by default.

**Local logs are authoritative; forwarding is optional and asynchronous.** The supervisor and workers write their local logs exactly as they would without forwarding, and never wait for, or talk to, a log destination. Forwarding never modifies, truncates, renames or deletes a log file, and a destination that is down never affects scheduling, jobs, recovery or metrics delivery.

#### 13.4.1 Configuration

```ini
[log_forward]
destination = ops_logs
include     = supervisor, run, stdout, stderr

[log_destination.ops_logs]
type         = otel
endpoint     = https://collector.example.com:4318/v1/logs
header_name  = Authorization
header_value = env:OTEL_LOGS_AUTH
timeout      = 10s
```

| `[log_forward]` key | Description |
| --- | --- |
| `enabled` | `true` or `false`. Default `true` when the section exists, so turning forwarding off keeps its settings. |
| `destination` | The `[log_destination.*]` to send to. Required. One destination in v1. |
| `include` | Which records to forward: `supervisor` (the supervisor log), `run` (Vigil's own lines in job logs: start, end, outcome), `stdout`, `stderr`. Default `supervisor, run`. |
| `check_every` | How often the forwarder looks for new log lines. Default `30s`. |
| `batch_lines` | Most lines per request. Default `500`. |
| `batch_kb` | Most kilobytes per request. Default `512`. |
| `max_pending_mb` | Most unsent log data the forwarder works through in one run. Default `64`. |

| Job key | Description |
| --- | --- |
| `forward_output` | `false` keeps this job's stdout and stderr local even when `include` names them. Its `run` lines are still forwarded. Default `true`; may also be set in `[defaults]`. The output of a job the configuration no longer names is not forwarded, since its setting is not known. |

- **Job output is opt-in.** stdout and stderr are where secrets and personal data leak, so they are forwarded only when `include` names them, and any job can keep its output local with `forward_output = false`.
- **`[log_destination.*]` is separate from `[backend.*]`.** A metrics endpoint is never assumed to accept logs, even when both point at the same product. A log destination takes `type` (`otel`, `splunk` or `datadog`), `endpoint` (`https://`, or plain `http://` only to this host, as for a metrics backend, §15.3; without credentials), `timeout` (default `10s`) and a credential: for `otel` an optional `header_name` and `header_value`, for `splunk` a required `token`, for `datadog` a required `api_key`, each a reference under the rule of §6.5. `type` and `endpoint` are required. For `splunk` and `datadog`, a bare address gets the standard path: `/services/collector/event`, or `/api/v2/logs` on Datadog's logs intake (for example `https://http-intake.logs.datadoghq.com`).
- Changes take effect at the next tick, like any configuration change (§16.1). Turning forwarding on or off, or changing what it includes, needs no restart. An invalid `[log_forward]` or `[log_destination.*]` is a configuration error like any other (§16.3): the last valid configuration stays active, and local logging is never affected.

#### 13.4.2 What Is Forwarded

| Category | Source | Severity |
| --- | --- | --- |
| `supervisor` | `logs/supervisor/*.log` | The line's own level. |
| `run` | `run` lines of `logs/jobs/<job id>/*.log` | `info`; an `end` line with an outcome other than `succeeded` is `warn` (warning) or `error` (failed, unknown, timed_out, crashed). |
| `stdout` | `out` lines of job logs | Unspecified: Vigil never guesses the severity of a job's output. |
| `stderr` | `err` lines of job logs | Unspecified. |

The internal workers `vigil_sender`, `vigil_fetch` and `vigil_update` write job logs like any job and are forwarded with them. **The forwarder's own log, `logs/jobs/vigil_logs/`, is never forwarded**, so a failing destination cannot produce errors that are themselves forwarded, fail, and produce more. Its failures are reported as metrics instead (§13.4.6).

Every record carries: the time from the line, `host`, `os`, `instance` and the `[tags]` section (§14.6), the component (`supervisor` or `job`), for job lines the job id and run id, the category, the severity when there is one, the message (the line's text, unchanged), the source file name, and the configuration revision (§16.5). The revision and the tags are those in force when the line was written, not when it is sent: the supervisor records each revision it activates, with its tags and the time, in `state/config.history`, and a line goes with the last activated at or before its own time (the first recorded, for an older line; a line with no time keeps the revision of the line before it). A request carries one revision, so a batch ends where the revision changes. Without a history, as just after an upgrade, the active revision is used. Run ids are fine in log records, unlike metric tags: logs are not aggregated into series.

In OTLP, `service.name` (`vigil`), `service.instance.id` (`<host>/<instance>`, so that a backend that indexes it, as Loki does, keeps each instance in a stream of its own), the host, tags and `config.revision` are attributes of the resource, shared by a request's records; `component`, `category`, `job`, `run_id`, `source_file` and, for a cut line, `truncated` are attributes of each record. Severity is `severityNumber` 9, 13 or 17 with `severityText` `INFO`, `WARN` or `ERROR`, and is absent when there is none. A line in neither log format is kept: it is sent whole, with time `0`, as `run` (or `supervisor`), so nothing is lost to a format Vigil did not expect.

For `splunk`, each record is one HEC event, `source` `vigil` and `sourcetype` `vigil:log`: `host` and `time` at the top, the tags and `config.revision` in `fields`, and the message, `severity`, component, category, job, run id, source file and `truncated` in `event`. For `datadog`, a request is a list of entries with `ddsource` and `service` `vigil`, `hostname`, the tags and `config.revision` in `ddtags`, `timestamp` in milliseconds, `status` for the severity, and the rest as attributes beside `message`. A line with no time carries none, so the service gives it the time it arrives. A tag whose name Splunk keeps for itself (`metric_name`, `source`, `sourcetype`, `index`, `time`, `host`, or one starting with `_`) gets the prefix `tag_`; a comma in a tag's value becomes `_` in `ddtags`.

#### 13.4.3 The Forwarder

Forwarding is done by a third internal worker, `vigil_logs`, started and supervised exactly like `vigil_sender` (§4.5): detached, with its own state file, run token, log and identity checks, one at a time. It keeps to a fixed limit of 5 minutes by starting no request after 4 minutes, each request being bounded by the destination's `timeout`. The supervisor starts it, when forwarding is enabled, on each `check_every` where a log has grown since its last run and no backoff is in force; `state/logs/forwarder.state` holds the destination, the backoff, the time of the last run and the total size of the logs then. A forwarder that fails or is killed never affects the supervisor or other workers, and the next one resumes from the checkpoints.

It is separate from the metrics sender on purpose: metrics and logs have independent progress, failures and backlogs, and neither can delay the other.

#### 13.4.4 Checkpoints

The forwarder keeps one checkpoint per log file, `state/logs/<encoded file path>.checkpoint`, in the `key = value` format with a single `[checkpoint]` section, written atomically (§12.3):

```ini
[checkpoint]
file        = logs/jobs/backup_full/2026-10-30.log
fingerprint = 3816409027 64
offset      = 827391
size        = 827391
```

`size` is the file's size when the checkpoint was written: how the forwarder knows what was undelivered if the file is gone, and that a file of the same size has nothing new, without opening it.

- **File identity.** Log files are append-only and their names are never reused (§13.1), so a file is identified by its name plus a fingerprint: the `cksum` of its first 64 bytes, and the number of bytes fingerprinted (fewer for a file shorter than 64 bytes, completed once it grows). A file whose fingerprint no longer matches has been replaced or edited: it is forwarded again from the start, and a `replaced` gap is reported, since some of its old content may never have been sent.
- **Truncation.** A file shorter than its checkpoint's offset is treated as replaced, never as "nothing new".
- **Whole lines only.** The offset only ever points just past a newline; an incomplete last line is left for the next run.
- **Advanced only on acceptance.** A checkpoint moves past a batch only after the destination has accepted that batch (§13.4.5).
- **Unreadable checkpoint.** The file is forwarded again from the start (duplicates rather than loss), and a `checkpoint_reset` is reported. Vigil never assumes a file was delivered because it cannot tell.
- **Deleted files.** When retention deletes a file whose checkpoint is behind its end, the undelivered bytes are reported as a `deleted` gap, and the checkpoint is removed. A deleted file is never reported as delivered. Retention is never delayed for the forwarder: local retention settings stay authoritative.
- **Changing destination.** Checkpoints belong to the destination they were written for. When `destination` changes, the new destination starts from the current end of every file (it does not receive history), and the records the old destination had not accepted are reported as a `destination_changed` gap.
- Files are processed oldest first, so the end of one day's file is sent before the next day's begins.

#### 13.4.5 Delivery

Delivery is **at least once** while a file still exists: a crash between a destination accepting a batch and the checkpoint being written resends that batch. Duplicates are possible; exactly-once is not promised.

- **Acceptance, not transport.** Each destination type defines what counts as accepted: for `otel`, an HTTP 2xx whose response reports no rejected records; for `splunk`, an HTTP 2xx whose response holds `"code":0`; for `datadog`, an HTTP 2xx with an empty answer or a JSON object. A partial success advances the checkpoint only past the leading records that were accepted; the rest are retried. A batch HEC refuses is retried whole, since its `invalid-event-number` does not promise that the events before it were kept: duplicates rather than loss. A response Vigil cannot interpret is a failure, never a success.
- **Retries.** A failed request ends the run, and is retried in a later one, with exponential backoff between runs from 5 seconds up to 15 minutes. Authentication failures are reported separately, since retrying does not fix them. Every request is bounded by the destination's `timeout`.
- **Bounds.** One forwarder run sends at most `max_pending_mb` of log data, in requests of at most `batch_lines` lines (1000 for `datadog`, its limit) and `batch_kb` kilobytes, one request at a time. It reads files line by line, so its memory use is bounded by one batch whatever the size of the logs. Lines longer than 64 KB are truncated, and the truncation is marked in the record.
- **Content.** Records are sent as text in the destination's encoding (OTLP/HTTP JSON, HEC JSON events, or a JSON list for Datadog). Control characters and invalid UTF-8 in job output are escaped, never sent raw. The forwarder never interprets or executes what a record says.

Destination types: `otel` (OTLP/HTTP, JSON encoding), which a collector can route to almost any logging service, and the native `splunk` (HEC) and `datadog` (logs intake), whose acceptance, rejection and error responses are covered by tests (§22).

#### 13.4.6 Health Metrics

Posted through the normal metrics path (§14), so they reach the metrics backends even while log forwarding is failing:

| Metric | Type |
| --- | --- |
| `vigil.logs.enabled` | gauge, `1` every tick while forwarding is enabled |
| `vigil.logs.records_sent` | count |
| `vigil.logs.bytes_sent` | count |
| `vigil.logs.pending_bytes` | gauge, unsent bytes across all files |
| `vigil.logs.failures` | count, tagged `reason` (unreachable, timeout, auth, rejected, invalid_response) |
| `vigil.logs.gaps` | count, tagged `reason` (deleted, replaced, checkpoint_reset, destination_changed) |
| `vigil.logs.gap_bytes` | count, with the same `reason` tag |

A growing `pending_bytes` with recurring `failures` means the destination is unhealthy; any `gaps` means log records were lost and will not arrive.

#### 13.4.7 Security

- Forwarding happens only when configured. Job output is opt-in, and opt-out per job (§13.4.1).
- Credentials are references (§6.5) and never appear in logs, checkpoints or state. Credentials in endpoint URLs are rejected, as for sources (§16.3).
- `https` only, with certificate verification never disabled, as for backends (§15.2).
- Checkpoints get the same owner-only permissions as the rest of `state/` (§17).
- Nothing is redacted, because there is nothing to redact: Vigil's own lines say only what it ran and how it ended, and never contain credentials (§6.5, §13.3). A job's output is the job's own; it is forwarded only when asked for, and a job whose output should stay on the host sets `forward_output = false`.

#### 13.4.8 Non-Goals

Vigil does not collect operating-system or application logs, scan the system for logs, index or search logs, alert on them, or replace Fluent Bit, Vector or an organisation's log pipeline. Its logs go to that pipeline; the pipeline does the rest.

---

## 14. Metrics

### 14.1 Naming

Metric names are written with dots (`db.backup_full.failures`), and underscores are allowed within a part (`backup_full`). There is no setting for the separator: each backend translates names to its own convention. Backends using the Prometheus format (`file`, `prometheus`, `victoriametrics`) allow only underscores, so dots become underscores there; every other backend keeps the dots. A name written with underscores only (`x_y_z`) is sent unchanged everywhere.

Two different names can become the same name after that translation (`app.queue_depth` and `app_queue.depth` are both `app_queue_depth`). When two jobs with such base names send to the same Prometheus-format backend, validation reports `W_METRIC_COLLISION`. Jobs sharing one `metric_name` are not a collision: their `job` tag tells them apart.

### 14.2 Per-Job Metrics

Posted for each job under its `metric_name`:

| Metric | Type | When |
| --- | --- | --- |
| `<m>.duration_seconds` | gauge | Every completed run. |
| `<m>.runs` | count | Every run started, counted when it ends: by its worker, or by the supervisor when it records the outcome itself (`crashed`, or `timed_out` after the worker went). |
| `<m>.succeeded` | count | Run succeeded. |
| `<m>.warnings` | count | Nagios warning. |
| `<m>.failures` | count | Run failed or unknown. Tagged `exit_code`. |
| `<m>.timeouts` | count | `max_runtime` exceeded. |
| `<m>.crashes` | count | Worker vanished without a final state. |
| `<m>.abandoned_launches` | count | A launched worker never claimed its run; the job did not run (§11.3). |
| `<m>.uncertain` | gauge | `1` every tick while a run's liveness cannot be established, or the job is held (§11.4); `0` once. |
| `<m>.possible_duplicates` | count | A run started under `on_uncertain = replace`. |
| `<m>.state_corrupt` | count | The job's state file was unreadable. |
| `<m>.skipped` | count | A slot skipped because the job's previous run was still active (§9). |
| `<m>.missed` | count | Missed while the supervisor was down. |
| `<m>.running` | gauge | Elapsed seconds, every tick while running; `0` once. |
| `<m>.invalid_config` | gauge | `1` every tick while the job fails validation; `0` once. |
| `<m>.file_missing` | gauge | `1` every tick while the job's file is missing; `0` once. |
| `<m>.invalid_metric_lines` | count | A run printed metric lines or perfdata items that did not parse (§14.3). |
| `<m>.dropped_metric_lines` | count | A run printed more metric lines and perfdata items than the cap (§14.3). |

The four state gauges, `running`, `uncertain`, `invalid_config` and `file_missing`, are posted while their condition holds, then once as `0`, the first tick it no longer does, so a backend that keeps a gauge's last value, as the `file` backend does, does not keep the old one. The supervisor keeps the ones it raised in `state/gauges.raised`, so one that restarts still lowers them; without that file, its first tick posts `0` once for each of every configured job's that it does not raise.

### 14.3 Job-Emitted Metrics

Any line a job prints to stdout of the form:

```text
metric <name> <value> [key=value ...]
```

is posted as `<metric_name>.<name>` with the job's tags plus the line's tags. Any language can emit metrics this way; no library is needed.

Grammar:

- A metric line starts with the word `metric` in the first column, followed by a space or tab. Fields are separated by any number of spaces or tabs. A trailing carriage return is ignored, so CRLF output from Windows jobs works.
- `<name>`: parts of `[A-Za-z0-9_]+` joined by single dots, as for `metric_name` (no leading, trailing or doubled dot).
- `<value>`: an optional `-`, digits, and an optional `.` followed by digits (`42`, `-3.5`, `0.25`). No exponent, no leading `.`, no hexadecimal. It is posted in canonical form: `012.500` is `12.5` and `-0` is `0`.
- Tags: `key=value` pairs; keys `[A-Za-z0-9_]+`; values are non-empty and contain no spaces or control characters (a carriage return in one would split the line in the spool for a reader that ends lines at CR, as .NET's does), and may contain `=`. A reserved tag key (§14.6), or a key repeated on one line, makes the line invalid.
- Other stdout lines are written to the job log only.
- A line starting with the word `metric` that does not parse is logged and counted in `<m>.invalid_metric_lines`; it never fails the run.
- At most 1000 metric lines and perfdata items are taken from one run. Later ones are not parsed; they are dropped and counted in the run summary (`dropped_lines`, §12).

### 14.4 Nagios Performance Data

Jobs with `exit_codes = nagios` also have their Nagios performance data parsed, so existing plugins report their numbers without modification. Other jobs are never parsed for perfdata, so a `|` in ordinary output is never misread.

Perfdata follows the Nagios plugin guidelines: everything after the first `|` on the first output line, plus everything after a `|` on any later line, is a space-separated list of:

```text
'label'=value[UOM];[warn];[crit];[min];[max]
```

Example (`check_disk`):

```text
DISK OK - free space: / 7800 MB (40%) | /=11700MB;15600;17550;0;19500
```

Parsing rules:

- Items are separated by spaces or tabs. An unquoted label runs to the first `=`.
- The label may be single-quoted to contain spaces or `=`; `''` inside quotes is a literal quote. In the `label` tag, spaces become `_`, since tag values cannot contain spaces; a label with a control character makes the item invalid.
- The value is a number as in §14.3, directly followed by its unit of measure, if any (`11700MB`, `0.8ms`, `40%`). A value of `U` (undetermined) is skipped and not counted.
- Units are normalised: `s`, `ms`, `us` to seconds; `B`, `KB`, `MB`, `GB`, `TB` to bytes (1024 multiples); `%` kept as a percentage; `c` (continuous counter) posted as a count. Units are case-sensitive. Unknown units are kept as-is and recorded in a `uom` tag. Conversion is exact decimal arithmetic, never floating point: `11700MB` is `12268339200` and `250ms` is `0.25`, identically on every platform.
- `warn`, `crit`, `min` and `max` are converted with the value's unit and posted as `<…>.warn`, `<…>.crit`, `<…>.min`, `<…>.max` when they are plain numbers. Anything else in those fields, including range syntax (`10:20`, `@10:20`, `~:5`), is not posted and does not make the item invalid.
- An item is malformed when its label is empty, it has no `=`, a quote is not closed (the rest of the line is then one malformed item), it has more than five `;`-separated fields, or its value is not a number with an optional unit. A malformed item is skipped and counted in `<m>.invalid_metric_lines`; it never fails the run.
- Perfdata items count towards the per-run cap of §14.3.
- `metric` lines (§14.3) work in Nagios jobs too; both are collected. A `metric` line is never scanned for perfdata.

Every perfdata value is posted under one fixed name, `<m>.perf`, with the perfdata label as a `label` tag. There is nothing to configure:

```text
<m>.perf      = 12268339200   label=/      (11700 MB as bytes)
<m>.perf.warn = 16357785600   label=/
<m>.perf.crit = 18402508800   label=/
<m>.perf.min  = 0             label=/
<m>.perf.max  = 20447232000   label=/
```

This works for every plugin, whether its labels are fixed names (`rta`, `pl`, `time`) or variable ones (disk paths, interface names), and matches how established collectors such as Telegraf represent Nagios perfdata. Backends filter or group by the `label` tag.

### 14.5 Supervisor Metrics

| Metric | Type |
| --- | --- |
| `vigil.supervisor.up` | gauge, every tick (heartbeat) |
| `vigil.supervisor.workers` | gauge |
| `vigil.supervisor.config_reload_failed` | gauge, `1` while a reload is rejected |
| `vigil.config.info` | gauge, `1` every tick, tagged `revision` (the active configuration revision, §16.5) |
| `vigil.config.activated` | count, when a new revision becomes active |
| `vigil.source.check_age` | gauge, seconds since the last successful check, tagged by source |
| `vigil.source.failures` | count, tagged by source and `reason` (unreachable, timeout, auth, digest, invalid) |
| `vigil.spool.bytes` | gauge |
| `vigil.spool.dropped` | count, tagged by backend and `reason` (spool_full, backend_removed, not_implemented, rejected, too_old, invalid) |
| `vigil.backend.failures` | count, tagged by backend |

The absence of `vigil.supervisor.up` is how a backend detects that Vigil itself is down.

Fleet convergence is read from the backend, not from a Vigil dashboard: hosts reporting the same `vigil.config.info` revision run the same configuration and the same script content; a host on an older revision, with a growing `check_age` or with `source.failures`, has not converged.

### 14.6 Tags

Every metric carries the `[tags]` section plus automatic tags: `host` (the short host name in lower case), `os` (`windows`, `linux` or `macos`), `instance` (`[vigil] instance`, default `vigil`) and, for job metrics, `job`. Run ids are never attached to metrics, to keep cardinality bounded. Variable dimensions (database, drive, tablespace) belong in tags, not in metric names.

`[tags]` accepts any number of tags:

- Keys: `[a-z0-9_]+`. Values: any text without spaces.
- Reserved keys, set only by Vigil: `host`, `os`, `instance`, `job`, `label`, `uom`, `exit_code`. Declaring one is a validation error.
- Tags are static per host, so adding more does not multiply the number of series in the backend.
- A job adds or overrides tags for its own metrics with repeatable `tag = key=value` lines (§6.6), under the same key, value and reserved-key rules. A metric line's own tags (§14.3) override both, except reserved keys.
- Some backends cap the number of tags (dimensions) per metric — Azure Monitor custom metrics allow 10 and CloudWatch 30, counting Vigil's automatic tags. Validation does not check these caps; the backend's own documentation is authoritative for current limits.

---

## 15. Backends

### 15.1 Model

Any number of backends may be enabled. By default every job's metrics go to every enabled backend. A job may restrict this with `backends = <name>, ...`; names refer to `[backend.<name>]` sections, so `backends = datadog_eu` targets one Datadog account and not another. An unknown name makes the job invalid; a disabled one is a validation warning.

`[backend.<name>]` names are free text; `type` defaults to the name, so the same backend type can be configured twice (for example two Datadog sites).

### 15.2 Transport

- Linux/macOS: curl, with secrets on stdin.
- Windows: `Invoke-WebRequest` / .NET.
- UDP backends (StatsD) use bash `/dev/udp` and .NET `UdpClient`; no curl.

Every request has a timeout. Retries are bounded with backoff. Delivery is from the spool (§4.5). HTTPS only, with certificate verification never disabled; plain http only to a collector on the same host (§15.3).

### 15.3 Types: Built and Planned

Built, and described below: `file`, `datadog`, `otel`, `splunk`, `webhook` and `feed`. The rest are planned: their rows say what they would speak. A configuration may name one, but nothing is sent to it: its events are counted as dropped with `reason=not_implemented` (below).

| Type | Protocol | Auth | Status |
| --- | --- | --- | --- |
| `file` | Prometheus text format on local disk (below) | none | Built |
| `datadog` | Series API | API key | Built |
| `otel` | OTLP/HTTP JSON | optional bearer | Built |
| `splunk` | HTTP Event Collector | HEC token | Built |
| `prometheus` | Pushgateway | optional basic | Planned |
| `victoriametrics` | Prometheus text import | optional basic / bearer | Planned |
| `influxdb` | Line protocol (v1 and v2) | token | Planned |
| `graphite` | Carbon plaintext (TCP) | none | Planned |
| `statsd` | StatsD / DogStatsD (UDP) | none | Planned |
| `elasticsearch` | Document API | basic or API key | Planned |
| `opensearch` | Document API | basic or API key | Planned |
| `azuremonitor` | Custom metrics REST | service principal or managed identity | Planned |
| `cloudwatch` | PutMetricData, SigV4 | access keys or instance profile | Planned |
| `gcp` | Cloud Monitoring `timeSeries.create` | metadata server or service-account key | Planned |
| `newrelic` | Metric API | license key | Planned |
| `dynatrace` | Metrics ingest line protocol | API token | Planned |
| `webhook` | JSON POST when a job's outcome changes | optional header | Built |
| `feed` | Atom feed on local disk, when a job's outcome changes | none | Built |

**File backend.** Writes one Prometheus text file, `path` (default `metrics/vigil.prom` under the install root), for node_exporter's or windows_exporter's textfile collector. The file holds the current value of every series, so it stays small however long Vigil runs:

- A gauge keeps its latest value. A count becomes a counter, named with `_total`, holding the running total of every count delivered.
- Names: dots become underscores; a name or label key starting with a digit gets a leading underscore. Labels are the event's tags, sorted by key, with `\` and `"` escaped. A count whose value is not a whole number is written as a gauge.
- No timestamps: the textfile collector rejects them. Series are sorted, so the same state always gives the same file, and each update replaces the file atomically.

**Datadog backend** (`type = datadog`). Sends each batch as one request to the Series API v2, `POST <endpoint>/api/v2/series`, the API key in the `DD-API-KEY` header.

| Key | Description |
| --- | --- |
| `endpoint` | The Datadog site's API address. Default `https://api.datadoghq.com`; for example `https://api.datadoghq.eu` or `https://api.us5.datadoghq.com`. |
| `api_key` | Required. A secret reference (§6.5). |
| `timeout` | Each request's limit. Default `10s`. |
| `ca_file` | A CA to trust instead of the system's, for an intercepting proxy. |

- Names keep their dots. A gauge is sent as type 3 (gauge), a count as type 1 (count).
- The `host` tag becomes the series' host resource; every other tag is sent as `key:value`.
- Datadog discards points more than an hour old without an error, so they are not sent: they are dropped and counted with `reason=too_old`.

**OpenTelemetry backend** (`type = otel`). Sends each batch as one OTLP/HTTP request with JSON encoding, to an OpenTelemetry Collector or any service that accepts OTLP, so metrics can reach almost any observability platform.

| Key | Description |
| --- | --- |
| `endpoint` | The full URL, normally ending in `/v1/metrics`; a bare address (`https://collector:4318`) gets `/v1/metrics` added. Default `http://localhost:4318/v1/metrics`, a collector on the same host. |
| `api_key` | Optional. A secret reference, sent as `Authorization: Bearer <value>`. |
| `timeout` | Each request's limit. Default `10s`. |
| `ca_file` | A CA to trust instead of the system's, for a collector with a private certificate. |

- Names keep their dots. A gauge is an OTLP gauge, each value as a double. Tags are data point attributes; the resource carries `service.name = vigil`.
- A count is a **cumulative** sum (monotonic): the running total of its series on this backend, so Prometheus and every backend built on it accept it. These backends refuse delta sums, and a collector in front of them still answers `200`. A series is the name and the tags sorted by key; its attributes are sent in that order.
  - Each request carries one point per series counted in its batch: the total so far, stamped at the latest count it includes and always at least a millisecond after the series' previous point. Its start time is one second before the series' first count.
  - Totals are kept per backend in `state/backends/<name>.totals`, and saved before the batch leaves the queue, so delivery stays at least once. They count every count in a batch that is done with, rejected points included.
  - A series not counted for 7 days is forgotten, and starts again from zero, with a new start time, if it comes back. Backends read that as a counter reset.
  - A count that is not a whole number, or has more than 15 digits, has no exact running total: it is sent as a gauge, as in the file backend.
- A partial success (`rejectedDataPoints`) drops the rejected points, counted with `reason=rejected`; the rest count as delivered.

**Splunk backend** (`type = splunk`). Sends each batch as one request to the HTTP Event Collector, as metric events one after another, the token in an `Authorization: Splunk <token>` header. The token's default index must be a metrics index.

| Key | Description |
| --- | --- |
| `endpoint` | Required. The collector's address, such as `https://splunk.example.com:8088`, which gets `/services/collector/event` added; a URL with a path is used as it is. |
| `token` | Required. A secret reference (§6.5). |
| `timeout` | Each request's limit. Default `10s`. |
| `ca_file` | A CA to trust instead of the system's, for a collector with a private certificate. |

- Names keep their dots. Each event carries `metric_name`, `_value` and `metric_type` (`gauge` or `count`, as Splunk has no type of its own) in `fields`, with the tags as dimensions. The `host` tag becomes the event's host. A tag whose name Splunk keeps for itself gets the prefix `tag_` (§13.4.2).

**Webhook backend** (`type = webhook`). Not a metrics backend: it tells someone when a job's runs change. When a run ends differently from the job's last run, it sends one JSON POST to `endpoint`. For example, when a job that succeeded fails, and when it succeeds again. A job failing every minute posts once, not every minute. It is how someone who runs Vigil only to run their scripts, with no monitoring stack, is told that one has started failing.

| Key | Description |
| --- | --- |
| `endpoint` | Required. The URL to post to, or a secret reference to it (§6.5): a chat tool's webhook URL carries its secret, so `env:`, `secret:` and `store:` are accepted and the URL is never shown. |
| `header_name`, `header_value` | An optional header sent with each post, its value a secret reference (§6.5), for a receiver that wants a token. |
| `timeout` | Each request's limit. Default `10s`. |
| `ca_file` | A CA to trust instead of the system's. |

- **What counts:** a run's outcome: `succeeded`, `warning` (Nagios), `failed`, `timed_out` or `crashed`. An `unknown` run counts as `failed`, as in `<m>.failures` (§14.2). It is read from the line straight after `<m>.runs` in its spool file, where the supervisor reads it too (§11.3), never from a line the job printed. Vigil's own counters (`missed`, `abandoned_launches`) are not runs and are not posted. Which jobs a webhook hears about is each job's `backends` key, as for any backend (§6.6).
- **When:** a post when the outcome differs from the job's last one: `failed` after `succeeded`, `succeeded` after `failed`, `timed_out` after `failed`. Nothing when it is the same. The first run seen for a job (a webhook just added, a new job) is posted only if it did not succeed, so adding a webhook never announces every healthy job. Each job's last outcome is kept in `state/backends/<name>.jobs`, saved after each post, so a batch sent again never posts the same change twice.
- **The body:** `text` and `content` hold the same sentence for a person (`text` is the field Slack and Mattermost read, `content` the one Discord reads), and `vigil` holds the details as strings, `""` where there is none:

  ```json
  {"text":"vigil: backup_check on fedora is now failed (exit code 2), was succeeded",
   "content":"vigil: backup_check on fedora is now failed (exit code 2), was succeeded",
   "vigil":{"instance":"fedora","host":"fedora","job":"backup_check","outcome":"failed",
            "previous":"succeeded","exit_code":"2","run_id":"20261201T120000Z-1234-5",
            "time":"2026-12-01T12:00:03Z"}}
  ```

- **Delivery:** as every HTTP backend's, below: queued in the spool, sent by the sender, retried with backoff, never delaying a run. A post that fails leaves its run's events queued and the job's last outcome unchanged, so the change is posted once the receiver is back. 400 and 413 drop that post, counted with `reason=rejected`.
- **A receiver down for longer than `[spool] max_age`** (default `6h`): its queued runs are dropped, counted with `reason=too_old` (§4.5), and the changes they held are never posted. The job's last outcome stays what was last posted, so the next run that differs from it is posted: the current state arrives late, the changes in between are lost. Set `max_age` longer, or `0s`, to keep them through a longer outage.
- **Receivers:** tested against a generic JSON receiver only (`tests/integration/webhook.sh`, `Webhook.ps1`). Slack, Mattermost and Discord are expected to work and are not yet tested against the real services. Google Chat and Microsoft Teams are not supported yet: Google's APIs usually refuse unknown fields (`content`, `vigil`), a refusal that drops the post (`reason=rejected`), and Teams' Workflows expect an Adaptive Card.

**Feed backend** (`type = feed`). The webhook's changes, written down instead of posted: an Atom feed (RFC 4287) that anyone can subscribe to with a feed reader. Vigil sends nothing anywhere and serves nothing: it writes a file, and publishing it (a web server, a file share, a reader on the same machine) is up to whoever wants it. It suits a machine that may not post out, or an organisation that blocks webhooks.

```ini
[backend.changes]
; an Atom feed: RSS readers open it too
type    = feed
path    = feed/changes.atom
entries = 50
```

| Key | Description |
| --- | --- |
| `path` | The file, under the install root unless absolute. Default `feed/<backend name>.atom`. |
| `entries` | The newest entries kept, from 1 to 1000. Default `50`. |

- **Formats:** Atom 1.0 only, the one format written. RSS 2.0 is not; feed readers ("RSS readers") read Atom as well.
- **What counts, and when:** exactly as for the webhook, above: an entry when a job's run ends differently from its last one, a job's first run only if it did not succeed, the outcome read where the supervisor reads it (§11.3). Each feed keeps its own last outcomes, in `state/backends/<name>.jobs`, and a job's `backends` key chooses which jobs it hears about.
- **The file:** the feed's `id` (a `urn:uuid`, fixed for the instance, host and backend), its `title` (`Vigil: <instance> on <host>`), `updated` (the newest entry's time), `author` and `generator`; then the entries, newest first (times are whole seconds, so two runs that end in the same second may come in either order). Each entry: `id`, `title` (the webhook's sentence without its `vigil:` prefix, for example `backup_check on fedora is now failed (exit code 2), was succeeded`), `updated` (when the run ended, UTC), `category` (the outcome), and `content` (`type="html"`) with the details, one per line (`<br>`), since readers run the lines of plain text together: job, host, instance, outcome, previous, exit code, run id and time, a line left out when it is empty.
- **Never twice:** an entry's id is a UUID (RFC 9562 version 8) made from the instance, host, job, run id, time and outcome, by four FNV-1a hashes of their UTF-8 bytes, the same on both twins. The kept entries are in `state/backends/<name>.feed`; a batch read again (the sender stopped after writing the feed) replaces its entries rather than adding them twice. The feed is written before the outcomes are kept, and both atomically, like the `file` backend's file. Nothing is written when nothing changed and the file is there already.
- **Delivery:** through the spool like any backend: fanned out to its own queue, never delaying a run, with `max_age` as for the webhook. A file that cannot be written leaves the batch queued and backs the backend off.

**All HTTP backends:**

- `https` only, with certificate verification never disabled. The one exception is a collector on the same host: `http://localhost`, `http://127.0.0.1` and `http://[::1]` may use plain http, since the request never leaves the machine; it never goes through a proxy. An endpoint with credentials in it (`https://user:pass@…`) is refused.
- The credential is resolved afresh for each delivery (§6.5) and sent only in a header: on Linux and macOS it reaches curl on its standard input, never on its command line.
- A batch is the oldest queued files, at most 160 KB of events, so a request stays within Datadog's 500 KB limit; a sender run makes at most 10 requests per backend, so a backlog drains steadily.
- Responses: any 2xx is accepted. 400 and 413 mean the batch can never be accepted; it is dropped and counted with `reason=rejected`, never retried. 401 and 403 are reported as permission denied; they and every other failure (no answer, 429, 5xx) leave the batch queued and back the backend off (§4.5).
- Events that are not valid (a damaged spool file) are dropped and counted with `reason=invalid`.

**Implemented so far:** `file`, `datadog`, `otel`, `splunk`, `webhook` and `feed`. Events for an enabled backend of any other type are not queued; they are counted in `vigil.spool.dropped` with `reason=not_implemented`, so the spool never fills with events that cannot yet be sent.

### 15.4 Platform Notes

- **Cloud-native auth:** on AWS, Azure and GCP machines, credentials can come from the local metadata service (`auth = instance_profile`, `managed_identity`, `metadata`), so no secret is stored on the host.
- **CloudWatch** request signing needs curl 7.75 or later on Linux/macOS.
- **Google Cloud off-GCP** needs openssl on Linux/macOS to sign the service-account token.
- **Prometheus remote_write is not supported**: it requires protobuf and snappy, which cannot be produced from plain scripts. Use VictoriaMetrics import, OTLP/HTTP or Influx-protocol endpoints instead.

### 15.5 Failure Behaviour

When a backend fails:

- Scheduling and supervision continue.
- The failure is logged and counted.
- That backend's events stay in the spool and are retried with bounded backoff.
- Queued events older than `max_age` are dropped and counted (`reason=too_old`).
- When the spool reaches `max_mb`, events are dropped according to `when_full` and counted.

A backend can never consume unbounded memory or disk (VIGIL-009, VIGIL-014).

---

## 16. Configuration Management

### 16.1 Hot Reload

`config/vigil.config` is checked every tick and parsed again when it was modified. In remote mode, the configuration's source is checked every `check_every` (§6.8). Changes to jobs, schedules, runners, backends, tags and sources take effect without a restart, once anything they need has been fetched (§16.5). Only changes to Vigil's own scripts require a service restart.

Removing a job, disabling it or changing it never stops a run already in progress: the run finishes under the settings and script it started with, and the change applies from the next run. A run held by `queue_one` (§9) is its job's next run: it is dropped, and the supervisor log says so, when the job is disabled, removed or made invalid before it starts.

`[vigil] state_dir` is the one setting a reload does not apply. The supervisor holds its lock there (§12.4) and the runs in progress hold their tokens there, so moving to another directory while running would lose sight of them. A changed `state_dir` takes effect when Vigil is next started; until then the supervisor keeps the directory it started with, says so once in its log, and names that directory to each worker it starts (`--state-dir`), so a run finds its launch record whatever the file says by then.

Secrets are resolved when each run starts (§6.5): a value changed in Vigil's secret store (`secret:`) or an external store (`store:`) is used by the next run on every platform, and so is a changed environment variable on Windows, which is read from the registry. On Linux/macOS, a changed environment variable (`env:`) takes effect only when Vigil is next started, because those systems keep no live environment a running process could read again.

### 16.2 Adding a Job

Adding a job never needs a restart:

1. Copy the script into `<root>/scripts/`.
2. Add its `[job.<id>]` block to `vigil.config`.
3. On the next tick the config is reloaded and validated, and the job is scheduled.

On a fleet, the same change is made in the configuration source instead, and each host adopts it at its next check (§16.5).

Copy the script before editing the config. `vigil config` checks the change before saving it (§16.6). A config saved some other way with a mistake is rejected, the previous configuration keeps running, and `jobs.log` shows the reason. A new job first runs at its next scheduled time (§7.6); `vigil run <job>` runs it once immediately in the foreground for testing. Scripts reached through the `[runners]` map need no executable bit; only files executed directly do, and pre-flight reports them.

### 16.3 Validation

- At startup, an invalid configuration stops Vigil with the full list of errors.
- On reload, an invalid configuration is rejected as a whole; the last known valid configuration stays active and `vigil.supervisor.config_reload_failed` is posted (VIGIL-010). Runs keep using it: each launch names it (§4.3).
- A single invalid job does not invalidate the file: that job is skipped, shown as `INVALID` and reported via `invalid_config` until fixed. Other jobs keep running.
- A job whose file disappears is shown as `FILE MISSING` and reported via `file_missing`; it resumes automatically when the file returns.
- Validation is a pure function of the parsed files: it never reads the filesystem, the network or the environment (pre-flight and fetching do, §16.4, §16.5). Each problem is reported once, with its line; a problem in a `[job.*]` section makes only that job invalid, and any other problem rejects the configuration. Messages never contain a credential value.

Error codes, shared by both implementations and the conformance suite (`tests/conformance`):

| Stage | Code | Meaning |
| --- | --- | --- |
| File | `E_FILE_NOT_FOUND`, `E_FILE_UNREADABLE`, `E_FILE_TOO_LARGE` | The file is missing, unreadable or over 1 MiB. |
| Syntax | `E_INVALID_CHAR` | A character other than printable ASCII or tab. |
| | `E_SECTION_SYNTAX`, `E_SECTION_DUPLICATE` | A malformed or repeated `[section]`; its keys are skipped. |
| | `E_KEY_OUTSIDE_SECTION`, `E_KEY_SYNTAX`, `E_NO_EQUALS` | A key before any section, a malformed key, or a line that is none of the allowed forms. |
| Structure | `E_SECTION_UNKNOWN` | A section Vigil does not define. |
| | `E_POINTER_ONLY` | A pointer file containing anything but `config_source`, `config_file`, `state_dir` and the source they name (§6.8). |
| | `E_NOT_FROM_SOURCE` | A fetched configuration setting `config_source`, `config_file` or `state_dir` (§6.8). Checked when fetching. |
| | `E_KEY_UNKNOWN`, `E_KEY_DUPLICATE`, `E_KEY_REQUIRED` | A key not allowed in that section (or not for that source type, §6.9), a single-valued key set twice, or a required key missing (`file`, a runner's `command`, a source's `type` and the keys its type needs, `config_source` and `config_file` together, a webhook's `endpoint`). |
| | `E_KEY_NOT_DEFAULTABLE` | A job-only key in `[defaults]` (§6.6). |
| Values | `E_VALUE_EMPTY` | An empty value (allowed only for `arg`). |
| | `E_DURATION`, `E_INTEGER`, `E_BOOLEAN`, `E_ENUM` | Not a duration (`30s`, `5m`, `2h`, `7d`; zero only for `grace` and `late_start_window`), a whole number, `true`/`false`, or one of the listed words. |
| | `E_TIME`, `E_DAY`, `E_EXIT_CODES` | Not `HH:MM`, a weekday, or `standard`/`nagios`/codes `0-255`. |
| | `E_NAME`, `E_METRIC_NAME` | An instance name or metric name with characters outside its set. |
| | `E_VERSION` | A `version` that is not a release number such as `0.3.1` (§18.11). |
| References | `E_RUNNER_UNKNOWN`, `E_BACKEND_UNKNOWN`, `E_BACKEND_TYPE`, `E_EXTENSION` | A runner or backend that is not defined, an unknown backend type, or a `[runners]` key that is not an extension. |
| | `E_DESTINATION_UNKNOWN` | `[log_forward] destination` names a `[log_destination.*]` that is not defined (§13.4.1). |
| Tags and environment | `E_TAG_SYNTAX`, `E_TAG_RESERVED`, `E_TAG_DUPLICATE` | A malformed tag, a reserved tag key (§14.6), or a tag name repeated in one section. |
| | `E_ENV_SYNTAX`, `E_ENV_NAME`, `E_ENV_LITERAL`, `E_ENV_DUPLICATE` | A malformed `NAME=value`, an invalid variable name, an `env` value starting with `env:`, `secret:` or `store:` (§6.5.4), or a name repeated in one section. |
| Secrets | `E_SECRET_RAW` | A credential key whose value is not an `env:`, `secret:` or `store:` reference; the value is never shown. |
| | `E_SECRET_REF` | A malformed reference (a bad name, `store:` without a secret name), or a secret store's own credential given as a `store:` reference. |
| | `E_SECRET_STORE_UNKNOWN` | A `store:` reference naming a `[secret_store.*]` that is not defined. |
| | `E_STORE_CLIENT` | `client = cli` with an `auth` the vendor's CLI could only use by keeping a credential on disk (§6.5.3). |
| Sources | `E_SOURCE_UNKNOWN` | A job or `config_source` names a source that is not defined. |
| | `E_SOURCE_PATH` | A `file` or `config_file` inside a source that is absolute, uses `\` or contains a `..` segment. |
| | `E_URL` | A malformed URL, a source URL or `release_url` using plain `http://` to another host, or a URL containing credentials (never shown). |
| Releases | `E_RELEASE_PATH` | A `release_path` that is not an absolute path (§18.7). |
| | `E_RELEASE_BOTH` | `[vigil]` sets both `release_url` and `release_path` (§18.7). |
| | `E_RELEASE_HEADER` | `release_header_name` without `release_header_value` or the reverse, either without `release_url`, or a name that is not letters, digits and `-` (§18.7). |
| | `E_SHA256`, `E_SHA256_REQUIRED` | Not 64 hex digits, or missing for a script from an `https` or `sftp` source. |
| Jobs | `E_SCHEDULE_NONE`, `E_SCHEDULE_BOTH`, `E_SCHEDULE_DAYS_ONLY` | An invalid schedule combination (§7.5). |
| | `E_CRON` | A `cron` expression that is not standard five-field cron, or that names no real date (§7.10). |
| | `E_JOB_ID_RESERVED` | A job id starting with `vigil_`. |
| Command | `E_BATCH_ARG`, `E_BATCH_PATH` | A batch file argument or path containing a `cmd.exe` metacharacter (§6.4). |
| Warnings | `W_BACKEND_DISABLED` | A job names a disabled backend. |
| | `W_SCRIPT_UNPINNED` | A script from a `local` source without `sha256`. Also reported when fetching, for a `git` source whose `ref` turns out to be a branch (§6.9). |
| | `W_TAG_MOVED` | Reported when fetching, not by validation: a `git` source's tag now names another commit than the one it was pinned to. The pinned commit is kept (§6.9). |
| | `W_METRIC_COLLISION` | Two jobs' different base metric names become the same name in a Prometheus-format backend they both send to (§14.1). |
| | `W_CRON_DAYS` | A `cron` expression restricting both the day of the month and the day of the week: it runs when either matches (§7.10). |

Backend sections are checked for `type`, `enabled`, `timeout` and the reference rule on credential keys (§6.5); the keys specific to each backend type are checked by that backend (§15).

### 16.4 Pre-flight Checks

`vigil precheck` checks, without starting or changing anything, that everything runs need is there. `vigil service install` and the installers run the same checks; `vigil start` does not.

- Configuration parses and validates. Every problem is listed in file order, with its line, message and code; a rejected configuration stops here.
- Every job file exists and is runnable through its resolved runner, its runner `command` exists, and its `working_dir` exists: the checks a worker makes before a run (§4.3).
- Every `secret` of every job resolves, and every `require_env` variable is set (or provided by a `secret`). Backend and secret store credentials (`env:`, `secret:` references) resolve, and each cloud secret store says whether it uses its vendor's CLI or Vigil's own HTTPS (§6.5.3). Values are fetched and thrown away; only references are printed.
- State, log and spool directories are writable: each, or the nearest folder above it that exists, since precheck creates nothing.
- `VIGIL_FAULT`, `VIGIL_TEST_IMDS`, `VIGIL_TEST_SSH_CONFIG`, `VIGIL_TEST_RELEASE_URL`, `VIGIL_TEST_SENDER_LIMIT`, `VIGIL_TEST_SENDER_BATCH`, `VIGIL_TEST_WRITE_FAIL` and, on Windows, `VIGIL_TEST_DPAPI_REFUSED`, `VIGIL_TEST_NGEN_MISSING`, `VIGIL_TEST_NGEN` and `VIGIL_TEST_NO_DYNAMIC_CODE` are not set (§22.4.1 to §22.4.11).
- The minute of the next 24 hours at which the most jobs start, and how many, when it is more than one: a `note`, never a failure (§8). Each job's starts are worked out from its schedule as the supervisor would, at the current UTC offset. A job the configuration is refused for is not counted: it will not run, and nothing is worked out from a setting that did not pass validation.
- The CPU the runs need, in cores: each enabled job's starts in those 24 hours, times what its runs took on average in the last hour (`cpu_seconds`, read from the run end lines, §13.1), plus a sender each batch (every 30 seconds or three ticks, whichever is less, or every tick when a tick is longer, §4.5) at what its runs took, over the 86400 seconds of the day. A job with no run measured in the hour is counted at the average of those with one. Against the machine's cores: a `WARN` above half of them, counted as a warning and never a failure, since runs then slow each other down; a `note` above a quarter; `ok` otherwise. Nothing is said until some job's run has been measured, or for `vigil precheck <job>`. It is an estimate from what runs cost lately, not a limit: Vigil still runs every job at its time (§8).
- On Windows, whether Windows PowerShell starts with .NET's native images: a `note` when it does not, never a failure (§16.7).

`vigil precheck <job>` checks only that job, and also prints its effective settings and their sources (§6.6).

```text
Configuration /opt/vigil/config/vigil.config
  WARN     line 49: backend 'off' is disabled (W_BACKEND_DISABLED)

Checks
  ok    job.backup
  FAIL  job.report: secret secret:REPORT_TOKEN unavailable: not found in Vigil's secret store (vigil secret set REPORT_TOKEN)
  FAIL  job.report: missing environment variable ORACLE_HOME
  ok    secret_store.vault: token secret:VAULT_TOKEN
  ok    state directory: /opt/vigil/state
  ok    log directory: /opt/vigil/logs
  ok    spool directory: /opt/vigil/spool
  note  busiest minute in the next 24 hours: 01:00, 12 jobs start in it
  ok    CPU: the jobs and the sender need about 0.21 of this machine's 4 cores, at what their runs took in the last hour

precheck failed: 2 problem(s)
```

- Exit code 0 when nothing failed (warnings are allowed), 1 otherwise. An `INVALID` job counts as a failure.
- The configuration report is the same on every platform, and is part of the conformance suite (`tests/conformance/report`).
- On Linux and macOS, `env:` and `require_env` are checked against the environment precheck runs in. Run it as the service account with the service's environment to see what the service will see.
- When the supervisor refuses to start, or rejects a reload (§16.3), it prints or logs the same configuration report.

Install aborts with no changes if any check fails.

### 16.5 Sources and Reconciliation

Vigil watches the configuration and the sources it names. A source pinned to a commit, a tag or a digest stays where it is, even when a tag is moved; one following a branch or a directory is picked up at its next check (§6.9). Nothing is activated until everything it needs is present and verified.

**Fetcher.** Fetching is done by a worker, `vigil_fetch`, started and supervised like `vigil_sender` (§4.5): detached, with its own state, run token, log and identity checks. A slow or unreachable source therefore never delays a tick, and at most one fetcher runs at a time. The supervisor starts it when a source is due for its check, or when the local file changed: each fetcher run leaves `state/fetch.next`, with the time of the earliest next check and the digest of the local file it read. It leaves it whatever becomes of the run. On Windows that includes a fetcher that ends with an error it did not expect (a file of the cache held open by another program, for one): it leaves the time a failed fetch would, the earliest next check of the sources it had looked at by then, or five minutes on when it had looked at none. On Linux and macOS a fetcher that cannot begin, its staging folder not to be made, leaves five minutes on too. Each left none, and the supervisor, finding no time to wait for, started a fetch at every tick for as long as the cause lasted. A fetcher that is ended from outside writes nothing, on any platform: what it found still says a fetch is due, and the supervisor starts another at its next tick.

Until the first activation record exists, nothing of the new configuration runs, and `vigil run` refuses, saying so. What the supervisor does meanwhile depends on what was in force before:

- **A local configuration was valid and in force**, and a source was then added to it (or it was replaced by a pointer file, §6.8): that configuration stays in force, exactly as while an edit is rejected (§16.3). Its jobs keep their schedules and its metrics keep flowing, the fetcher keeps trying, and `jobs.log` shows `waiting for the first fetch: the last valid configuration stays active`. A source that cannot be reached, a mistyped path for one, never stops what was running. The jobs that need the source start once it has been fetched.
- **Nothing was in force** (a host installed with a pointer file), **or a fetched configuration has been** (its activation record is lost or unreadable, or the stored configuration it names is damaged or gone, below): nothing runs, and `jobs.log` shows `waiting for the first fetch`, or, for a stored configuration that is damaged or gone, `waiting for a fetch` and which of the two it is. A local configuration from before the fetched one is never gone back to, however long ago it was valid. The settings that apply meanwhile (the log and spool directories, the instance, the tick, the tags) are those of the last valid local file: an edit of it that is rejected changes none of them.

Runs already in progress are still Vigil's in either case: each tick accounts for them, holds them to their `max_runtime` (§10.3) and lists them in `jobs.log`.

**Reconciliation.** One fetcher run:

1. In remote mode, fetches the configuration file from its source into `cache/staging/` when that source is due (§6.8). Checks each other due source for a new commit or new content. If nothing changed and every referenced script is cached and verifies, it stops: there is nothing to do.
2. Takes the candidate configuration (the local file, or the fetched one) and validates it (§16.3); a fetched file is also checked for `E_NOT_FROM_SOURCE`. An invalid candidate is rejected as a whole.
3. Lists the script references of the candidate's valid jobs, disabled jobs included, so re-enabling one never waits for a fetch.
4. Fetches each reference not already cached, verifies its `sha256` where set, and moves it into the cache. A cached entry is complete or absent, never partial: it is assembled under `staging/` and renamed into place. A copy is made in `staging/tree`, which is removed before every copy: what a copy that failed left there never goes into the entry of the source checked after it in the same fetch. Where it cannot be removed, that source fails, `cannot empty <path>`, nothing is copied into what is left, and the fetch goes on to the other sources. What cannot be removed of `staging/` as a fetch begins or ends fails nothing: the next fetch tries again. On Windows, whatever else goes wrong while one source is brought up to date (a cached script that cannot be read, a staged tree that cannot be moved, a source's state that cannot be written) fails that source, with what Windows said, and is counted for it. A reason never carries PowerShell's wrapper around what Windows said.
5. When every reference is present and verified, writes the candidate's activation record to `state/config.active` atomically (§12.3).

The supervisor reads `state/config.active` each tick. When it changes, the supervisor loads the configuration it names, validates it again and makes it active. The next runs use it.

If anything fails — a source unreachable, a timeout, a rejected login, a digest mismatch, an invalid candidate — nothing changes: the previous activation record, and every file it names, stays in force. The failure is posted (`vigil.source.failures`, §14.5), shown in `jobs.log`, and retried at the next check. A host that loses its source keeps running its last valid configuration indefinitely.

**A script too far down in the cache (Windows).** A job's script is started from where it lies in the cache, `<root>\cache\<source>\<entry>\<file>`, and Windows starts a batch file, and `powershell.exe` a script, from a path of 259 characters at most. A job whose script would lie further down is refused by the fetch, on both PowerShell editions, like one whose file is not in its source: `source.<name>: <file> cannot be started from the cache: its path there is <n> characters long, and on Windows a job's script is started from 259 at most`, counted with `reason=invalid`. The length is that of the path as it is written, or with a short name in the root's own path written out (`C:\Users\RUNNER~1\...`) where that is longer, which is the path Windows PowerShell goes by. Before 1.5.13 Windows PowerShell did not find such a file and said `not found` of one that was there, while PowerShell 7 let the fetch through, and the job's runs then failed unless its runner takes such a path itself, as `pwsh.exe` does. The refusal is the same whatever the runner, so that a configuration is taken or refused alike on every host. A shorter path in the source, or a root nearer the top of the disk, is the remedy. A job's local script, of no source, is held to the same 259 characters: `vigil run`, the supervisor's runs and pre-flight refuse one further down alike on both editions, `<path> cannot be started: its path is <n> characters long, and on Windows a job's script is started from 259 at most`. Windows PowerShell said `file not found` of it, and pre-flight failed; PowerShell 7 said `could not start`, and pre-flight passed. A configuration file from a source is not started, and is read at any length: Windows PowerShell said `not found` of one more than 260 characters down in the cache, where PowerShell 7 read it.

**Activation record.** Names the configuration file and every cached script of the active configuration, each with its digest, and the configuration revision. The revision is the first 12 hex digits of a SHA-256 over those names and digests. Two hosts with the same revision run the same configuration and the same script content. The record survives restarts, so a host that restarts while its source is unreachable starts with its last valid configuration. Purely local configurations have a revision too: the first 12 hex digits of the SHA-256 of `config <digest of the file>` and a newline.

```ini
[active]
schema_version = 1
revision       = 3f2a9c0d41b7
config         = 9e1c...(64 hex digits; the file is state/configs/<digest>.config)
origin         = source.central hosts/db01.config
script         = scripts 4b8e2f...(the commit) 7d02a1...(the file's sha256) checks/disk_usage.sh
activated_epoch = 1793526428
```

The revision is computed over the lines `config <digest>` and, for each script in the order the jobs name them, `script <source> <file> <digest>`, each ending in a newline. The configuration itself is kept in `state/`, not in the cache, so deleting the cache never loses it.

**Stored configuration.** The copy in `state/configs/` is the candidate byte for byte, and its name is the SHA-256 of its content. It is checked against its name, never trusted by it: whenever the activation record is read, and by every worker before it uses the copy its launch record names, since the supervisor holds the configuration in memory while each worker reads the file. A copy that does not match, as a power cut can leave a file just written (§24), is not loaded, and no run is made from it: a worker handed one ends without claiming its launch (§11.3), and says why. The supervisor also looks at the copy in force at every tick, by its content, so one damaged after it was loaded is found at the next tick, not at the next fetch. The record of such a copy, or of one that is gone, is as unusable as a lost one: nothing of it runs, `jobs.log` shows `waiting for a fetch: the stored configuration is damaged (its content does not match its name)` (or `is missing`), the supervisor's log names the copy and says which, once, `vigil run` refuses and says the same, pre-flight fails with it, and a fetch is made at once, not at a source's next check. Meanwhile the supervisor looks at the copy again at every tick, and loads it at the first one that finds it whole. The fetcher checks its candidate's copy the same way and writes it again when it does not match or is gone; when the activation record names that copy, it writes the record again too, with a new `activated_epoch` and nothing else changed, whatever becomes of the rest of that fetch. If the source holds another configuration by then, that one is activated as usual, once it is valid and fetched.

A job pinned by `sha256` whose source now holds other content keeps its last verified copy: the fetcher logs that it no longer matches, and the record keeps naming that copy (§6.9). A `git` source whose `ref` is a branch is logged as unpinned (`W_SCRIPT_UNPINNED`) in the fetcher's log whenever it moves. A `git` source whose tag has moved keeps the commit the tag named before, and logs `W_TAG_MOVED`, with both commits, at every check until its `ref` changes; if that commit is no longer in the mirror or the cache, the fetch fails and says so.

**Running jobs.** A run executes the cached copy named when it was launched, recorded in its launch record and state. Activating a new revision never touches a running run or its files.

**Cache.** `cache/` belongs to Vigil, and deleting it is safe: it is refetched, and the jobs whose scripts are missing show as `FILE MISSING` until it returns. The fetcher removes cache entries that are named neither by the active nor the previous activation record, and the whole cache of a source the configuration no longer names; the previous record's entries are kept so a rollback in the source needs no fetch. Nothing is removed while any run is in progress, since a run may be using it: what is left then goes at a later fetch. A token marked concluded is no run in progress (§4.3): a program a job left running does not hold the cache. A source the configuration no longer names is forgotten cache first: its state, which is all that still names it, is deleted only once its cache has gone. A cache that cannot be removed whole at that moment (on Windows a file of it held open) is said in the fetcher's log (`WARN source.<name>: no longer in the configuration, but its cache could not be removed (<reason>); the next fetch tries again`) and does not fail the fetch. Nothing of it is removed then, and it is tried again at every fetch, for as long as the cause lasts: whatever the fetcher removes from the cache, a source's whole cache or an entry nothing names, it first moves into `staging/`, and removes there, so that it is gone whole or stays whole. Removed where it lay, a tree of which a file was held stayed as a folder without the rest, and was taken for the whole entry when its source held that content again: its scripts were `not found` at every fetch, until the cache was removed by hand. A source is what has a state in `state/sources/`, or a directory in `cache/`: one whose state is gone is forgotten like the others. Until then the source's state stays to name it, without the time of its last successful check, so that no `vigil.source.check_age` is reported for a source that is no longer checked (§14.5).

**Local again.** When the configuration names no source any more and is no pointer file, nothing is fetched or activated, and what fetching left is cleared away. The supervisor deletes `config.active` and `config.previous` as it loads the local file, and starts the fetcher, when `fetch.next` says it is due, for as long as anything is left in `state/sources/` or `cache/`. That fetcher forgets every source, cache first as above, removes the stored configurations and entries nothing names, and empties `staging/`; it leaves no `fetch.next` once nothing is left, and five minutes on while something is. Not while a run is in progress, which may be running from the cache: it comes back in five minutes then. Before, nothing cleared any of it: the last source taken out left its cache and its state for good, and a source added again later brought back the configuration last fetched, however old, until its first fetch, where the local one that was in force should have stayed (above).

**Per type:**

| Type | How it is fetched |
| --- | --- |
| `git` | `git fetch` of the needed refs into a bare mirror (`cache/<source>/repo.git`), then `git archive` of the commit into `cache/<source>/<commit>/`. Nothing is checked out in the mirror, so no repository hook, filter or submodule ever runs. A tree containing a symbolic link that points outside it is rejected. Credentials come from the service account's Git credential helper or SSH key; Vigil never passes a token on a command line or in a URL. |
| `https` | `curl` on Linux and macOS, with the authentication header passed on stdin (`curl -K -`); .NET's `HttpWebRequest` on Windows. Certificate verification is never disabled, and redirects are not followed, so none can lead to plain HTTP. A script is fetched once: its `sha256` names it, and a cached copy that verifies is never fetched again. |
| `sftp` | The OpenSSH `sftp` client in batch mode with `BatchMode=yes` and `StrictHostKeyChecking=yes`: the server's host key must already be in the service account's `known_hosts`, so a first connection can never silently trust an impostor. Like `https`, a script is fetched once. |
| `local` | A copy of the directory (`cp -RL`; `robocopy` on Windows), so a job never runs a file directly from a share that may change or disappear under it. Symbolic links are followed, the directory's own included, and the copy holds what they point to: a link out of the directory is a snapshot like any file, covered by the entry's digest and by a job's `sha256`, and a link moved to another target is a change like any other. A link that points nowhere fails the fetch, which names it. So does a link back into its own tree: on Windows `robocopy` follows it until Windows refuses to resolve the path, 64 directories down, and what it had copied by then is removed like anything left in `cache/staging`, however deep. Of a line too long to keep whole, the reason keeps both ends (its first 80 characters and its last 115), so the link is named however long the path to it, as long as its own name and what follows it fit in that end. Every file of the copy is in the entry's digest, however long its path and whatever its name holds: one with a newline in its name is one file (Linux and macOS, where a name may hold one). And what the fetcher made, it can move and remove: a copy has the depth of its source and the permissions of its files and directories, so its own directory is made writable for its owner before it is moved into the cache, and a tree that holds what cannot be written to (or is read-only, on Windows) is made removable first, in `cache/staging`, in the cache, when a source is forgotten, and by `vigil uninstall`. A link is never followed for that: what one points to is left as it is. |

On Windows, `git archive` writes a zip file, which .NET unpacks. Every fetch is bounded by the source's `timeout`, and the fetcher ends the process tree it started at that limit; a fetched configuration file larger than 1 MiB is rejected. A script may be any size, as a local one may. Git is never allowed to stop and ask for a credential.

### 16.6 Editing the Configuration

`vigil config` edits `config/vigil.config` as `crontab -e` edits a crontab: the change is checked before it goes live, not after.

1. A copy of the file opens in `$VISUAL`, else `$EDITOR`, else `vi` (on Windows, Notepad). The copy is kept in a private folder beside the configuration. The editor setting may carry arguments, such as `code --wait`; a setting that is the path of a program is used whole, so `C:\Program Files\...` needs no quotes.
2. When the editor exits with a failure, or the copy is unchanged, nothing is changed.
3. The copy is parsed and validated exactly as the supervisor would (§16.3). When anything in it is `ERROR` or `INVALID`, it is not saved and the report is shown in file order with line numbers. At a terminal, `Edit again? [Y/n]` reopens the same copy, and no discards it; otherwise the command exits 1. An `INVALID` job is refused here, though the supervisor would only skip it, because a job that silently stops running is the mistake this command exists to catch. Warnings are shown and do not stop the save.
4. The copy replaces the configuration in one rename, keeping its permissions, so the supervisor never reads half a file. It is used from the next tick (§16.1).
5. When the configuration changed while it was being edited, it is left as it is, and the edited copy is kept as `config/vigil.config.edited`.

Exit codes: 0 saved or nothing to save, 1 nothing saved.

It refuses, changing nothing:

- **No configuration:** `vigil init` writes one.
- **A configuration it cannot write:** in system mode the file belongs to root (Administrators on Windows), so it is `sudo vigil config` or an elevated prompt.
- **A pointer file** (§6.8): the configuration lives in its source, which it names. The pointer itself is edited with any editor. A configuration that only fetches scripts from sources is edited as usual.

Only the checks that read nothing but the file run here. Pre-flight's others, on programs, folders and backends, stay in `vigil precheck` (§16.4), so a typo check never waits on the network.

### 16.7 How Well Vigil Runs (doctor)

`vigil doctor` says what Vigil costs on this machine, and whether the machine slows it down. `precheck` (§16.4) checks that runs *can* work; `doctor` checks how well they *do*. It reads only: it changes nothing, fixes nothing and never recommends weakening a protection. `vigil doctor --fix`, below, is the one thing that fixes. Each line says what it found and, where it applies, what the operator can do.

- **What Vigil's runs cost.** Every run that ended in the last hour, from its job log's `run end` line (§13.1), Vigil's own workers included: per job, the runs, the CPU they used in all and per run (`cpu_seconds`, §12.2), and the time per run (`in <n>s`: from the worker's start of the run to its end, so not the shell's own start). From these, how many cores Vigil's runs keep busy: the hour's CPU over 3600 s. Each run's own figure is added up, never the last run's multiplied, since runs of the same job can cost twice as much as each other. `ok` up to a quarter of one core, a `note` above that, a `WARN` above half of one. A run whose line has no CPU (it ended before Vigil recorded it) is counted with none, with a `note`. The supervisor's own CPU is not a run's and is not counted, and neither are runs still running or runs whose worker crashed, which have no `run end` line. A log file it cannot read is named, with a `WARN`, never left out silently; logs are read shared, so a run can always append its lines while doctor reads (backlog 54). When the supervisor started less than an hour ago (its log says when), a `note` says so: the figures are those minutes of runs, over a full hour.
- **How fast a shell starts.** The median of three bare starts of the shell Vigil runs on (`bash`; `powershell.exe` or `pwsh`), and of each shell a job's runner names (`bash`, `sh`, `dash`, `zsh`, `ksh`; `powershell`, `pwsh`, `cmd`): CPU and wall time. Every run starts one. A `WARN` above 1 s. A bash older than 5.0 has no clock finer than a second, so there only CPU is shown and the `WARN` applies to it.
- **Who can change what Vigil runs.** Whoever can write to Vigil's folders can change what it runs, as the account it runs as. So the root's own folder, and `app/`, `vendor/`, `packs/`, `scripts/` and `config/` with everything in them, are checked for anyone but their owner being able to write them: on Linux and macOS, a file or folder writable by anyone, or by a group other than its owner's own (a group named as its owner, which Fedora gives each user, is the owner's); on Windows, an access rule that lets Everyone, Authenticated Users, Users, Interactive, Guests or Domain Users write, modify or create in it. The installers set these up so; this finds them changed since. A `WARN` with how many, the first five (`<path>: anyone`, `<path>: group staff`, `<path>: BUILTIN\Users`) and how many more; else `ok`. A folder this account cannot look into is a `note` naming it, never taken for one that is fine. Every file and folder is looked at, wherever it is and whatever it is called: on Windows by a path that is taken at any length (Windows PowerShell leaves out, by a plain one, what is in a folder past 260 characters), on Linux and macOS a file with a newline in its name too, shown on one line with a `?` for the newline.
- **Windows only:**
  - **.NET's native images (NGEN).** Whether Windows PowerShell starts with them (`System.Management.Automation.ni.dll` loaded). Without them every start compiles .NET itself: a `WARN`, with the command to run from an elevated prompt (`ngen.exe executeQueuedItems`, in both Framework folders). `precheck` gives the same finding as a `note`, never a failure. So that it is seen without anyone asking, the supervisor logs it as a `WARN` when it starts, and `vigil status` says it on stderr, once (not with `--watch`). The images go missing on their own: a .NET update through Windows Update discards them and queues new ones (`ngen.exe update /queue /delay`) for when the machine is idle, which a machine kept busy by its runs may never be.
  - **Defender.** Whether real-time protection is on, and whether an exclusion covers Vigil's root: a `note` only. Exclusions are shown only to administrators, and over SSH its status may not be readable; then it says so.
  - **PowerShell's logging policies.** Script block logging, module logging and transcription, for Windows PowerShell and PowerShell 7: a `note` naming each one set, since each makes every script a run executes cost more.

```text
What Vigil's runs cost in the last hour
  job                        runs        CPU    CPU/run   time/run
  vigil_sender                360   432.00 s     1.20 s      0.8 s
  base_cpu                     60   150.60 s     2.51 s      2.4 s
  base_services                60   142.20 s     2.37 s      2.1 s
  ok    Vigil's runs keep 0.20 of a core busy

Starting a shell (median of 3)
  ok    powershell.exe: 0.30 CPU s, 0.34 s

Who can change what Vigil runs
  ok    only their owners, SYSTEM and Administrators can change app, vendor, packs, scripts and config

Windows
  ok    .NET native images: Windows PowerShell loads them
  note  Defender: real-time protection is on and scans each script a run loads; no exclusion covers C:\ProgramData\Vigil
  ok    PowerShell logging policies: none set

doctor: no warnings
```

- Exit code 0, or 1 when any line is `WARN`.
- **What this account cannot read is never missing** (§18.5): a configuration or a log folder it may not read is a `WARN` naming it, and the checks that need none of them still run. Run it as the service account, or from an elevated prompt for a system install, to see what the service costs.

**`vigil doctor --fix [--yes]`** carries out the fixes doctor knows to be safe, those that use the platform's own tool, change nothing else and can be run again harmlessly. Today there is one, on Windows: building .NET's native images. When Windows PowerShell already loads them it says there is nothing to fix. Otherwise it names the commands it will run (`ngen.exe executeQueuedItems` in `Framework64` and `Framework`, each that exists) and that they can take minutes at full CPU, then:

- without an elevated prompt it says so, and changes nothing;
- it asks before running them, and with `--yes` does not; away from a console without `--yes` it says how to confirm, and changes nothing;
- it measures a Windows PowerShell start (median of 3) before and after, runs each with a line every 30 seconds while it is still going, shows its last lines and exit code, and ends with what doctor finds then.

It exits 0 when there was nothing to fix or every command ran and exited 0, 1 otherwise. It is never run by the supervisor or the installers, though both could: minutes at full CPU at a time nobody chose is a surprise. The installer says so when the images are missing, and names `vigil doctor --fix`. On Linux and macOS it says there is nothing to fix, and exits 0.

---

## 17. Security

- **Least privilege:** Vigil runs as an ordinary user in user mode. Jobs run with Vigil's identity; Vigil never elevates.
- **Secrets by reference:** credentials are `env:`, `secret:` or `store:` references only, never values (§6.5). Vigil's own secret store is owner-only, and encrypted with DPAPI on Windows.
- **No secrets on command lines** constructed by Vigil.
- **Script trust:** jobs run with Vigil's permissions. Vigil is not a sandbox; untrusted scripts need OS-level isolation.
- **Sources are trusted code paths:** a configuration source decides what runs on every host that uses it, so it deserves the same review and access control as production code. Vigil relies on the organisation's own controls there (repository permissions, reviews, protected branches, file server access) rather than reproducing them. Vigil adds pinning (§6.9), digest verification, last-known-good fallback, and the rule that fetched configuration can never change where configuration comes from (§6.8).
- **No insecure transports:** `https` only, with certificate verification; `sftp` only with a known host key. Plain HTTP and FTP are not supported.
- **File permissions:** configuration, state, spool and the install directory must not be writable by untrusted users. Install sets owner-only permissions where the OS allows.
- **No remote control:** Vigil exposes no network listener.
- **Release signing:** a tagged release is built and signed by `.github/workflows/release.yml`, as a draft, with a key held only as a GitHub Actions secret and created by `tools/release/new-key.sh`, so it never exists on a developer's disk. Self-update refuses a release that key did not sign (§18.7), wherever it comes from, so releases kept on a copy of their own (`release_url`) are as safe as GitHub's.
- **Script signing:** Windows releases are not Authenticode-signed yet (backlog 12), so a host whose execution policy is `AllSigned` cannot run them; `RemoteSigned` and below can, once the installer has cleared the downloaded-from-the-internet mark (§18.7).

---

## 18. Service Management

### 18.1 Install Modes

| OS | User mode (no admin) | System mode (admin) |
| --- | --- | --- |
| Windows | Per-user Run registry entry (`HKCU\Software\Microsoft\Windows\CurrentVersion\Run`) starting the supervisor hidden at logon | NSSM service running as LocalSystem |
| Linux | `systemd --user` unit | system unit in `/etc/systemd/system`, running as a dedicated `vigil` user |
| macOS | launchd LaunchAgent | launchd LaunchDaemon |

User mode generally runs only while the user is logged in. Unattended operation needs:

- Linux: lingering (`loginctl enable-linger`), which may need admin once depending on distribution policy.
- macOS: a LaunchDaemon (admin).
- Windows: system mode. Registering any Windows service requires admin. Windows user mode starts at logon only and has **no automatic restart** if the supervisor crashes; it is intended for trying Vigil out and for workstations, and the docs say so.

The docs state plainly that unattended server monitoring realistically needs one admin action at install time. After that the supervisor may run as an unprivileged account.

Windows Task Scheduler and cron are not used, even as launchers.

### 18.2 NSSM

NSSM (public domain) is vendored in `vendor/nssm/` as the 2.24-101 pre-release build, 64-bit and 32-bit, with a NOTICE giving its source and SHA-256 hashes. 2.24 is not used: it fails to start services on Windows 10 Creators Update and later. NSSM is unmaintained upstream; this is stated in the docs.

### 18.3 Workers Survive Service Stop

Each service manager is configured so stopping the service stops only the supervisor:

| Manager | Setting |
| --- | --- |
| NSSM | Do not kill the process tree on stop (verified against the vendored build) |
| systemd | `KillMode=process` |
| launchd | `AbandonProcessGroup = true` |

### 18.4 Service Behaviour

- Start automatically.
- Restart on failure with throttling (to avoid restart storms from a bad deploy). Not available in Windows user mode (§18.1).
- Graceful stop (§10.4).
- Capture supervisor stdout/stderr (NSSM append mode, journald, launchd log paths).

### 18.5 Operator Commands

| Command | Purpose |
| --- | --- |
| `init` | Onboarding (§19). |
| `precheck [<job>]` | Pre-flight checks (§16.4); with a job, also its effective settings (§6.6). |
| `doctor` | How well Vigil runs here (§16.7): what its runs cost, how fast a shell starts, who besides their owners can change the files it runs, and on Windows .NET's native images, Defender and PowerShell's logging policies. Changes nothing; exits 1 on any `WARN`. |
| `config` | Edit the configuration in `$VISUAL` / `$EDITOR`, saved only when valid (§16.6). |
| `service install [--user \| --system] [--account <name>] [--host powershell \| pwsh] [--no-start]` / `service remove` | Register or unregister the service without touching files (for example to switch mode). `--account` is Linux and macOS only, `--host` Windows only. See §18.9. |
| `start` / `stop` / `restart` | Service control. Stop leaves workers running. |
| `status` | Print the service's state (`service: active, pid <n> (<manager>, <mode> mode)`, `inactive` or `not registered`), then `jobs.log`. When this account cannot read the root, the log folders or `jobs.log` (a system install on Windows is closed to all but SYSTEM and Administrators), it says which, and how to run it instead, and exits 1: it never reports a `jobs.log` it cannot see as not written yet. `--watch` prints the same again every 2 seconds until Ctrl+C, each frame headed `every 2 s, Ctrl+C to stop: <UTC time>` and, at a terminal, on a cleared screen. It changes nothing about when `jobs.log` is written (once a tick), shows no update notice, and stops at the first frame this account cannot read, exiting 1. |
| `supervise [--once]` | The supervisor itself (§4.1), as the service manager runs it: ticks until stopped (TERM or INT on Linux/macOS, stopping the process on Windows), or a single tick with `--once`. Running workers are never stopped with it. Refuses to start while another supervisor owns the state directory, or when the configuration is invalid and no earlier valid one exists. |
| `run <job>` | Run one job once now, in the foreground, for testing: launched, claimed and recorded exactly as the supervisor would. Exits 0 succeeded, 1 warning, 2 failed, 3 unknown, 4 not run (another run may be in progress, the job is unknown or invalid, or the configuration has errors). |
| `resolve <job>` | Confirm that an uncertain run is over so the job can be scheduled again (§11.4). Never kills anything; the supervisor concludes the run at its next tick. Exits 1 when the job is not held. |
| `secret set <NAME>` / `secret list` / `secret delete <NAME>` | Manage Vigil's secret store (§6.5.2). `set` prompts without echo, or reads `--stdin`; `list` shows names and change times, never values. |
| `uninstall` | Remove Vigil completely (§18.8). |
| `version [--supervisor]` / `about` | The installed version, or with `--supervisor` the version the running supervisor is on (exit 1 when none runs); `about` says what Vigil is and where it runs. |
| `self update [--check] [--version <version>]` | Update Vigil (§18.7). |
| `pack ...` | Install, enable and update packs (§18.10). |

**What this account cannot read is never missing.** A system install is closed to other accounts, and inside it everything looks absent to them. So before a command concludes that the configuration, a secret, a script, the packs or the secret store is not there, it checks whether this account may look: if not, it names the first file or folder it cannot read, says how to run it instead, and exits 1. `config`, `init`, `pack enable`, `pack list`, `secret list`, `secret delete`, `status`, `pack update`, `doctor` and `precheck` (a script, a secret) all do. `self update` and its notice do too: a configuration this account cannot read may name a copy of the releases (§18.7), so GitHub is not asked instead. `--check` refuses, the notice skips its check, and a plain `self update` goes straight to the `--update-by` rule or the `-UpdateBy` task, which reads the configuration as root or SYSTEM.

### 18.6 Install Locations

Everything is installed under one root (layout in §12.1):

| Platform | User mode | System mode |
| --- | --- | --- |
| Linux | `~/.local/share/vigil` | `/opt/vigil` |
| macOS | `~/.local/share/vigil` | `/opt/vigil` |
| Windows | `%LOCALAPPDATA%\Vigil` | `C:\ProgramData\Vigil` |

Outside the root, Vigil creates only:

- The service registration: the systemd unit, the launchd plist, the NSSM service, or the Windows Run entry.
- The `vigil` command: a link in `~/.local/bin` (user mode) or `/usr/local/bin` (system mode) on Linux/macOS; on Windows the root's `app\bin` folder is added to the user's or machine's `PATH`.

`--prefix <path>` installs to a custom root.

**Where the root comes from.** Every command takes it from `--root` (`-Root`), else the `VIGIL_ROOT` environment variable, else the root a package names (below), else the folder that contains `app/`. The service registration and the supervisor's workers always pass `--root`.

**A packaged program.** A package (`.deb`, `.rpm`, Homebrew, Scoop, MacPorts) installs the program where its package manager keeps programs, owned by it and read-only, and the root elsewhere. Its build writes `app/PACKAGED`, which Vigil itself never writes, as `key = value` lines:

```ini
manager = dnf
upgrade = sudo dnf install ./vigil-<version>-1.noarch.rpm, from the releases page
root    = /opt/vigil
service = sudo systemctl enable --now vigil
```

- `root` is the root this program uses when no `--root` or `VIGIL_ROOT` is given. It need not exist yet: `vigil init` makes it.
- `service`, when the package runs the service itself, is how to start it: `vigil service install` is refused with it, since a registration of Vigil's own would name a program path the next upgrade replaces. Without it (Scoop) `vigil service install` works as for the install script.
- `vigil self update` is refused with the package manager's `upgrade` command, exit 1, before anything is downloaded, whatever the configuration's `version` says; a configured version (§18.11) fails the same way, with that reason. `--check` and the update notice name that command instead of `vigil self update`.
- `vigil uninstall` is refused, and says to remove the package with its package manager, which stops the service and keeps the root.
- `vigil init` puts the base pack the package carries beside `app/` into the root's `packs/` (§18.10); other packs are installed with `vigil pack install`.
- `vigil about` shows the program's folder and its package manager.
- Nothing else differs: the root's layout (§12.1) and every other command are the same. A package that registers the service itself does so with the platform's own definition (below), and `vigil status`, `start`, `stop` and `restart` work on it.

**The `.deb` and `.rpm`.** Built from the release's `.tar.gz` with nfpm (`tools/release/linux-packages.sh`, `packaging/linux/`), for every distribution with systemd: `vigil_<version>-1_all.deb` and `vigil-<version>-1.noarch.rpm`, on the release page and in `SHA256SUMS`.

| Path | What | Whose |
| --- | --- | --- |
| `/usr/lib/vigil/app/` | the program, with `PACKAGED` naming `/opt/vigil` | the package |
| `/usr/lib/vigil/packs/` | the base pack, Linux's scripts | the package |
| `/usr/bin/vigil` | a link to `/usr/lib/vigil/app/vigil` | the package |
| `/usr/lib/systemd/system/vigil.service` | the service, as the `vigil` account | the package |
| `/opt/vigil` | the root, the same as the install script's | never the package's |

- **Installing** creates the `vigil` account and the root's folders, as `vigil service install --system` does, and when there is no configuration runs `vigil init` with the defaults it takes on Enter (the host name, metrics to a file, the base pack). An existing configuration is never touched.
- **The service** follows each distribution: the `.deb` starts it once pre-flight passes as `vigil`; the `.rpm` leaves it off, as Fedora and RHEL do with a new service (`sudo systemctl enable --now vigil`). An upgrade stops a running service before any file changes and starts it after, so the supervisor never reloads (§18.7) into half a version; running jobs carry on (§18.3). `vigil service install` and `remove` refuse the package's unit and name the `systemctl` command.
- **Removing** stops and disables the service and keeps `/opt/vigil` and the `vigil` account. Purging the `.deb` removes `/opt/vigil`.
- **The root stays `/opt/vigil`,** where the install script puts it, so one path holds on every Linux machine whichever way Vigil came, and moving from the install script to the package keeps the configuration, scripts and packs where they are. Distributions keep `/opt` for software outside them, which these packages are; an official distribution package would use `/var/lib/vigil`.
- **Moving from the install script:** the package finds that install's unit in `/etc/systemd/system`, which would run the old program in its place, leaves the service alone and prints the three commands that finish the move: `sudo /opt/vigil/app/vigil service remove`, `sudo rm -rf /opt/vigil/app /opt/vigil/vendor /usr/local/bin/vigil /etc/sudoers.d/vigil`, `sudo systemctl enable --now vigil`.
- **Without systemd** (a container), the program and the root are installed and nothing is started; `vigil supervise` runs it.

**Homebrew** (macOS and Linux): the formula in the `godspeedhq/vigil` tap (`brew install godspeedhq/vigil/vigil`), written for each release from `packaging/homebrew/vigil.rb.in` by `tools/release/tap-bucket.sh`, with the `.tar.gz`'s hash from the signed `SHA256SUMS`.

- The program is in the formula's `libexec/`; `bin/vigil` runs it through Homebrew's `opt/` link, not the version's own folder, so an upgrade, which switches `opt/` in one step, is picked up by a running supervisor as a new version (§18.7) before the old folder is removed.
- The root is `$(brew --prefix)/var/vigil`, made at install with `vigil init`'s defaults when it has no configuration. Removing the formula keeps it.
- `brew services start vigil` runs the supervisor as the user, at every login (`sudo brew services start vigil`: as root, at boot). Vigil finds that registration (`homebrew.mxcl.vigil` with launchd, `homebrew.vigil` with systemd): `vigil status`, `start`, `stop` and `restart` work on it, and `vigil service install` and `remove` name the `brew services` command instead. Homebrew's service definition cannot keep a job running past a stop (§18.3), so `brew services stop` and `restart` end running jobs; an upgrade does not stop the service.

**Scoop** (Windows): the manifest in the `godspeedhq/scoop-vigil` bucket (`scoop bucket add vigil https://github.com/godspeedhq/scoop-vigil`, `scoop install vigil`), written from `packaging/scoop/vigil.json.in` the same way, with the `.zip`'s hash.

- The program is Scoop's `apps\vigil\<version>`, run through `apps\vigil\current`, which an update switches to the new version; the command is a Scoop shim for `app\bin\vigil.cmd`.
- The root is Scoop's persist folder, `~\scoop\persist\vigil`, which an update and `scoop uninstall` keep and `scoop uninstall -p` removes. It is made at install with `vigil init`'s defaults when it has no configuration.
- Scoop installs commands for one user and runs no services, so its `PACKAGED` names none: `vigil service install --user` starts Vigil at every logon, from `current`, and a running supervisor reloads onto an update's version. `scoop uninstall` removes that Run entry.

Rationale:

- **One root over OS conventions.** Splitting across `/etc`, `/var/lib` and `/var/log` is more conventional on Linux, but one root makes uninstall a single delete and lets an operator find everything.
- **macOS user mode uses `~/.local/share/vigil`, not `~/Library/Application Support/Vigil`,** because a space in the root path breaks carelessly written job scripts.
- **SELinux:** on Fedora/RHEL with SELinux enforcing, a system-mode service cannot execute scripts from a home directory; system mode therefore always uses `/opt/vigil`, and pre-flight warns when SELinux is enforcing.

### 18.7 Installer

One-line installers, in the style of rustup, published with every release:

```text
Linux / macOS:  curl -fsSL https://github.com/godspeedhq/vigil/releases/latest/download/install.sh | sh
Windows:        irm https://github.com/godspeedhq/vigil/releases/latest/download/install.ps1 | iex
```

The installer:

1. Runs pre-flight checks for Vigil's prerequisites (§5.1) and stops before changing anything if one is missing.
2. Downloads a versioned release archive from GitHub Releases and verifies its SHA-256 (`sha256sum`, `shasum -a 256` or `Get-FileHash`) against the release's `SHA256SUMS` before using it. A mismatch, or an archive with no checksum, changes nothing. When there is a release key to check with, `SHA256SUMS` must first carry its signature (`SHA256SUMS.sig`): the key given with `--key` (`-Key`), else, on an upgrade, the `app/release-key.pem` of the version installed. The signature is then required, not checked only when present: whoever can replace an archive on a share can remove a signature beside it. A fresh install without `--key` has no key, and relies on GitHub and HTTPS.
3. Unpacks it into the root (§18.6). On upgrade, only `app/` and `vendor/` are replaced, each swapped whole (`app.old` is removed after), so a process still running the old one keeps reading intact files; `config/` and `scripts/` are never touched. A running supervisor that can hot reload replaces itself and the service is not touched; one from before hot reload is stopped first and started again after.
4. Puts the `vigil` command on the `PATH` (§18.6). On Windows that is `app\bin`, which holds only `vigil.cmd`: it runs `vigil.ps1` from cmd.exe and PowerShell alike, with the execution policy bypassed for that one process, so `vigil` works where the policy refuses scripts (the default on Windows 10 and 11) without the policy being changed. An earlier install's `app\` entry is moved to `app\bin`.
5. Runs `vigil init` on a fresh install (§19).
6. Registers the service for the chosen mode (§18.9). When pre-flight fails, Vigil stays installed but not registered, and the installer says what to fix and the command to run after.

Details:

- Every prompt has a flag equivalent (`sh -s -- --system --backend datadog`; `& ([scriptblock]::Create((irm .../install.ps1))) -System -Backend datadog`), so the installer runs unattended from deployment tooling. When piped, prompts read from `/dev/tty`, because standard input is the script itself.
- `install.sh` is POSIX `sh`, since it is what `| sh` runs (dash on Debian and Ubuntu); Vigil itself then runs on bash.
- Windows: the documented one-liner first enables TLS 1.2, which PowerShell 5.1 on older servers may not use by default. After verifying the hash, the installer removes the downloaded-from-the-internet mark from Vigil's files so a RemoteSigned execution policy does not block them; releases are not Authenticode-signed yet, so `AllSigned` blocks them (§17). Under `iex` the installer runs in the caller's own session, so it never calls `exit` (a failure throws) and restores the preferences it changes. `-ShellHost powershell | pwsh` chooses the service's host (§18.9).
- A version can be pinned (`--version 1.2.0`); the default is the latest release. The installers, `vigil self update` and its daily check find it where GitHub redirects `/releases/latest`, and, only when that page fails, from the GitHub API, which allows an address 60 requests an hour: too few for a fleet behind one to use first, enough to fall back on. From a `release_url` or `release_path` (below), it is the one line of `releases/latest/VERSION`.

Release assets, built by `tools/release/package.sh <version>`: `vigil-<version>.tar.gz` (Linux, macOS), `vigil-<version>.zip` (Windows), each holding one folder `vigil-<version>/` with `app/` (including `app/VERSION`), `vendor/`, `packs/base/`, both installers, `LICENSE` and `README.md`; `install.sh` and `install.ps1` on their own; every pack (`vigil-packs-<version>-linux.tar.gz`, `-macos.tar.gz`, `-windows.zip`, for Vigil 1.0's `vigil pack update`, until 2.0) and the `.deb` and `.rpm` (§18.6, §18.10); and `SHA256SUMS` covering every one of them, signed in `SHA256SUMS.sig`.

**Self-update.** `vigil self update` upgrades an install to the latest release, or to `--version <version>`, older included; `--check` only says whether there is a newer one, and `vigil version` shows what is installed. There is one path that replaces Vigil: self-update downloads the installer of the release it is going to, checks it against that release's `SHA256SUMS`, and runs it with `--upgrade` (`-Upgrade`), which replaces `app/` and `vendor/` as above and does nothing else: no `vigil init`, no `PATH` change, and a service is never registered.

**Hot reload.** The service is not stopped. Workers start fresh for each run, so only the supervisor is long-lived, and it checks `app/VERSION` every few seconds. When it changes, the supervisor finishes its tick, releases its lock and becomes the new version in the same process: `exec` on Linux and macOS, the new `vigil.ps1` run in place on Windows. The process id stays the same, so the service manager sees nothing and no right to control a service is needed. It records the version it started as in `state/supervisor.version`, and the installer waits up to 30 seconds for that, or restores the old version, which the supervisor reloads in turn. A supervisor from before hot reload is stopped and started instead.

Replacing `app/` itself still needs write access to it, so a system install needs `sudo` or an elevated prompt. On Linux and macOS that can be granted once: `install.sh --system --update-by <user or %group>` writes `/etc/sudoers.d/vigil`, a rule for two commands with no other arguments, `<root>/app/vigil self update` and `<root>/app/vigil self update --from-config`, and that account can then run `vigil self update` as itself. The first reaches the latest release; the second, which the `vigil_update` worker uses, the release the configuration names (§18.11), read by root from the configuration itself. `--version` is not part of the rule, so nobody can choose a release on the command line. Uninstall removes the rule. It runs a release's installer as root on an ordinary account's request, which is why self-update checks the release's signature first.

On Windows the same grant is `install.ps1 -System -UpdateBy <account or group>`. It registers a scheduled task, `Vigil Update`, that runs as SYSTEM and always runs `self update --task` for this root (which goes to the release the configuration names when it names one, §18.11, and to the latest otherwise), and gives that account the right to read and run the task and nothing else over it. `vigil self update` finds the task when it cannot write to the root, starts it, and shows what it writes to `update\output`; with `--version` it does not, so nobody can choose an older release. The root is locked to SYSTEM and Administrators first, with or without a service, and the account gets read access to `app\`, to run `vigil` at all, and to `update\`, and no other; `app\` keeps that access through each update. The task's temporary files stay under `update\`, not the machine's temporary folder, where any account can create files. Uninstall removes the task.

- The new files are copied in before anything is stopped, so a full disk changes nothing.
- The old version is removed only once the new one has answered `vigil version` and, if the service was running, the supervisor has come up as the new version. Otherwise the old version is put back, and the command fails saying so.
- `config/`, `scripts/`, `state/`, `spool/`, `cache/` and `logs/` are never touched, so everything picks up where it left off: running jobs finish under the code they started with (§18.3), and the new supervisor accounts for them from their evidence (§11.3); schedules, queued metrics, log checkpoints and the active configuration are read back from disk. Runs that `queue_one` holds are kept in `state/pending`, because a job's cursor has already moved past them.
- `state/format` holds one number for everything Vigil keeps under `state/` and `spool/`, cursors and checkpoints included; an install without it is format 1. A format change is a numbered script in `app/migrations`, `N.sh` and `N.ps1`, which moves the data from `N-1` to `N` and is given the state, spool and log directories; the highest `N` is the format that version writes. The supervisor runs them in order under its lock, the number moving after each, so a failed step is the one retried. Runs in progress finish under the code they started with (§18.3), so a migration must leave data they can still write to, and the new version must read what they write. On a hot reload the running supervisor runs the new version's migrations before it becomes that version: if they fail it logs why and carries on, and the installer, finding no new version, puts the old one back. A version refuses to start on data of a newer format, or a `state/format` it cannot read, and `vigil precheck` reports both, so a downgrade past a format change fails instead of misreading the data.
- It runs as whoever installed Vigil, or an account given `--update-by` (`-UpdateBy`): otherwise `sudo` for a system install on Linux and macOS, an elevated prompt on Windows. It refuses a copy from the repository, and a packaged program, which its package manager updates (§18.6).
- A release is verified before anything runs: `SHA256SUMS` must carry a signature (`SHA256SUMS.sig`) from the release key, whose public half is `app/release-key.pem` of the version already installed, checked with `openssl`, or .NET on Windows. The installer and the archive must then match `SHA256SUMS`, and the archive verified is the one installed. A release with a bad or missing signature is refused, and nothing changes. So is any update when `app/release-key.pem` is missing: there is then nothing to check with. A first install has no earlier copy to hold the key, so the one-line installer relies on GitHub and HTTPS; the reviewed path passes the key with `--key`. The installer self-update runs checks the signature again, against the same installed key.
- `vigil self update` runs when an operator or their tooling runs it, and refuses while the configuration names a version (§18.11). Vigil updates itself only to a version its configuration names, never on a schedule of its own.

**Releases from a copy of their own.** `release_url` under `[vigil]` names where self-update, its `--check`, the update notices, `vigil pack update` and the version in the configuration (§18.11) find releases, in place of GitHub: for a fleet that may not reach GitHub, and keeps the releases on a mirror of its own.

```ini
[vigil]
release_url = https://artifacts.example.com/vigil
```

- **The layout is GitHub's,** so a copy is the release files as published: `<release_url>/releases/download/v<version>/<file>`. The latest release is the one line of `<release_url>/releases/latest/VERSION`, which the copy's owner writes; a fleet that names its version in the configuration never reads it.
- **Packs too.** A copy that holds packs releases (§18.10) as published, `<release_url>/releases/download/packs-<date>/<file>`, names the newest in the one line of `<release_url>/packs/latest/RELEASE`, and `vigil pack` reads them from there. A copy needs only the newest packs release's index and the archives of the versions it means to serve.
- **`https`,** or plain `http` to this machine only, as for a metrics backend (§15.3) or a log destination (§13.4.1), and never with credentials in it (`E_URL`). Certificates are checked; a company's own certificate authority goes in the system's trust store.
- **Nothing is trusted for coming from there.** A release must be signed by the release key installed here, as from GitHub, so a copy can only serve releases as they were published. And unless a version is asked for (`--version`, or the configuration's `version`), self-update never goes back: when the latest release named is older than the one installed, it says so and changes nothing. A copy that names an old release cannot move a fleet back.
- **Where.** Like `version`, it means the same in a local configuration and a fetched one, and cannot be in a pointer file. `vigil about` shows it.
- **The installers** do not read it: a machine is installed from a copy with the reviewed path, the archive and the key (`--archive`, `--key`).

**A copy that needs a login.** Most company servers (Artifactory, Nexus, GitLab) refuse anonymous reads. `release_header_name` and `release_header_value` give a header to send with every request to the `release_url`, the same pair as an `https` source's (§6.9):

```ini
[vigil]
release_url          = https://artifacts.example.com/artifactory/vigil
release_header_name  = Authorization
release_header_value = secret:VIGIL_RELEASES_AUTH
```

- **The secret holds the whole value:** `Bearer <token>` for an Artifactory or GitLab token, `Basic <base64 of user:password>` for Nexus or a web server with basic auth, or the bare key for a header such as `X-JFrog-Art-Api`. `release_header_value` is a credential (§6.5): an `env:`, `secret:` or `store:` reference, never the value itself (`E_SECRET_RAW`). `secret:` suits it best: an update runs in the service (the version in the configuration) and from a shell (`sudo vigil self update`), and an `env:` value is in only one of them. A notice's daily check run by an account that cannot read the secret finds nothing, and says nothing.
- **Sent only to the `release_url`,** never on a command line (curl reads it on stdin, `curl -K -`), and never in a message. While it is set, a redirect is not followed: curl would send the header on to whatever host it names. Artifactory serves from its own address unless it is set up to redirect to cloud storage.
- **Both or neither, and only with `release_url`** (`E_RELEASE_HEADER`). GitHub needs no login, and a `release_path` is read as the account that runs Vigil. The name is letters, digits and `-`.
- **A refusal says why:** `cannot read the latest release: https://artifacts.example.com/vigil refused the login (HTTP 401): check release_header_value`; without a header, that the copy `asks for a login`; a redirect, that it was not followed; and a secret that cannot be had is named, as for a job (`release_header_value secret:VIGIL_RELEASES_AUTH unavailable: …`). The latter is tried again, as a download that failed (§18.11).

**Releases from a folder.** `release_path` under `[vigil]` is the same, for a copy kept in a folder rather than behind a web server: a local folder, or a file share every machine can reach.

```ini
[vigil]
release_path = /mnt/releases/vigil          # Linux, macOS: a folder, or an NFS or SMB share mounted there
release_path = \\fileserver\releases\vigil  # Windows: a UNC path, or a folder such as D:\releases\vigil
```

- **The same layout as a `release_url`,** `<release_path>/releases/download/v<version>/<file>` and `<release_path>/releases/latest/VERSION`, and for packs `<release_path>/packs/latest/RELEASE`, so a folder can move behind a web server, or back, unchanged. The files are copied instead of downloaded, then checked exactly as a download is: signed by the installed release key, and matching `SHA256SUMS`. A share many people can write to still cannot pass a changed release, and self-update still never goes back unasked.
- **An absolute path** in the form of any platform (`/…`, `\\server\share\…` or `C:\…`), since one configuration may be fetched by machines of all three (`E_RELEASE_PATH` otherwise). When the release is read, a machine takes only its own form: an absolute path on Linux and macOS, a UNC path or a path on a drive on Windows.
- **`release_url` or `release_path`, not both** (`E_RELEASE_BOTH`): which one to use is not guessed. Like `release_url`, it cannot be in a pointer file, and `vigil about` shows it.
- **Read as the account that runs Vigil.** When the latest release, or the one asked for (`version =`, `--version`), cannot be read, the error names the folder and that account (`cannot read the latest release from /mnt/releases/vigil (as vigil): is it there, and readable by this account?`, `cannot read Vigil 0.6.6 from /mnt/releases/vigil (as vigil): ...`). A Windows service running as LocalSystem reaches a share as the computer's account (`DOMAIN\HOST$`), and has no mapped drive letters: use a UNC path the share lets that account read. On Linux and macOS the share must be mounted at boot. A share that does not answer can hold a read up: the update notice's check runs detached (below), so it never holds up a command.

**Update notices.** `vigil status`, `vigil version` and `vigil precheck` say on stderr when a newer release is known, at a terminal only: never in a pipe, a script or CI. They read a per-user cache, and at most once a day start a detached process to refresh it, with a 10-second limit, so a command is never delayed and a host with no way out shows nothing. The supervisor and workers never check. `VIGIL_NO_UPDATE_CHECK=1` turns it off.

Many IT teams do not allow piping a remote script into a shell. The docs therefore give an equivalent reviewed path: download the release archive, `SHA256SUMS`, `SHA256SUMS.sig` and the installer, read the installer, and run it locally with `--archive <file>` and `--key <release key>` (`-Archive`, `-Key`), so it verifies the signature itself. Both paths run the same installer.

### 18.8 Uninstall

`vigil uninstall` removes Vigil completely:

1. Stop and unregister the service.
2. Terminate Vigil's running workers. Only processes whose ownership is proven (§11.5) are terminated — never "every process that mentions the install folder".
3. Wait for file handles to be released (Windows).
4. Delete the root, the `vigil` command link or `PATH` entry, and the service registration.

Before deleting, it lists what will be removed — including how many scripts are in `scripts/`, each counted once however deep its folder (Windows) and whatever its name holds (a newline, on Linux and macOS) — and asks for confirmation:

- `--yes` skips the confirmation, for unattended use.
- `--keep-config` keeps `config/`, `scripts/` and `packs/`, so a reinstall picks up where it left off.
- Without `--yes`, and with no terminal to ask at, it refuses and removes nothing.

It refuses a folder that holds no `app/vigil` (`app\vigil.ps1`), so a mistyped `--root` deletes nothing, and a packaged program, which its package manager removes (§18.6). A worker is proven by its command line naming the run and the root (`worker <job> --run-id <run id>`) and by being the `worker_pid` of that run's state; a job process by holding the run token (Linux, macOS) or by its PID, name, start time and parent matching the state file (Windows, as for `max_runtime`, §11.5; one with no start time recorded is not proven). The list shown with the question is proven again once it is answered, since the answer may take minutes, and only what is proven then is touched. Proven processes get TERM, then KILL after 10 seconds for those proven still (on Windows the tree ends at once, each process checked again as it is opened); a process the state names but that cannot be proven is listed as left running, and nothing else is ever touched.

Environment variables set outside Vigil (machine environment, `vigil.env` aside) are left untouched. On Windows, when the root cannot be deleted because the uninstall itself is running from inside it, deletion is completed by a short-lived detached process after Vigil exits.

### 18.10 Packs

A pack is a set of scripts and jobs, with a version and a list of metrics. Packs are kept in the Vigil repository, under `packs/`, and published in the **pack repository**, signed: a machine holds only the packs installed on it. Vigil itself carries one, `base`, so a fresh install has useful metrics with no network.

```text
vigil pack search [<word>...]                 the repository's packs whose name or description has every word
vigil pack info <name>                        one pack: whether it is here, what it needs, and its versions
vigil pack install <name>[@<version>]...      puts packs in packs/; nothing runs yet
          [--from <folder>]                   from a folder vigil pack download wrote
vigil pack list [--available]                 the packs here, and whether their jobs are on; or those not here
vigil pack enable <what>                      puts a pack's jobs, or one, in the configuration
vigil pack disable <what>                     takes them out; the scripts stay
vigil pack update [--check] [<name>...]       the packs here, or those named, to the repository's newest
vigil pack remove [--disable] <name>...       deletes a pack's scripts, once none of its jobs is on (--disable: turns them off first)
vigil pack download <name>[@<version>]...     packs and the signed index into a folder, for a machine offline
          [--os linux|macos|windows] --to <folder>
vigil pack verify [<name>...]                 the packs here, or those named, file by file against their release
          [--from <folder>]                   from a folder vigil pack download wrote
vigil pack config <name>[@<version>]          the jobs enable would write, printed, for a configuration from a source
          [--os linux|macos|windows]
```

`<what>` is a pack (`base`) or one of its jobs (`base_cpu`). `search`, `info` and `list --available` read the newest index, as `install` does, so a pack released since the last command is found. Every index fetched is saved as `packs/.index`, when `packs/` is writable. When the newest release is the one the saved index is of, and its signature checks, that one is read and not downloaded again: a published release's index does not change. When the repository cannot be reached, they read that one instead, saying so on stderr (`vigil: cannot find the latest packs release on GitHub: …; showing the index saved here, of packs-2026.11.20`), and fail only when there is none.

`search` and `list --available` print a table, with the newest version of each pack. **Here** is `installed`, `<version> installed` when another version is, or `not for <platform>` when the pack has no scripts for this one: such a pack is listed all the same, for a machine prepared from this one (`vigil pack download --os`). On a terminal, the description is cut to its width, ending `...`, so each row stays one line; piped or written to a file, rows are whole.

```text
$ vigil pack search
Packs in packs-2026.11.20.2:

Name     Version Here            About
----     ------- ----            -----
base     1.2.2   installed       CPU, memory, disk, disk I/O, network, load, ...
mysql    1.0.1                   MySQL and MariaDB: up, connections, queries,...
nginx    1.1.1                   nginx: up, connections and requests, from st...
postgres 1.2.1   1.2.0 installed PostgreSQL: up, connections, sessions and lo...
redis    1.0.1                   Redis and Valkey: up, clients, commands and ...
```

`info` shows one pack, from its newest version: whether it is here and what to do next (install, update, `vigil self update` for a version this Vigil cannot run, or `not for <platform>`), and what it needs, from the index's `info` records. Values wrap at 78 columns under themselves; a link and a `needs` command (what follows its first `: `) are never split, so they copy whole. Nothing is looked up on the machine: whether a program or a secret is there is `vigil precheck`'s to say, as the account Vigil runs as. Then every version, newest first.

```text
$ vigil pack info postgres
Name       : postgres
About      : PostgreSQL: up, connections, sessions and locks, replication,
             wraparound, vacuum, checkpoints and WAL, database sizes
Here       : 1.2.0 installed; 1.2.1 is available: vigil pack update postgres
Platforms  : Linux, macOS, Windows
Works with : PostgreSQL 14 or later (status and size: any supported version);
             tested with 14 and 18
Programs   : psql, pg_isready
Secrets    : POSTGRES_MONITOR_PASSWORD
Needs      : a read-only role, as a database administrator:
             CREATE ROLE vigil_monitor LOGIN PASSWORD '...' IN ROLE pg_monitor
Settings   : PGHOST=localhost PGPORT=5432 PGUSER=vigil_monitor
             PGDATABASE=postgres (the env lines in vigil.config, once enabled)
Docs       : https://github.com/godspeedhq/vigil/blob/main/packs/README.md#postgres

Version Platforms             Needs Vigil Release
------- ---------             ----------- -------
1.2.1   Linux, macOS, Windows 0.3.0       packs-2026.11.20.2
1.2.0   Linux, macOS, Windows 0.3.0       packs-2026.11.20
```

**Programs** are this platform's; for a pack with no scripts here, those of the platforms it has (`curl (on Linux and macOS)`). A version published before its pack had `info` records shows the first four lines only.

**In the repository** a pack is a folder with `pack.config`, in the configuration format, a folder of scripts per platform: `linux/`, `macos/` and `windows/`, and its page, `README.md`: what it reads, how to turn it on, what to alert on, how it was tested. The page is documentation: it is never installed, never in a pack's archive, and not in its source digest, so it can be mended without a new version of the pack.

```ini
[pack]
version     = 1.0.0
vigil       = 0.3.0
description = CPU, memory, disk, network, load and services

[job.cpu]
metric_name = system.cpu
metrics     = used_pct
run_every   = 1m
max_runtime = 30s
```

`vigil` is the oldest Vigil it runs on, and each `pack.config` says so in a comment above it. `needs`, optional and repeated, is one line of plain text for each thing the jobs need that Vigil cannot see from them, such as a database role or a status page to turn on: what it is, then `: ` and the command, when there is one. `works_with`, optional, says which servers it is meant for and was tested with. `programs_linux`, `programs_macos` and `programs_windows`, each optional, name the programs its scripts need on that platform (none, when absent). `docs` is where it is explained. Vigil reads these only for `vigil pack info`, and older Vigils skip them. A job runs `<job>.sh` on Linux and macOS and `<job>.ps1` on Windows, and is left out on a platform with no script. `metrics` lists what it reports. Every other key is copied to the job.

**The pack repository** is the packs releases on GitHub, tagged `packs-<YYYY.MM.DD>` (`.2`, `.3` for more in a day), apart from Vigil's and never marked latest. `tools/release/packs.sh` builds one from main, and only the packs whose version is new since the last: a pack whose files changed while its version did not is refused. A release holds:

- `vigil-pack-<name>-<version>-linux.tar.gz`, `-macos.tar.gz` and `-windows.zip`: the pack as `packs/<name>/` holds it on that platform, `pack.config` and that platform's scripts, in a folder `<name>/`. A platform the pack has no scripts for has no archive.
- **Compiled Java**, only where a runtime cannot run source: a JRE cannot run a Java source file, so a pack whose scripts run Java carries it compiled. `_client.jar` is a pack's own client (`_client.java`), `_probe.jar` the generic probe every application pack carries the same (`_probe.java`, from `tools/probe`: it reads a pack's `_probe.tables`). Each is built when the release is built, never committed, by `tools/release/client-jar.sh`: Java 11 bytecode, the same bytes from the same source and `javac`, the probe first, on the others' class path. A client may compile against libraries named in `tools/<pack>/client.lib`, pinned by SHA-256 and never shipped: the user supplies them at run time (Kafka's, for the kafka pack). Each jar's SHA-256 and the `javac` that built it are written into the scripts that run it, in place of `@<NAME>_JAR_SHA256@` and `@<NAME>_JAR_JAVAC@`, and each script checks the jars against them before running them, refusing one that does not match. The sources ship beside the jars, so anyone can rebuild them and compare. A release whose scripts name a jar with no source to build it from is refused; `tools/check-pack.sh` refuses a pack whose `_probe.java` is not `tools/probe`'s as it is now.
- `packs.index`: every version of every pack, from this release and those before, one tab-separated record a line:

  ```text
  format	1
  release	packs-2026.11.20
  pack	postgres	1.2.0	0.3.0	packs-2026.11.20	<source digest>	PostgreSQL: up, connections, …
  file	postgres	1.2.0	linux	vigil-pack-postgres-1.2.0-linux.tar.gz	<sha256>
  info	postgres	1.2.0	programs_linux	psql, pg_isready
  info	postgres	1.2.0	secret	POSTGRES_MONITOR_PASSWORD
  ```

  A `pack` is the name, version, oldest Vigil it runs on, the release its archives are in, a digest of its source, and its description; a `file` is the name, version, platform, archive and SHA-256. An `info` is the name, version, a key and its value, for `vigil pack info`, made from `pack.config` when that version is built: `works_with`, `programs_<platform>` and `docs` from `[pack]`; `needs`, one each; `secret`, each store name its jobs' `secret` lines read, once; and `setting`, each `env` line of its jobs, once. Each version's are in the order `pack.config` has them, and a release carries those of the versions before it. A Vigil reads format 1, refuses another, saying `vigil self update`, and skips records of a kind it does not know, so Vigils from before `info` read an index that has them.
- `packs.index.sig`: its signature with the release key, which Vigil verifies against `app/release-key.pem` before reading the index, then each archive against its SHA-256 in the index. One signature vouches for every archive.

From GitHub, the newest packs release is the first `packs-` tag in the API's list of releases; from a copy (`release_url` or `release_path`, §18.7), the one line of `packs/latest/RELEASE`. Files come from `releases/download/<tag>/` either way.

**Vigil's own release** carries the base pack: the `.tar.gz` the Linux and macOS scripts and the `.zip` the Windows ones, and the installer copies only its own platform's into `packs/base/`, flat, so a machine never holds another platform's scripts. A package carries it beside `app/` instead, and `vigil init` copies it into the root the same way, when it is not already there (§18.6). A root that holds other packs keeps them. Each Vigil release also has `vigil-packs-<version>-linux.tar.gz`, `-macos.tar.gz` and `-windows.zip`, every pack, for the `vigil pack update` of Vigil 1.0, which reads them, until 2.0.

**Vigil runs only what the configuration names.** That decides what each command may touch:

- `vigil self update` replaces `app/` and `vendor/`, never `packs/`.
- `vigil pack install` takes the newest version this Vigil runs, with scripts for this platform, or the version named with `@`, older too. It refuses a pack too new for this Vigil (`pack web 2.0.0 needs Vigil 1.2.0 or later: vigil self update`) and one with no scripts here. It puts the pack in `packs/<name>/`, says which jobs it has, all off, and what they need, and never changes the configuration. Asked for the version already here, it checks that version's files against its release, as `vigil pack verify` does, and puts back those that differ, are missing or were added (`restored pack web 1.0.0 as released`, then `  put back  <file>` and `  removed   <file>`), leaving a script a job still runs that the pack dropped, and the configuration as it is; when they all match, `pack web 1.0.0 is here: nothing to do`.
- `vigil pack update` updates the packs installed here, each to the newest version this Vigil runs, and installs nothing new. Given names, it updates those packs only: each must be installed here, or it refuses, naming the one that is not (`pack nginx is not installed: vigil pack install nginx`), before downloading anything. A name may not carry a version: `install <name>@<version>` picks one. It never takes a pack back a version: one newer than the repository's stays, and only `install <name>@<version>` goes back. It names a newer version this Vigil cannot run. A pack not in the repository, such as one of your own, is kept as it is. It never changes the configuration. A job already on runs the new script at its next run; a run in progress finishes on the old one. It says which scripts changed. When this account cannot read the installed packs (a system install from an ordinary account), it and `--check` refuse, saying so, before downloading anything, rather than report every pack as missing.
- `vigil pack remove` refuses while a job in the configuration runs one of the pack's scripts, naming the jobs: a removed script would fail the job at its next run. With `--disable`, it first takes the pack's own jobs out of the configuration, as `vigil pack disable` does and saying so, then removes it; a job of the configuration's own that runs one of the pack's scripts still keeps it, and is named, and then nothing is changed: the pack's own jobs are not turned off either.
- **`vigil pack verify`** checks the packs installed here (or those named, each of which must be) against the release each version came from: it fetches the archive of the version installed, for this platform, checks it against the signed index as `install` does, and compares every file, byte for byte. It reads only. Per pack, `pack web 1.0.0: its 2 files match packs-2026.01.02`, or `pack web 1.0.0: differs from packs-2026.01.02` with a line for each file `changed`, `missing` (in the release, not here) or `added` (here, not in the release), and `To put it back as released: vigil pack install web@1.0.0`. A script the pack dropped that a job still runs (kept, above) is a `kept` line, not a difference. A pack the repository does not have, at that version (one of your own), is `not in the repository, not checked`. A name may not carry a version: it checks the version here. With `--from`, the archives and the signed index come from a folder `vigil pack download` wrote, with no network. Exit code 0 when every pack checked matches, 1 otherwise.
- **Offline.** `vigil pack download` writes the archives, `packs.index` and `packs.index.sig` to a folder, flat, for the platform named with `--os` (this one's by default): without `@`, the version `install` would take here; with it, that version, whatever Vigil it needs. On a machine that cannot reach the repository, `vigil pack install <name> --from <folder>` verifies the index's signature and the archive's SHA-256 exactly as online, choosing among the versions whose archive is in the folder. A site always offline can instead keep a full copy (§18.7), and then plain `install` and `update` work.
- A new script stays off until `vigil pack enable` puts its job in the configuration. `vigil pack install` and `vigil pack update` name it.
- A pack with no scripts for this platform (every `pack.config` ships everywhere; iis has only Windows scripts) has nothing to turn on: `vigil pack enable` refuses (`pack iis has no scripts for Linux`, exit 1), and `vigil pack list` shows it as `not available here`.
- A script the pack dropped stays, while a job in the configuration runs it, and is reported, so an update can never break a working configuration.
- Only `vigil init`, `vigil pack enable` and `vigil pack disable` change the configuration, and only when asked. The new configuration is validated first, judged by the pack's own jobs, and refused when it fails; then it replaces the old file whole (a file beside it, renamed over it, keeping its owner, mode or ACL), so a crash or a full disk leaves the old configuration or the new one, never part of one. A configuration from a source (§6.8) is not edited.
- **A fleet whose configuration comes from a source** turns packs on there, never on the host. Installing stays on each host, as before, and is off until its jobs are in the configuration: on such a host, `vigil pack install` says so in place of its `vigil pack enable` hint, and `vigil pack enable` and `vigil pack disable` refuse (exit 1), saying where it comes from:

  ```text
  $ vigil pack install nginx
  installed pack nginx 1.2.1
  this host's configuration comes from [source.central] (hosts/web01.config): Vigil does not edit it.
  Its jobs run once it names them: vigil pack config nginx prints them, ready to paste.
  ```

  `vigil pack config <name>[@<version>] [--os linux|macos|windows]` prints the block `vigil pack enable` would write, between the same markers, with the pack's needs as comments above it, and changes nothing. It reads this host's copy when the pack is here, `--os` is this platform and no version is asked; otherwise the newest version (or the one asked) from the repository, its archive for that platform checked against the signed index, so it runs anywhere, on a machine with no pack installed and no configuration. A job with no script for that platform is named in a comment and left out. Its `secret` lines name the secrets the pack expects, as `secret:` references; a fleet whose secrets are in a store changes them to `store:` references (§6.5.3) when it pastes them. The fleet's steps: install the pack on each host (as a deployment tool does today), paste the block into the configuration served, set what differs per host in the per-host files, and commit; each host picks it up at its next `check_every`. A host whose configuration names a pack's script that is not there fails that job, and only it, with the reason: `vigil precheck` and the job's run say `file not found: …/packs/nginx/log.sh (pack nginx is not installed here: vigil pack install nginx)`, or `(pack nginx 1.1.1 has no job log; vigil pack update nginx may bring it)`.
- **Vigil enforces nothing about where a fleet keeps its secrets.** A secret named in a job, as `secret:`, `env:` or `store:`, must exist and be right on the host when the job runs; how it got there (a deployment tool running `vigil secret set --stdin` as the service account, an environment, a secret store) is the fleet's choice. A missing one is named by `vigil precheck` and by `vigil pack enable`'s needs; a wrong one fails the job, saying why. Secrets are never in a configuration, so pasting a pack's jobs never pastes one.
- **A pack is never turned on blind.** `vigil pack enable` says, after its `on:` lines and again when the pack is already on, what the pack's jobs in the configuration need, and `vigil pack list` says it under each pack:

  ```
  $ vigil pack enable postgres
  on: postgres_status
  on: postgres_size
  needs secret:POSTGRES_MONITOR_PASSWORD: not set: vigil secret set POSTGRES_MONITOR_PASSWORD, as the account Vigil runs as
  needs a read-only role, as a database administrator: CREATE ROLE vigil_monitor LOGIN PASSWORD '...' IN ROLE pg_monitor
  settings in vigil.config: PGHOST=localhost PGPORT=5432 PGUSER=vigil_monitor PGDATABASE=postgres
  ```

  Each secret is read from the jobs' `secret` lines as they are in the configuration, so a reference changed to `env:` or `store:` is the one shown. A `secret:` is `set` or `not set` by whether its file is in the store, which is never read; when this account cannot look in the store, it says so rather than `not set`. An `env:` comes from the environment Vigil runs in. A `store:` is not asked, which could take seconds: `vigil precheck` checks it. Then the pack's `needs`, and the jobs' `env` lines, which are never secrets. The pack stays on, and the command succeeds: a secret is often set after, as the service account.

A pack's jobs are a marked block in `vigil.config`, and the operator may edit them:

```ini
# pack base: vigil pack disable takes these out

[job.base_cpu]
file = packs/base/cpu.sh
metric_name = system.cpu
run_every = 1m
max_runtime = 30s
# end of pack base
```

No pack whose `vigil` version is newer than this Vigil is installed or updated to, so what is in `packs/` always runs here. Updates are manual, like Vigil's. Only Vigil's own signed index is read: there is no other pack repository.

### 18.9 Service Registration

`vigil service install` registers the root it is run for:

1. Chooses the mode: `--system` or `--user`, by default system when run as root or from an elevated prompt and user otherwise. System mode without admin, and user mode as root, are refused.
2. Refuses when the service name is already registered for another root, or this root in the other mode (`vigil service remove` first).
3. Creates `config/`, `scripts/`, `state/`, `spool/`, `logs/`, `cache/` and `metrics/` when missing.
4. Runs the pre-flight checks (§16.4) — on Linux and macOS as the service account — and registers nothing if any fails.
5. Writes the registration and, unless `--no-start`, starts the supervisor. Installing again over the same root rewrites it.

| | Name | Definition | Account |
| --- | --- | --- | --- |
| Linux | `vigil.service` | `/etc/systemd/system/` (system), `~/.config/systemd/user/` (user). `Restart=on-failure`, `RestartSec=10`, at most 5 starts in 300 seconds, `KillMode=process`, `TimeoutStopSec=30`. The environment is set with `systemctl edit vigil`, which survives a reinstall. | System: `--account`, by default `vigil`, a system account with no login shell, created when missing; `config/`, `scripts/`, `state/`, `spool/`, `logs/`, `cache/` and `metrics/` are given to it, `app/` is not. User: the installing account. |
| macOS | label `vigil` | `/Library/LaunchDaemons/vigil.plist` (system, `launchctl bootstrap system`), `~/Library/LaunchAgents/vigil.plist` (user, the `gui/<uid>` domain). `RunAtLoad`, `KeepAlive` on unsuccessful exit, `ThrottleInterval` 10, `AbandonProcessGroup`, output to `logs/supervisor/service.log`. | System: `--account` (`UserName`), by default root. User: the installing account. |
| Windows | service `Vigil` / Run value `Vigil` | System: an NSSM service, automatic start, configured through its registry parameters (never through a command line): restart on exit with `AppThrottle` and `AppRestartDelay` 10 seconds, stop by Ctrl+C with 15 seconds to finish the tick, `AppKillProcessTree = 0`, output appended to `logs\supervisor\service.log`, rotated when the service starts once over 10 MB (never online: NSSM would read the output through a pipe and, on stop, wait for the surviving workers to close it). The root's ACL is replaced by full control for SYSTEM and Administrators only, inherited, keeping read-only entries on the root itself (an `-UpdateBy` account's) and entries set below it (the secret store's). `install.ps1 -System` sets it every time, with or without a service, whether or not the root was already locked. Its owner must be SYSTEM, Administrators, TrustedInstaller, the installing account or a member of Administrators: any user may create a folder in `C:\ProgramData`, and an owner can always rewrite an ACL, so a root someone else made first is refused, nothing is put in it, and the message says to remove it (backlog 54). User: `HKCU\...\Run`, the supervisor started hidden. | System: LocalSystem. User: the installing account. |

The supervisor's command line is `<bash> <app>/vigil --root <root> supervise`, or `<host> -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <app>\vigil.ps1 -Root <root> supervise` on Windows. On Linux and macOS the root may contain only letters, digits and `. _ - + @ /`, so a unit file and a plist carry it unquoted; on Windows it may not contain `"`.

**Windows host.** `--host` chooses, and nothing guesses: `powershell` (Windows PowerShell 5.1, `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`; the default, built into every supported Windows) or `pwsh` (PowerShell 7, found on the `PATH`; refused when it is not installed). The supervisor starts its workers with the host it runs on, so the choice covers every run. A machine where policy blocks Windows PowerShell 5.1 installs with `--host pwsh`.

**Control.** `start`, `stop` and `restart` use the service manager: `systemctl [--user]`; `launchctl kill TERM` (the supervisor exits 0, which `KeepAlive` does not restart) and `launchctl kickstart`; `Start-Service` and `Stop-Service`. Windows user mode has no manager: `stop` terminates the supervisor once its ownership is proven — it holds `state\supervisor.lock`, the lock records its pid, and that process's command line is `vigil.ps1 ... -Root <root> supervise` — and returns once that process no longer passes those checks: a killed process can hold its lock, and still be listed, for a moment after it is gone, and a `restart` that took it for the running supervisor would start none. `start` launches the Run entry's command through `Win32_Process.Create`, detached and hidden, as logon would. A supervisor stopped mid-tick leaves nothing a restart does not clean up (§12.3).

**Removal.** `vigil service remove` stops the supervisor and deletes the registration; the `vigil` system account, the root and running workers are left alone. Removing when nothing is registered succeeds and changes nothing.

### 18.11 The Version in the Configuration

`version` under `[vigil]` names the release a machine runs. Vigil updates or downgrades itself to it, through the self-update of §18.7, so a fleet that reads one fetched configuration (§6.8) is moved by changing one line:

```ini
[vigil]
instance = db-windows
# The Vigil release this machine runs. Change it to update or downgrade;
# remove it to go back to manual updates.
version  = 0.3.1
```

- **The value** is an exact release number, `x.y.z` with an optional suffix such as `-rc1` (`E_VERSION` otherwise). There is no `latest`: a whole fleet would move the moment a release is published.
- **Where.** It means the same in a local configuration and in a fetched one. It cannot be in a pointer file (`E_POINTER_ONLY`): it goes in the file the pointer names. Without it, nothing changes, and updates are made with `vigil self update`.
- **When.** At each tick the supervisor compares it with `app/VERSION`. When they differ it starts `vigil_update`, Vigil's own worker, started and accounted like the sender (§4.5), one at a time. A machine already on that release does nothing and contacts nothing.
- **How.** The worker runs the self-update of §18.7 to that release, waits for its installer, and records the outcome in `state/update.state` (`version`, `from`, `result`, `epoch`, `reason`). The installer is told a supervisor is running (`--reload`, `-Reload`), so it waits for the supervisor to reload onto the new version even without a service, and puts the old version back if it does not. Running jobs carry on across the reload (§18.3). On Windows the update and its installer keep their temporary files under `update\`, as the `Vigil Update` task does (§18.7), never in the machine's temporary folder: for a LocalSystem service that is `C:\Windows\Temp`, where any account can create files. Every temporary folder Vigil makes, on any platform, is new and its own, never one that was already there.
- **Not available or unreachable** (no such release, no network, a failed download): `result = unavailable`, logged as a warning, and tried again after 5 minutes. Vigil carries on with what it has.
- **Installed but failed** (the new version does not run, or the supervisor did not come up as it): the installer puts the old version back, `result = failed`, logged as an error, and that release is not tried again until the configuration names another. Every other refusal (a bad signature, a copy from the repository, no right to replace `app/`) is recorded the same way.
- **Downgrades** work like updates, except past a data format change: an older release refuses data of a newer format (§18.7), so the supervisor stays where it is and the update is recorded as failed. Nor can it go back to a release from before this section, whose installer does not know `--reload`.
- **The supervisor log** says when an update starts (`updating Vigil 0.3.0 to 0.3.1, as the configuration asks`) and how it ended, once. `jobs.log` (`vigil status`) shows a `VERSION` block while this is not the release the configuration names, with the reason when it could not be had. `vigil precheck` notes the version, and whether the account running it can update Vigil: it owns `app/`, or has the `--update-by` rule (the `-UpdateBy` task on Windows).
- **From a copy of the releases** when `release_url` or `release_path` is set (§18.7): the worker downloads, or copies, the release from there.
- **`vigil self update` refuses** while the configuration names a version: `the version is set in the configuration (version = 0.3.1): change it there to update, or remove it to use vigil self update`. Otherwise it would install a release the next tick takes back. `--check` and the update notices only report, and work as before.
- **System installs** update through the `--update-by` rule (§18.7): the worker runs `sudo -n <root>/app/vigil self update --from-config`, and root reads the version from the configuration itself; on Windows the task does the same. The version is then whatever the configuration says, older releases included: whoever can change the configuration already decides what every machine runs.

**Vigil never writes to its configuration.** The configuration is the operator's instructions: often kept in git or written by configuration management, sometimes owned by root, and for a fetched one not writable at all. It says what is wanted, not what happened, so after a failed update it still says what was asked for. The release that is running is reported by `vigil version`, `vigil status`, and the supervisor log.

**Fleets.** Machines that share one fetched file share its `instance`, which then names the group; the automatic `host` tag tells them apart (§14.6). A canary is a machine pointed at its own `config_file` with the new `version`; a rollout moves one group's file at a time. Rollback catches a release that does not run, not one that runs and misbehaves, so a rollout starts with canaries. Each machine checks its source `check_every` after its own last check, so a fleet's checks and downloads are spread out, and the size of each wave bounds the rest.

**New keys come after the version.** A release may add keys, and a machine still on an older one does not know them. A new key outside the `[job.*]` sections makes the whole configuration invalid there (`E_KEY_UNKNOWN`, §16.3): the machine keeps its last valid configuration, which names its old `version`, so it never updates. A new key in a job makes only that job invalid, and the job does not run until the machine has the release that knows it. So move `version =` first, wait until the fleet reports the new release (`vigil status`, the supervisor log), and only then use its new keys. Release notes name the keys each release adds.

---

## 19. Onboarding

`vigil init` generates a starting configuration:

1. Detects the OS and available shells.
2. Asks which backend(s) the organisation uses.
3. Writes a commented config with the correct runners and paths, the chosen backends, and the jobs of the base pack (§18.10). At a console it asks for the instance name (Enter takes the host name), which backends, and for each credential whether it is an environment variable, whose name it asks for, or a secret in Vigil's store, whose value only `vigil secret set` asks for, unseen. Away from a console it asks nothing: the base pack and the `file` backend, with `env:` placeholders.
4. Prints the environment variable names that must be set.

Flags: `--instance <name>` (default: the host name), `--backend <list>` from `file`, `datadog` and `otel` (default: `file`; other backends are added by hand) and `--no-pack` (the backends, but no jobs). `vigil init empty` is for someone running only their own scripts: no jobs and no backend, which `vigil status` and `vigil precheck` point out. It writes the instance, the tick and the runners for the shells found (so a job's script runs by its extension, with no executable bit or runner to add by hand), and a commented example job. At a console it asks only for the instance name, which every metric is tagged with; away from one, or with `--instance`, it asks nothing. `vigil init` never overwrites a configuration.

`init` never asks for or stores secret values. Every prompt has a flag equivalent so it can run unattended from deployment tooling.

### 19.1 Check Library

The repository's packs (§18.10) are the library of ready-made job scripts, per platform: the base pack (CPU, memory, disk, network and more), and packs for databases, web servers, message brokers, monitoring stacks, backups and probes, listed in `packs/README.md`. `init` enables the base pack. Contributed checks follow a short guide:

- Print results as `metric` lines (§14.3).
- Use meaningful exit codes, or Nagios codes with `exit_codes = nagios`.
- Start with a header comment: purpose, platforms, prerequisites, metrics emitted, suggested alert thresholds.
- POSIX checks stay bash 3.2 compatible; PowerShell checks stay 5.1 compatible.
- Include a test.

---

## 20. Resource Limits

Explicit, configurable limits exist for:

- Log file size and retention.
- Spool size.
- Metric lines per run.
- Backend request timeouts and retries.

The configuration file is limited to 1 MiB. That limit is fixed, since a setting in a file cannot guard the reading of that file.

`max_runtime` is the only per-job limit, and it is optional. Vigil does not claim CPU or memory isolation.

---

## 21. Failure Behaviour

| Scenario | Behaviour |
| --- | --- |
| Config invalid at startup | Refuse to start; print all errors. |
| Config invalid on reload | Keep last valid config; post `config_reload_failed`. |
| One job invalid | Skip that job; `INVALID`; `invalid_config` metric. |
| Required env var missing | The job's runs fail with `missing environment variable <names>`, all of them named; pre-flight lists them. |
| Job file missing | Skip; `FILE MISSING`; `file_missing` metric; auto-resume. |
| Job exits non-zero | Classified per `exit_codes`; failure metric. |
| Job exceeds `max_runtime` | Tree terminated; `timed_out`. |
| Worker vanishes, job process gone | `crashed`; crash metric; next scheduled run. |
| Worker vanishes, job process alive | `orphaned`; no respawn until it exits. |
| Supervisor crashes | Workers continue; supervisor resumes from state on restart. |
| Machine reboots | Boot id differs: every `running` run is concluded over (outcome from spool or `crashed`); normal scheduling. |
| Corrupt or missing state file | Liveness established from independent evidence (§11.3). Live run: protected, no duplicate. Concluded run: reconciled or `crashed`, file quarantined. Uncertain: job held and reported (§11.4). |
| Backend unreachable | Spooled and retried; other backends and jobs unaffected. |
| Spool full | Drop per policy; counted. |
| Disk full, or a file that cannot be written | That write's step alone fails; the tick goes on (below). |
| Clock change | §7.8. |

**A write that fails** (a full disk, a file that cannot be replaced) is that step's alone. It is said in the supervisor's log, where that can still be written, and the tick goes on: every job is still accounted for (§11.3), every run is still held to its `max_runtime` (§10.3), and the jobs whose files can be written still run. This is the same on every platform. What depended on the write does not happen:

- A schedule cursor that cannot be moved leaves its slot not dealt with (§7.9): nothing is started, counted or logged for it, and the next tick decides it again. Started all the same, the job would run again at every tick, the slot never being behind it.
- A launch record that cannot be written starts no worker: the run is lost, as §8 says, and a record is never published empty.
- An outcome the supervisor cannot record leaves the run not concluded (§11.3): nothing is counted or logged of how it ended, its token, its timeout marker and its events are kept, and the job is held, shown under `UNCERTAIN` with `<m>.uncertain = 1`, until a tick can write it. `vigil resolve` has nothing to do with it; room on the disk has.
- `jobs.log`, the supervisor's own events, a recovery record or the list of held runs (§8) that cannot be written cost that file alone: the last `jobs.log` stays, that tick's own metrics are lost, and a hold is made again from the evidence at the next tick. Under `on_uncertain = replace`, nothing is started beside a run whose recovery record could not be written (§11.4): the job is held for that tick, as `wait` would hold it.

A step that fails for another reason is treated the same: said, and the rest of the tick still made. A tick that fails altogether is still a tick: the next one decides its slots against its time, and a run it had decided and not started is lost with it, never started later.

Where an outcome cannot be determined, Vigil reports the uncertainty rather than inventing a result.

---

## 22. Testing and Verification

### 22.1 Shared Conformance Suite

Both implementations run the same cases from `tests/conformance/` and must produce identical results, byte for byte. Each suite feeds an input to both and compares the output with a recorded expectation:

| Suite | Input | Checks |
| --- | --- | --- |
| `parser` | A configuration file | The parsed sections, keys and values, and parse errors. |
| `validate` | A configuration file | Every error and warning, with its line and code (§16.3). |
| `effective` | A configuration file | Each job's effective settings and where each value came from (§6.6). |
| `command` | A configuration file | The command line built for each job, per platform (§6.4). |
| `schedule` | A configuration and a decisions table | The scheduling decision for each row of inputs (§7.9). |
| `outcome` | A table of `exit_codes`, exit code and outcome | The run outcome for each row (§10.2). |
| `metrics` | A run's captured stdout | Its metrics and perfdata, invalid lines and the run summary (§14.3, §14.4). |
| `events` | A configuration, a finished run and its stdout | The spool events of the run, with their tags (§4.5, §14). |
| `recovery` | A table of run evidence and conclusions | What the supervisor concludes about a run (§11.3). |
| `prom` | A file backend file and a batch of events | The merged file (§15.3). |
| `backend` | HTTP backends, a batch of events and the answers to give | Every request made (URL, headers, body) and what became of the batch (§15.3). |
| `logs` | A configuration and lines of log files | The OTLP log record of each line, or that it is not forwarded (§13.4). |
| `mocks` | The example configurations in `tests/mocks/` (§6.7) | Their validation and effective settings. |
| `report` | The `validate` and `effective` cases | The report `vigil precheck` prints for each (§16.4). |
| `store` | Secret stores and the answers to give | Every request made to the store, and the value or error (§6.5.3). |

CI runs every suite on Windows PowerShell 5.1, Linux bash and macOS bash 3.2 (§22.5).

### 22.2 Unit Tests

Config parsing and validation, schedule calculation, exit-code classification, metric-line parsing, state transitions, identity matching, spool bounds and backend formatting.

### 22.3 Integration Tests

Successful, failing and hung jobs; Nagios exit codes; child-process spawning; `max_runtime` tree termination; supervisor restart with live workers; reboot simulation; overlap and concurrency limits; backend failure and recovery; hot reload.

### 22.4 Fault Injection

General: kill workers; kill the supervisor; kill a worker while its job runs; remove files; break the network; fill the spool; change the clock; flood stdout.

State and ownership (§11) — each test must show the run was protected or correctly concluded, not merely that a replacement started:

1. Corrupt the state file while the worker is still running.
2. Delete the state file while the worker is still running.
3. Kill the supervisor while a worker remains active.
4. Restart the supervisor and reconcile surviving workers.
5. Simulate PID reuse: a recorded PID now belonging to an unrelated process.
6. Corrupt the state file after the worker has completed.
7. Interrupt a state write midway (leftover temporary file, truncated file).
8. Let a job pass its deadline while the supervisor is down.
9. Confirm the run token is released when the worker is killed.
10. Make ownership uncertain and confirm the job is held, reported and never killed.
11. Confirm `on_uncertain = replace` starts a run and posts `possible_duplicates`.
12. Confirm an unrelated process is never terminated using stale ownership data.
13. Reboot (or simulate a boot id change) with runs recorded as `running`.
14. Kill the worker while its job process keeps running (orphan), on each platform.
15. Let a worker finish while the supervisor is down; on return, the outcome is recorded without a crash or a rerun.
16. Make the worker's final state write fail; the outcome is reconciled from its spool file.
17. Confirm the supervisor never writes a job's state file while the run token is held or a process carries the run id — including after the deadline passes.
18. Confirm `on_uncertain = manual` keeps the job held after the evidence clears, until `vigil resolve`.
19. Restart the supervisor while a job is held; it stays held from its recovery record.

Launch window (§4.3, §11.3) — the invariant is *exactly one run per launch, or none, never two*:

20. Crash the supervisor at `launch.after_record` (record written, worker not started); after restart the launch is abandoned past its grace and the job is not run twice.
21. Crash the supervisor at `launch.after_spawn`; the worker claims, and the restarted supervisor sees it Alive and starts nothing.
22. Delay the worker past the launch grace before it claims (`worker.before_claim` with a pause): a process carries the run id, so the supervisor keeps holding and starts nothing (§11.3); the late worker claims and runs the job once.
23. Run claim against abandonment concurrently, many times per platform (`CRASH_RACE_ROUNDS`: 50 on Linux and macOS and 10 on Windows in CI, where each round starts PowerShell; more on request); exactly one side wins every time.
24. Leave a launch record from a previous boot; it is abandoned immediately.

Fan-out (§4.5) — the invariant is *every event reaches every one of its targets at least once; no partial file is ever sent*:

25. Crash the sender at `fanout.after_claim`, `fanout.after_targets`, after each placement (`fanout.after_place:N`) and at `fanout.before_retire`; after restart every target holds every event.
26. Crash mid-copy; the temporary file is never sent.
27. Remove a backend from the config between a crash and the resume; the drop is counted with `reason=backend_removed`.
28. Fill the disk part-way through a fan-out; the incoming file is not retired and the fan-out completes once space returns. The suites make a copy fail as a full disk does (a file where a backend's queue directory should be), which needs no privileges on any platform; a real full disk was checked by hand on macOS, on a small disk image mounted over the spool.
29. Randomised crash loop over all launch and fan-out crash points, per platform, checked against both invariants.

A write that fails (§21) — the invariant is *the step that could not write is the only one not made, and nothing is concluded or started on a write that failed*:

30. Make one job's cursor unwritable: nothing is started for its slot, at that tick or the next; the jobs before and after it in the configuration are started; a run past its `max_runtime` is stopped; once the cursor can be written the slot is dealt with, once.
31. Make `jobs.log` and the supervisor's own events unwritable: each is said, the last `jobs.log` stays, and the tick goes on.
32. Kill a worker after its events and before its final state, and make the state unwritable for the supervisor: nothing is said of the outcome, the token and the events stay, the job is held, and the run is recorded as it ended once the state can be written. The same for a run that crashed, counted once; and for a worker whose own final write fails, with a backend and with none.

Two launchers (§8) — the invariant is *never two runs of a job started beside each other*:

33. Start six `vigil run` of one job together: the job never finds another run of itself in progress.
34. Leave an unclaimed launch record beside a run in progress, so that the tick's accounting finds the job free: the supervisor's look finds the run's token, and it starts nothing.

A run that was replaced (§11.4) — the invariant is *the job goes on beside an uncertain run, which stays reported until it is over, is concluded once, and never costs a later run its state*:

35. Leave a run uncertain under `replace` through many slots: each slot's run is started and posts `possible_duplicates`, the uncertain run stays listed and posted, and its record is kept. When its process goes it is concluded once, the state file stays the later run's, and the runs after it are no longer possible duplicates. `vigil resolve` concludes one that was replaced, and kills nothing. Set the job to `wait` meanwhile: nothing more is started beside the run. Set it to `manual`: once the run is over the job is held until `vigil resolve`.
36. Make a second run uncertain while the first, already replaced, still is: the job is held and no third run is started, until the first is over; the second is then replaced in its turn.
37. Let the uncertain run be over while the run started beside it has not written its state yet: nothing is concluded at that tick.
38. Replace a real run whose worker lives: the worker ends its run without writing its final state over the later run's, and the run is not counted crashed.
39. Make the recovery record unwritable: nothing is started beside the uncertain run until it can be written.

The supervisor's lock (§12.4):

40. Hold `supervisor.lock` open for reading from another process: a supervisor starts all the same. Hold it open for writing: it is refused.

A stored configuration, after it was loaded (§16.5) — the invariant is *no run is made from a configuration that is not the one activated*:

41. Damage the stored copy under a running supervisor, leaving it a valid configuration: a worker handed that copy does not start, and says why; the supervisor says so at its next tick, once, and starts nothing from it; a fetch is made at once and writes it again; no run is made from the damaged copy. `vigil run` and `vigil precheck` say that the copy is damaged.
42. Windows: put a link that loops in a `local` source. The fetch fails, the last verified copy stays in use, nothing is left in `cache\staging`, and the next fetch succeeds once the link is gone.

Vigil's own events (§4.5) — the invariant is *no file of events is written over*:

43. Take the name of every second of the next minutes, for the supervisor's events and for the fetcher's, in `incoming/` and then further on in the spool (a backend's queue, `fanout/`), and tick once: every file that was there is as it was, and the tick's events and its fetcher's are each in a file of their own, under a name that was free, and carry the second it is named by. By itself: of the events given a file named by a later second, those of the second they were made in carry the name's, and no other line is touched.

A process tree that is still growing (§11.6):

44. Windows: end the tree of a script that starts one program after another, while it is at it: its root and everything it started are ended, also what was started while the tree was being read.

What the fetcher made (§16.5) — the invariant is *every file of a copy counts, and the fetcher can remove what it made*:

45. Windows: put a file more than 260 characters down in a `local` source, and one whose own name takes it past them: both are fetched, the entry is named by every file, and a change to the deep one alone is a new entry.
46. Put a directory that cannot be written to in a `local` source, the source's own directory being one too (on Windows a read-only file and directory): it is fetched at every check, nothing is left in `cache/staging`, and an entry nothing names any more is removed. Windows: forget a `git` source whose mirror holds read-only packs: the fetch succeeds, and the mirror goes with its cache and its state.
47. Run `vigil uninstall`, with and without `--keep-config`, on a root whose cache holds such a tree (on Windows one a hundred directories down, also with a file of it held open): the root is gone, or what is kept and nothing else.
48. Put a link that points nowhere deep in a `local` source, where the path to it alone is longer than the reason kept: the fetch fails, and its reason names the link all the same.

A run is its job's own process (§4.3):

49. Run a job that starts a program and leaves it running, by `vigil run` and under the supervisor, where the job has a `max_runtime` that the program outlives; the program writes a line to its output every second or two and stops at a line it cannot write. The run is recorded when the job's own process ends, with what the job printed; the program writes on after the worker has gone; the job runs again beside it; nothing is uncertain and nothing times out. Windows: the token the program holds is marked concluded, the run's events are not kept waiting for it, and the token and its mark go at a tick after the program has; a replaced run whose worker ended it, its token marked and still held, is over at the next tick; `vigil uninstall` does not list what has such a run's recorded pids; and a job run with the stand-in of §22.4.11 runs the same through pipes.

What the fetcher made, once more (§16.5):

50. Linux and macOS: put a file with a newline in its name in a `local` source, and change what it holds: the change is a new entry, and the job reads what the file holds now. `vigil doctor` counts such a file that anyone may write to as one, on one line, and `vigil uninstall` counts such a script as one.
51. Forget a source whose cache cannot be removed during that fetch (Linux and macOS: nothing can be taken out of `cache/`; Windows: a file of it is held open): the fetch succeeds, what could not be removed is still there and so is the source's state, without the time of its last successful check, the fetcher's log says so, and the next fetch removes both. Windows: with a token marked concluded held all the while.
52. Windows: name a job's script that would lie more than 259 characters down in the cache, a batch file by its own name and a script with a runner six directories down: the fetch refuses each, with the file, its length there and the limit, counted as invalid, and what was active stays and runs. At 259 characters both are fetched and run.
53. Windows: put a script that others may change more than 260 characters down in `scripts\`, one in a folder past them and one by its own name: `vigil doctor` counts and names both. `vigil uninstall` counts a script that far down, with and without `--keep-config`.
54. Windows: hold a cached script open so that the fetcher cannot read it, then a file in `cache\staging`: each fetch fails, saying what was thrown, and leaves `fetch.next` all the same, with the time a failed fetch leaves; the ticks that follow start no fetch before then. Linux and macOS: let nothing be made in `cache/`, so that the fetcher cannot begin: the fetch fails, leaves `fetch.next` five minutes on, and the ticks that follow start none before then.
55. Windows: hold a file of a `local` source open during a fetch that has another source after it, a `local` one and then a `git` one: each copy fails, and the entry of the source checked after it holds its own files and nothing the failed copy left.
56. Hold a file of a cache entry that nothing names any more (Linux and macOS: nothing can be taken out of the source's cache folder) through the fetch that removes it: nothing of the entry is removed; once its source holds that content again, the entry is used, whole, and its script runs. A forgotten source whose cache cannot be removed keeps all of it.
57. Take every source out of a configuration that used one: the activation records go as the local file is loaded, a fetch forgets every source with its cache and the stored configurations and leaves no `fetch.next`, the ticks that follow start no fetch, and the local job runs. A source that cannot be reached is then added: the local configuration stays in force, not the one last fetched. With a run from the last source's cache in progress, its cache stays until the run is over and goes at a later fetch.
58. Let a staging tree not be removed before a copy (Windows: a file in it held open; Linux and macOS: an `rm` that leaves it): each source whose copy needs it fails, `cannot empty <path>`, nothing goes into its cache, the fetch goes on to a source that needs no tree, and the next fetch succeeds once it is let go.
59. Windows: a job whose local script is 260 characters down, and one at 259: pre-flight fails for the first alone and says why, `vigil run` refuses it with the same words, and the second runs. A pointer file whose configuration lies more than 260 characters down in the cache: fetched, activated, and its job runs, on both editions.
60. Windows: a held token whose run's final state is there and whose worker is gone is marked by the supervisor; a mark with no token beside it goes at a tick. A run read through a pipe ends with the run while the program it left runs on; through pipes (the stand-in of 22.4.11), such a run lasts as long as the program.
61. Pre-flight with jobs the configuration is refused for, one with a `run_every` that is no duration: it fails and says each, the busiest minute counts only the jobs that will run, and nothing of the shell's own is shown. `vigil uninstall` of a root with one script says `1 script`.
62. Every Windows suite counts an error it did not expect as a failure, says where it was, and exits 1: it went on to its summary and exited 0.

### 22.4.1 Crash Points

Timed kills cannot reliably land inside windows that last microseconds on three operating systems, so the code carries named crash points. When the environment variable `VIGIL_FAULT` names a point (for example `fanout.after_place:2`), the process exits immediately with code 99 when it reaches it, as if it had crashed there: no trap, `finally` block or cleanup runs. `name:N` exits the Nth time that process reaches it. With `VIGIL_FAULT_SLEEP=<seconds>` the point waits that long instead and carries on, to hold a process at that point (test 22). The code is `vigil_fault` (`config.sh`) and `Invoke-VigilFault` (`Config.ps1`); the tests are `tests/integration/crash.sh` and `Crash.ps1`.

Points: `launch.before_record` (the tick has looked at the job, its launch record is not yet written; jobs only, not Vigil's own workers), `launch.after_record`, `launch.after_spawn`, `worker.before_claim`, `worker.after_claim`, `worker.after_spool`, `worker.after_state`, `fanout.after_claim`, `fanout.after_targets`, `fanout.after_place:N`, `fanout.before_retire`, `sender.after_send`, `feed.after_write` (a feed written, its outcomes not yet kept), `state.after_temp` (temporary file written, not yet renamed).

A crash point only ever makes Vigil's own process exit; it cannot change behaviour otherwise. The supervisor logs a warning at startup and pre-flight fails if `VIGIL_FAULT` is set in the service environment, so it cannot be left on in production by accident.

### 22.4.2 Test Endpoints

The built-in secret stores (§6.5.3) are tested against a local mock of each service over real HTTPS, with a certificate authority made for the run and trusted only through `ca_file`. The one address no configuration can change is the instance metadata endpoint (`169.254.169.254`); the environment variable `VIGIL_TEST_IMDS` replaces it, and is accepted only as `http://127.0.0.1:<port>`. The metadata request carries no credential, so the override cannot leak one. Pre-flight fails if it is set, like `VIGIL_FAULT`.

### 22.4.3 Test SSH Configuration

The `sftp` source (§16.5) is tested against an OpenSSH server the test starts as its own user, with a host key made for the run. The ssh client reads the service account's own `~/.ssh`, which a test must not touch; the environment variable `VIGIL_TEST_SSH_CONFIG` names an ssh configuration file passed to `sftp` with `-F` instead, giving the test's known hosts and key. Options on the command line take precedence over that file, so it cannot turn off `BatchMode` or host key checking. Pre-flight fails if it is set, like `VIGIL_FAULT`.

The `git` and `https` sources are tested against a small local file server over plain HTTP on `127.0.0.1` (a Git repository through Git's "dumb" HTTP protocol), and `local` against a directory.

### 22.4.4 Test Release Server

Every change is also tested upgrading from the latest published release: the real installer installs it from GitHub, its own `vigil self update` moves it to the build under test, and a supervisor and jobs must carry on through that (`tests/integration/upgrade.sh`, `Upgrade.ps1`).

The installers and `vigil self update` are tested against the file server of §22.4.3: the environment variable `VIGIL_TEST_RELEASE_URL` replaces the GitHub address, and is accepted only as `http://127.0.0.1:<port>`. Pre-flight fails if it is set, like `VIGIL_FAULT`. With it, `VIGIL_TEST_RELEASE_KEY` may name the public key the test releases are signed with, in place of `app/release-key.pem`; without `VIGIL_TEST_RELEASE_URL` it is ignored. It stands for GitHub only: a `release_url` wins over it, and is tested against the same server, as plain `http` to this machine, which it allows.

### 22.4.5 Test DPAPI Refusal

Windows refuses its data protection (DPAPI), which Vigil's secret store uses, to a logon without a password: an SSH key, a scheduled task without a stored password. CI cannot make such a logon, so `VIGIL_TEST_DPAPI_REFUSED`, set to anything, makes Vigil behave as in one: `vigil secret set` and reading a `secret:` fail with the message of §6.5.2. It can only make things fail. Pre-flight fails if it is set, like `VIGIL_FAULT`. The real logon is checked by hand over SSH (backlog 48).

### 22.4.6 Test Missing Native Images

CI's Windows runners have .NET's native images, and removing them from a machine is not safe to do in a test. So `VIGIL_TEST_NGEN_MISSING`, set to anything, makes Vigil find them missing: `vigil doctor` warns and `vigil precheck` gives its note (§16.7). It can only make things fail. Pre-flight fails if it is set, like `VIGIL_FAULT`. A real machine without them was seen on Server 2019 (2026-11-13).

### 22.4.7 Test Sender Limit

The sender's 5-minute `max_runtime` (§4.5) is too long to wait for in a test. `VIGIL_TEST_SENDER_LIMIT`, a number of seconds, takes its place in the sender's deadline, so a test can hang a backend and see the supervisor end the sender, recorded `timed_out`, and a later sender deliver what it was sending (`tests/integration/backends.sh`, `Backends.ps1`). Anything but digits is ignored. Pre-flight fails if it is set, like `VIGIL_FAULT`.

### 22.4.8 Test Sender Batch

A sender starts once a file in the spool has waited 30 seconds or three ticks (§4.5), and a test that ticks with `vigil supervise --once` does not wait that long between ticks. `VIGIL_TEST_SENDER_BATCH`, a number of seconds, takes the wait's place: `0` starts a sender at every tick with anything in the spool, as the tests of delivery expect. The tests of the batching itself leave it unset. Anything but digits is ignored. Pre-flight fails if it is set, like `VIGIL_FAULT`.

### 22.4.9 Test ngen

Building the real native images takes minutes of a machine's CPU and changes the machine, so a test never does it. `VIGIL_TEST_NGEN`, the path of a program, is run in place of each `ngen.exe` by `vigil doctor --fix` (§16.7), with the same argument, on Windows. With `VIGIL_TEST_NGEN_MISSING` (§22.4.6) it tests every path of the fix without touching .NET (`tests/integration/Doctor.ps1`). Pre-flight fails if it is set, like `VIGIL_FAULT`.

### 22.4.10 Test Failed Writes

A full disk cannot be made in a test without privileges, and it fails every write at once, where the cases that matter are one file at a time (§21, tests 30 to 32). `VIGIL_TEST_WRITE_FAIL` names a file of patterns, one a line: a file whose path matches one is not written, and its write fails as it would on a full disk. The file of patterns is read at each write, so a test, or a job, changes what fails while Vigil runs. A pattern is a shell pattern on Linux and macOS (`*/schedule/a.cursor`) and a `-like` pattern on Windows, where `/` and `\` are the same. It covers every state file and the supervisor's own files (cursors, launch records, timeout markers, recovery records, held runs, `jobs.log`, its events); on Windows, every file `Write-VigilFileAtomic` publishes. It can only make a write fail. Pre-flight fails if it is set, like `VIGIL_FAULT`. The code is `vigil_write_refused` (`config.sh`) and `Test-VigilWriteRefused` (`Worker.ps1`).

### 22.4.11 Test No Dynamic Code

The Windows worker gives a job files for its output through two kernel calls it builds in memory (§4.3), and falls back to pipes where they cannot be built: a machine whose policy allows no dynamic code. CI's runners are not such machines, so `VIGIL_TEST_NO_DYNAMIC_CODE`, set to anything, makes the worker behave as on one: the job's output goes through pipes, as it did before 1.5.13 (`tests/integration/Run-Job.ps1`). It changes nothing but that route. Pre-flight fails if it is set, like `VIGIL_FAULT`.

### 22.5 Platform Matrix

A pass on one platform is never evidence for another. The v1 matrix, with where each is tested today and what is still planned:

| Platform | Tested today | Planned |
| --- | --- | --- |
| Windows 11, PowerShell 5.1 and 7 | A real machine: every suite, real backends, the service | |
| Windows Server 2025 | GitHub Actions `windows-latest`: the suites, PowerShell 5.1 and 7. A physical machine: as 2019 and 2022 below | The suites that need Python or Git Bash; real backends |
| Windows Server 2016 | A physical machine and a Hyper-V VM: install, service, conformance; the integration suites that need nothing installed, over SSH, failing only where Windows refuses an SSH logon (backlogs 48, 49) | The suites that need Python, Git Bash or an administrator; real backends |
| Windows Server 2019, 2022 | A physical machine: install, service, conformance; the integration suites that need nothing installed, over SSH, failing only where Windows refuses an SSH logon (backlog 48) | The suites that need Python, Git Bash or an administrator; real backends |
| Windows Server 2012 / 2012 R2 / 2008 R2 | Not supported: below the Server 2016 floor (§5.1) | None |
| Ubuntu (Debian family) | GitHub Actions `ubuntu-latest`: the suites, the service packs, the Linux packages | |
| Fedora (Red Hat family, SELinux enforcing) | A real machine: the service, real backends (Docker) | |
| macOS, bash 3.2, launchd | A real Intel Mac, macOS 12: the service, real backends, stores and sources, and the packs with macOS scripts, through tunnels to Fedora. GitHub Actions `macos-latest` (Apple Silicon): the bash suites, every pack checked and run, Homebrew and MacPorts | The service packs against real services in CI |
| Cygwin-hosted jobs | The Windows machine | |

The suites simulate backends: most tests assert on spool contents; sender tests run against a test-only local HTTP receiver (.NET `HttpListener` on Windows, a small test script on Linux/macOS) that records requests and can simulate failures. Real backends, secret stores and sources run in Docker on the Fedora machine (`tests/integration/backends`), and their results, with what each was (a real product, an emulator or a mock), are in that folder's `reports/`. Test tooling is never shipped.

### 22.6 Evidence

Every result records Vigil version, OS and version, shell version, test id, result and artifacts. Unexecuted tests are never reported as passing.

---

## 23. Engineering Invariants

**VIGIL-001 — Single Supervisor Ownership.** Only one supervisor may own a state directory.

**VIGIL-002 — No Concurrency Ceiling.** Every due run starts at its time. The supervisor never delays or skips a run to limit how many run at once; only a job's own previous run, through its overlap policy, holds it back (§8, §9).

**VIGIL-003 — Declared Runtime Limits.** A declared `max_runtime` is enforced by tree termination within one tick of expiry while the supervisor runs. Jobs without one are unbounded by design.

**VIGIL-004 — Failure Isolation.** A job's failure never terminates the supervisor or another job.

**VIGIL-005 — Single-Writer State.** A job's state file has at most one writer at any moment. While a run may be alive, that is its worker. The supervisor writes it only after proving the worker can no longer write (run token released and no process carrying the run id); otherwise it writes only its own recovery record (§12.3).

**VIGIL-006 — Safe Recovery.** A run with no outcome written by its worker, in its final state or in its spool file, is never treated as successful. The outcome in a spool file is the worker's own line, never one the job printed (§11.3).

**VIGIL-007 — Process Identity.** A PID alone is never sufficient to treat a process as a live job or to kill it. On Linux and macOS the process must hold the run's token; on Windows its name and start time must match the run's record, and are checked again on the process itself as it is ended (§11.5).

**VIGIL-008 — No Backlog.** Missed runs are skipped, never replayed in bulk.

**VIGIL-009 — Telemetry Independence.** Backends never block scheduling, supervision or each other.

**VIGIL-010 — Configuration Safety.** An invalid configuration never replaces the last valid one, nor does one whose sources have not yet been fetched.

**VIGIL-011 — No Silent Failure.** Every failure produces a local record where storage allows.

**VIGIL-012 — Native Only.** Vigil requires only its documented prerequisites. No cron, Task Scheduler, agents or compiled code of its own (NSSM excepted).

**VIGIL-013 — Explicit Privilege.** Vigil never elevates its own or a job's privileges.

**VIGIL-014 — Bounded Storage.** Logs, state history and spool have explicit limits.

**VIGIL-015 — Graceful Degradation.** Unavailable backends or optional features never stop core scheduling.

**VIGIL-016 — Secrets by Reference.** Credentials appear in configuration only as `env:`, `secret:` or `store:` references; raw values are rejected.

**VIGIL-017 — Workers Outlive the Supervisor.** Stopping or restarting the supervisor never terminates running workers, except through `vigil uninstall`.

**VIGIL-018 — Conservative Orphan Recovery.** Loss or corruption of state never, by itself, authorises terminating or replacing a potentially active run. Liveness and ownership are established from independent evidence first; when they cannot be, the work is preserved, conflicting runs are deferred and the uncertainty is reported. Evidence of a run is written before its worker starts, so no crash can leave a running worker with no trace.

Each invariant has a documented enforcement mechanism and regression tests.

---

## 24. Known Limitations

- `max_runtime` is not enforced while the supervisor is down, and is accurate to one tick.
- Scheduling resolution is one tick (default 60 seconds).
- Processes that deliberately escape their process group or tree may survive termination.
- Cygwin emulates fork/exec; Windows parent/child links may differ from Cygwin's, so tree termination of Cygwin jobs needs its own verification.
- On Windows, a program that splits its command line by rules other than the Microsoft C runtime's may receive different arguments from those configured. Batch files reject arguments containing `cmd.exe` metacharacters (§6.4).
- Neither engine measures elapsed time with a monotonic clock. bash has no portable one, and the PowerShell engine keeps to recorded epoch seconds as bash does, so that both behave alike and a restarted supervisor reads the same times. Elapsed time, deadlines and the launch grace among it, may be affected by clock changes.
- On Linux, whether a file is held is read from `/proc`. A process this account may not look at (another account's, or one hidden by `hidepid`) is not seen holding a token, and no error is reported for it. Vigil's workers and jobs run as its own account, so this concerns only a job that changes account and outlives its worker: its run is then concluded, and its job may be started again beside it.
- Process start time is unavailable or coarse on some platforms; identity then relies on the run id, the run token and PID plus name.
- Ownership guarantees differ by platform (§11.2). Linux and macOS: the run token identifies the worker and every job process that inherited it. Windows: the run token proves the worker is alive but not which process it is, and job processes are tracked by recorded identity only. A job process that closes inherited files escapes token tracking on every platform.
- A job whose run stays uncertain is held until the evidence resolves or an operator runs `vigil resolve`; it is reported every tick but does not run in the meantime (unless `on_uncertain = replace`). Under `manual` it stays held until `vigil resolve` even after the evidence resolves.
- Under `on_uncertain = replace` two runs of a job can be alive, and a job has one state file. Each worker looks at the file before its last write and leaves a later run's alone (§12.3), but a look and a write are two steps: a later run's first write that falls between them, a matter of milliseconds, is written over. That run is then known by its token alone until it ends: alive, shown as `starting`, and not held to its `max_runtime`, which was in the file.
- bash cannot force a single file to disk, so after a power loss a just-written state file may be empty or truncated; it is then handled as unreadable state (§11.3). Windows flushes before renaming, but filesystem and storage caches can still lose a write. A stored configuration left that way is found by its digest and never loaded; the next fetch writes it again (§16.5).
- Process-tree termination on Windows walks the tree from the kernel, which can miss children whose parent has already exited. Windows Job Objects would close this gap but need compiled code (§26).
- On Windows a job is given files for its output through two kernel calls built in memory (§4.3). Where they cannot be built (a machine that allows no dynamic code), the job's output goes through pipes, as it did before 1.5.13: a program the job leaves running then keeps the run `running`, and its job from being due, until it ends, and past `max_runtime` the run is held as uncertain. Where Vigil runs under Windows PowerShell 5.1, a caller that reads `vigil run`'s own output through a pipe waits until such a program ends: a copy of that pipe that the worker cannot see still reaches the program. Leaving it out would take starting the job with a list of the handles it may have, which needs compiled code (§26); under PowerShell 7 the worker's own handles are all there are, and are not passed on (§4.3). And where a file is not gone until its last holder lets go (Windows Server 2016), the two files of the job's output stay listed in its log folder, deleted, for as long as the program has them open.
- Two supervisors can tick in one second, one that stops and one that starts (a restart, the reload after an update). Where the first one's events are still in the spool, the second's carry the next second (§4.5). Where a sender has delivered them already, both ticks say what they found of the same second, and a store that keeps one value for a series at one time keeps the first. That is not changed: the supervisor's gauges are sent again at every tick, so what the later tick found arrives with the next, one tick late, and nothing stays wrong. Two runs of one job that end in the same second do the same with the job's own gauges; neither run is the later, so the value kept is the job's latest either way.
- User-mode installs run only while the user is logged in unless lingering (Linux) or system mode is used.
- Prometheus remote_write is not supported.
- NSSM is unmaintained upstream.
- Environment variable changes require a restart on Linux/macOS.
- Windows user mode starts at logon only and is not restarted automatically if the supervisor crashes.
- macOS privacy controls (TCC) silently block launchd jobs from `~/Documents`, `~/Desktop`, `~/Downloads` and external volumes unless `/bin/bash` is granted Full Disk Access.
- macOS still ships bash 3.2 as `/bin/bash`; if Apple removes it, macOS support needs a replacement shell.
- WSL needs systemd enabled (`systemd=true` in `/etc/wsl.conf`) for the systemd service.
- A host cannot override a single setting of a job it receives from a source; each section is defined once (§6.8). Per-host differences are expressed by including different files from the source.
- `https` and `sftp` sources deliver single files; scripts that need files beside them should come from `git` or `local` sources.
- A `git` reference to a commit that is not the tip of a branch or a tag must be fetchable by its id; most hosted Git services allow this, a self-hosted server may need `uploadpack.allowReachableSHA1InWant`.
- Scripts without a digest, from a `local` source or a `git` branch, may briefly differ between hosts until each has made its next check (§6.9).
- A changed environment variable (`env:`) reaches Linux and macOS runs only after Vigil is next started (§6.5.1); use `secret:` or `store:` for anything rotated.
- A secret given to a job is in its environment, readable while it runs by its own account and administrators (§6.5.4).

---

## 25. v1 Acceptance Criteria

Vigil v1 is ready when:

- [x] The supervisor runs on Windows PowerShell 5.1, Linux bash and macOS bash 3.2.
- [x] User-mode and system-mode installation work on all three platforms.
- [x] The one-line installers and the reviewed manual path work on all three platforms, verify checksums, and never overwrite `config/` or `scripts/` on upgrade.
- [x] `vigil uninstall` removes everything (or keeps `config/`, `scripts/` and `packs/` with `--keep-config`), and refuses a folder that is not a Vigil root.
- [x] A job added to `vigil.config` is scheduled without a restart, and a pointer file switches the instance to its fetched configuration.
- [x] Configuration and scripts are fetched from `local`, `git`, `https` and `sftp` sources; a failed fetch or an invalid candidate leaves the last valid configuration active, including across a restart.
- [x] For pinned sources, a script version changes on a host only when its configuration changes (a branch moves by design, §24); running jobs are never interrupted by an activation.
- [x] Hosts report their configuration revision, and the same revision means the same configuration and script content.
- [x] The config parser and validator behave identically on PowerShell and bash (shared conformance suite), and every example configuration in `tests/mocks/` validates, except `advanced/10-rejected.config`, which shows a rejection.
- [x] `run_every`, `run_at` (lists) and `run_on_days` schedule correctly, including missed-run handling.
- [x] Runners, the extension map, `{file}` substitution and direct execution work.
- [x] Per-job overrides follow §6.6 identically on PowerShell and bash, and `vigil precheck <job>` shows each effective value's source.
- [x] Standard, Nagios and explicit exit-code classification work.
- [x] Overlap policies are enforced, and no run is held back for any other reason.
- [x] Workers survive supervisor stop and restart on all three platforms.
- [x] Crashed, orphaned and identity-mismatched workers are handled per §11.3.
- [x] Corrupt or missing state never, by itself, causes a run to be killed or a duplicate run to start.
- [x] A live run is recognised from its run token and run id alone, with its state file deleted or corrupted.
- [x] A finished run whose final state was lost is reconciled from its spool file.
- [x] A reboot is recognised from the boot id and all prior runs are concluded.
- [x] A supervisor crash at any point of a launch never produces two runs; a worker that loses its claim never runs the job.
- [x] An interrupted fan-out never loses a destination or sends a partial file; every drop is counted.
- [x] The crash points of §22.4.1 drive the launch and fan-out tests on every platform.
- [x] Uncertain runs are held, reported every tick, resolvable by `vigil resolve`, and never killed; a held job stays held across supervisor restarts.
- [x] The supervisor never writes a state file whose worker may still be alive; it takes over writing only after proving the worker can no longer write.
- [x] `on_uncertain` `wait`, `replace` and `manual` behave per §11.4.
- [x] A reused PID can never authorise a termination.
- [x] Every test in §22.4 passes on Windows, Linux and macOS separately.
- [x] `max_runtime` terminates the whole process tree on all three platforms.
- [x] Invalid configuration is rejected safely, at startup and on reload.
- [x] `env:` enforcement rejects raw secrets.
- [x] Each job has its own log; `jobs.log` reflects every state.
- [x] Job-emitted metric lines are parsed and forwarded.
- [x] Nagios performance data is parsed, unit-normalised and forwarded.
- [x] The file backend and at least the Datadog, OTLP and Splunk backends work.
- [x] Backend failures do not block jobs; the spool is bounded.
- [x] Fault-injection tests cover §22.4.
- [x] `init`, installation and configuration are documented.
- [x] Optional log forwarding (§13.4) sends supervisor and job logs to an OTLP destination, resumes from its checkpoints after any restart, reports every gap, and never affects jobs, scheduling or metrics delivery.
- [x] Known limitations are published.

Not every backend type is required for v1. Reliable scheduling and supervision come before breadth of backends.

---

## 26. Future Development

- Bounded catch-up policies for missed runs.
- Per-job CPU and memory limits where the OS supports them for unprivileged users.
- Stronger process containment: Windows Job Objects and Linux cgroups (`systemd-run --scope`) for complete tree termination. Deferred from v1 because Job Objects need compiled code from PowerShell 5.1 and cgroup scopes differ between user and system mode; the run token and run id already establish ownership without them.
- Package-manager distribution: an MSI and winget once releases can be code-signed.
- Signature verification of configuration revisions (signed Git tags or commits, signed manifests) before activation.
- Log forwarding: more than one destination (§13.4).
- Per-host overrides of jobs received from a source.
- Further source types where they can be secured, such as FTPS or object storage, and archive sources that deliver a folder over `https`.
- Additional backend types.

None may compromise the simplicity or reliability of the supervisor.

---

## 27. Success Criteria

Vigil succeeds when an operator on a brand-new machine can:

1. Install it with native tools and no agent.
2. Point it at a script in any language.
3. Set a schedule.
4. Start the service.
5. See every run's outcome and the script's own metrics in the backend they already use.
6. Survive crashes and reboots without manual repair.
7. Never think about Vigil again.

---

## 28. Final Principle

Vigil must remain operationally boring.

**Small supervisor. Independent workers. Explicit state. Predictable recovery. Observable outcomes.**
