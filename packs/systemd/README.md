# The systemd pack

systemd units, read the way `systemctl` sees them. For each unit you list (a service, a timer, a socket, a mount), the pack reports whether it is up, its state and sub state, and for a service how many times systemd restarted it, how long it has run since it last started, and the memory it uses. For a timer: how long since it last fired, and whether the unit it fired last ended in success. And, whatever you list, **every unit in the failed state on the machine, by name**.

systemd keeps services running, and that is exactly what hides their trouble. A service that crashes every thirty seconds is restarted every thirty seconds: it is `active` nearly whenever you look. A nightly backup that fails every night belongs to a timer that is fine, `active (waiting)`, forever. A unit that failed on Tuesday sits in the failed state until someone runs `systemctl --failed`. The pack reads what tells: **restarts**, **time since it started**, **the last run's result**, and **the names of what failed**.

**It only reads.** `systemctl show` and `systemctl list-units`, which any account may run: Vigil's own account needs no rights over systemd, no sudo rule, no group.

**It does not repeat the base pack.** The base pack counts the failed units (`system.services.failed`); this one names them (`failed_unit`, one per unit), and reads the units you list. Use both, or this one alone.

1. `vigil pack enable systemd`, then in `vigil.config` set the job's `SYSTEMD_UNITS`: the units, separated by spaces.

   ```ini
   env = SYSTEMD_UNITS=nginx postgresql.service backup.timer docker.socket
   ```

   A name with no type is a service (`nginx` is `nginx.service`). Each unit is tagged `unit=<its full name>`. Left empty, the job reports the failed units only.

2. **List services that should run, and the timers of jobs that run now and then.** A `oneshot` service run by a timer is `inactive` between runs, as it should be: list its timer, which says when it last fired and how that run ended.

**A unit that is down is a reading**, `up 0` with its state, and the run succeeds: alert on it in your backend. A unit that does not exist reads `up 0 state=not_found`, so a typo shows rather than hides. A run fails only when this machine is not run by systemd, or systemd does not answer, and it says which.

## What it needs

| | Linux |
| --- | --- |
| On the Vigil machine | `bash`, `systemctl`, `awk`, `date` (every systemd machine has them) |
| systemd | any: the times are read as systemd 251 and later give them, or, before, read by `date` (tested: systemd 259) |
| Access | none: any account may read units. D-Bus, which every systemd machine runs: an account that is not root asks systemd through it |

Linux only: macOS has launchd and Windows its Service Control Manager. The base pack's `services` job reads those.

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `systemd_units` | For each unit listed: up or not, its state and sub state; for a service, restarts, time running and memory; for a timer, time since it last fired and whether that run succeeded. On the machine: each failed unit, by name. In all: the units, and those down | minute |

**`restarts_count` is the crash loop.** systemd's own count (`NRestarts`) of the times it restarted the service by its `Restart=` setting, since someone last started it by hand. A service whose count keeps rising is crashing and being brought back; one whose `active_seconds` is always small, the same.

**`timer_last_ok` is the job, not the timer.** A timer is `active (waiting)` whether or not what it runs works. `timer_last_ok 0`, with `result=exit-code` (or `signal`, `timeout`, `core-dump`), is the job failing; `timer_last_seconds` past its schedule is the timer not firing at all (`-1`: it never has).

**`failed_unit` names every failed unit**, the first 20, whether you listed it or not: `failed_unit 1 unit=backup.service`. When the unit recovers, or is reset (`systemctl reset-failed`), its line is gone.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `systemd.units`.

```text
+--------------------------------------------------------------------------------------------------+
| systemd_units   systemd.<metric>   every 1m                                                      |
+--------------------+-----------------------------------------------------------------------------+
| units              | the units in SYSTEMD_UNITS                                                  |
| units_down         | of those, how many are not up                                               |
| up                 | 1 when the unit is active, else 0; tagged unit=<its name>, state=<active,   |
|                    | inactive, failed, activating, deactivating, reloading, not_found> and       |
|                    | sub=<systemd's sub state: running, exited, waiting, listening,              |
|                    | auto-restart, dead...>                                                      |
| restarts_count     | for a service: the times systemd restarted it since it was last started by  |
|                    | hand (a running total)                                                      |
| active_seconds     | since the unit last became active, when it is                               |
| memory_bytes       | for a service: the memory it uses, where systemd counts it                  |
| timer_last_seconds | for a timer: since it last fired (-1: never)                                |
| timer_last_ok      | for a timer: 1 when the unit it fires last ended in success, else 0; tagged |
|                    | result=<systemd's word: success, exit-code, signal, timeout, core-dump...>  |
| failed_unit        | 1 for each unit in the failed state on this machine, tagged unit=<its       |
|                    | name>, the first 20                                                         |
| ..._not_shown      | how many a list left out past its limit (units; the limit is in the         |
|                    | script's header)                                                            |
+--------------------+-----------------------------------------------------------------------------+
| GOOD  up 1 for every unit; restarts_count steady; timer_last_ok 1; timer_last_seconds within its |
|       schedule; no failed_unit.                                                                  |
| WATCH restarts_count rising (a crash loop, or a service killed and brought back); active_seconds |
|       always small (the same); memory_bytes growing run after run.                               |
| BAD   up 0 (state says why: failed, or inactive for a service that should run, or not_found);    |
|       timer_last_ok 0 (the job it runs is failing); timer_last_seconds past its schedule (it is  |
|       not firing); any failed_unit.                                                              |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the units made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `systemd.up` (by `unit`) | 1 |  | 0 for a unit that should run: `state` says why | `state=failed` (a service that fails at once), `state=inactive` (one installed and not started), `state=not_found` (one that does not exist) |
| `systemd.failed_unit` (by `unit`) | None |  | Any | `broken.service`, and `backup.service` (the failing job of a timer) |
| `systemd.restarts_count` (by `unit`) | Steady | Rising | Rising fast: a crash loop | 2 and climbing for the service that exits after 2 seconds, while it read `up 1` |
| `systemd.timer_last_ok` (by `unit`) | 1 |  | 0: the job it runs is failing | 0 with `result=exit-code` for `backup.timer`; 1 for `nightly.timer` |
| `systemd.timer_last_seconds` (by `unit`) | Within its schedule | Past its schedule | Far past it: the timer is not firing | 3 for the timers firing every 20 seconds; -1 for the one due in 2099 |
| `systemd.active_seconds` (by `unit`) | Growing | Always small: restarting | | 1 just after a restart by hand; 2 for the crash loop |
| `systemd.memory_bytes` (by `unit`) | Its habit | Growing run after run |  | 200704 for a service that sleeps |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-28 by `tests/integration/backends/scripts/run-systemd.sh`, against `compose.systemd.yaml`: **Fedora 44 with systemd 259 as its first process** (in a container, privileged, as systemd in a container needs), with units in each kind of trouble: a service running; one installed and not started; one that fails at once; one that exits after 2 seconds and is restarted every second, for ever; a timer whose service succeeds and one whose service fails, each every 20 seconds; a timer not due until 2099; a socket; and a name that does not exist. The pack ran as `vigil`, an account with no rights over systemd.

- **On Fedora**: each unit's reading checked: running, never restarted, its time and memory; inactive; failed; the crash loop restarted again and again while it read `up 1`; the good timer fired within 25 seconds and its service succeeded; the bad one fired and its service failed with `exit-code`; the one due in 2099 never fired, with no last result; the socket listening; the missing name, a service, not found. The failed units named: the one that fails, and the timer's job, not the crash loop (systemd is restarting it). With no units listed, the failed units still named. A service restarted by hand: its time running started again (1 second). Where systemd does not run: the job fails, and says so. And with D-Bus stopped, it fails and says systemd did not answer. **16 passed, 0 failed**; then `service-packs.sh` through Vigil, in the machine as `vigil` (enable, what it asks for, that the base pack counts the failed, precheck, the job, every unit counted, the failed unit named, the metrics in the backend, the failed ones too): **10 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/fedora/pack-systemd/console.txt)).

**What the run taught the pack:**

- **systemd's view needs D-Bus for an account that is not root.** The first run, in a machine with no D-Bus, printed no unit at all and still succeeded: silence that looked like health. The job now fails when systemd does not answer, and says why (`Failed to connect to system scope bus`); the test machine runs D-Bus, as every real one does, and the test stops it on purpose at the end.
- **A crash loop reads `up 1`.** The service that exits every 2 seconds was `active (running)` when the job looked, with its restarts at 2 and climbing. `up` alone would have called it healthy.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
