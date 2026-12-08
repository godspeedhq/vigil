# Contributing to Vigil

Thank you for helping. This guide is mostly about the scripts in [`packs/`](packs), which most contributions are, then briefly about Vigil itself.

You sign nothing and hold no keys. A contribution is a pull request: it is reviewed, it must pass every test, and once merged it is signed by the release pipeline: a script of Vigil's with the next Vigil release, a pack with the next packs release. A signature on a pack means the project reviewed what is in it, not that you vouched for it.

## How a script reaches a release

1. You open a pull request against `main`.
2. The tests run on Linux, macOS and Windows (PowerShell 5.1 and 7). `main` accepts nothing that has not passed all four, and nothing but a pull request: no direct pushes, no force-pushes, no deleting the branch.
3. A maintainer reviews it, against the checklist below, and merges it.
4. A release is built and signed only from a commit on `main` (the release workflows refuse any other), so nothing unreviewed is ever signed. A pack ships in a packs release (a `packs-<date>` tag), with no Vigil release needed: only a pack whose version went up is published again, so raise `version` in its `pack.config` with every change.

## Your first pack

A pack never touches Vigil itself: everything you write is under `packs/<name>/`, its page (`packs/<name>/README.md`) too, plus an entry in `packs/README.md`. You need a clone of this repository and bash (on Windows, Git Bash).

1. **Start it:**

   ```
   tools/new-pack.sh redis            # a job called status
   tools/new-pack.sh redis memory     # or name the first job
   ```

   This makes `packs/redis/pack.config` and the job's script for Linux, macOS and Windows, each with its header ready and a `TODO` wherever only you know the answer. A job that cannot run on a platform simply has no script there: delete it.
2. **Write the scripts,** to the rules below. More jobs are more `[job.<name>]` sections in `pack.config`, each with its scripts. Give `needs` a line for each thing the jobs need that Vigil cannot see, such as a database role: `vigil pack enable` shows it, with the secrets and `env` settings it reads from the jobs themselves. [`packs/base`](packs/base) and [`packs/nginx`](packs/nginx) are good examples.
3. **Write its page**, `packs/redis/README.md` (`new-pack.sh` starts it): what it reads, what it needs, how to turn it on, its jobs, what to alert on and how it was tested. A pack's page is the whole story of it, so someone who opens `packs/redis/` needs nothing else. [`packs/tomcat/README.md`](packs/tomcat/README.md) is a full one. Then **add an entry** `### redis` to [`packs/README.md`](packs/README.md): a line or two, and a link to its page. Then `python tools/pack-grid.py . redis` puts on it the grid of every metric and what good, watch and bad look like, from the scripts' headers; CI checks it stays what they say. The page is not in the pack's archive or its source digest: mending it needs no new version.
4. **Check it:**

   ```
   tools/check-pack.sh redis          # the rules: names, keys, headers, every script parses
   tools/check-pack.sh --run redis    # and runs each job here, through a throwaway Vigil (Linux, macOS)
   .\tools\Check-Pack.ps1 redis       # runs the Windows scripts the same way, in PowerShell
   ```

   Each failure says what to fix. `--run` turns the pack on with `vigil pack enable`, runs each job, and checks that every metric it prints is a number listed in `pack.config`. A job whose secret a throwaway Vigil does not have is skipped, and says which.
5. **Show it working,** for a pack that reads a service (a database, a web server): run it against the real thing, in Docker or wherever you have one, and keep the console output as evidence (below).
6. **Open a pull request** with the evidence. A pull request that changes packs only runs one job in CI, on Linux: `tools/check-pack.sh --run`, the licence and grid checks, and the packs built as a release, in about a minute; Vigil's own suites are not run for it, since a pack cannot break them.

## A pack in Java

Some packs carry Java: the [jvm](packs/jvm/README.md) and [kafka](packs/kafka/README.md) packs today, and any pack for an application that speaks JMX (Tomcat, Jetty, ActiveMQ). Everything above still holds. A Java pack has a few rules of its own, whether you are writing a new one or changing one of these.

- **Edit `tools/<pack>/`, never `packs/<pack>/` by hand.** A Java pack is written by its generator, `tools/<pack>/gen.py`: the scripts for every platform, `pack.config` and each script's header, from the sources beside it (`_client.java`, `_probe.tables`, and `examples.txt`, the real output each header shows). Change those, run `python tools/<pack>/gen.py .`, and commit the sources and the pack it wrote together. An edit made only in `packs/<pack>/` is lost the next time the generator runs.
- **Start from the probe, not from code.** An application that speaks JMX needs no Java of its own: its jobs are rows in `_probe.tables`, which the shared probe reads ([`tools/probe/DESIGN.md`](tools/probe/DESIGN.md) has the format), and its scripts run `_probe.jar` with them. Add a `_client.java` only for what a table cannot do: an API that needs the application's own library (Kafka's admin API), or work beyond JMX (the jvm pack's processes, the JVM's own counters, GC logs).
- **A client uses the probe's engine.** It is compiled with `_probe.jar` on its class path and run with both jars. It prints through `Jmx.say` and fails through `Jmx.fail`, as the jvm and kafka clients do, and reaches JMX only through `Jmx.connect`, as the jvm client does. Never write a JMX connection, a trust manager or TLS code of your own: that is the code that must never be wrong, and it lives once, in `tools/probe/Jmx.java`.
- **The probe is shared: change it on purpose.** Every pack's `_probe.java` must be `tools/probe/_probe.java`, byte for byte, and `tools/check-pack.sh` refuses a pack whose copy differs. To change the probe, edit `Jmx.java` or `Probe.java`, run `python tools/probe/gen.py .`, then the generator of every pack that carries it, and raise the version of each of them. A change only one pack needs belongs in that pack's client.
- **Nothing compiled in the repository.** The release builds the jars (`tools/release/client-jar.sh`) and writes their SHA-256 into the scripts in place of `@CLIENT_JAR_SHA256@` and `@PROBE_JAR_SHA256@`, and each script checks both before it starts Java. A copy straight from the repository has no jars and runs nothing, on purpose. To run your change, build a copy as the release does: copy `packs/<pack>/pack.config` and `packs/<pack>/<os>/*` into a folder of their own, then run `tools/release/client-jar.sh <folder>` with a JDK 17 or later, adding the libraries a client compiles against.
- **An application's library is never shipped.** A client that compiles against one lists it in `tools/<pack>/client.lib`. A `build` line names the oldest version the pack accepts, which the release compiles against. A `check` line names the newest, which CI compiles against too, so a method it removed fails a pull request and not a user's run. Each line gives the jar's Maven Central URL and SHA-256. Whoever installs the pack supplies the library, as the kafka pack's `KAFKA_HOME` does.
- **Java 11 to run, any Java to watch.** The jars are Java 11 bytecode, so the machine that watches needs Java 11 or later, a JDK or a JRE. The applications it watches may run on older Java: the jvm pack watches Java 8.
- **Read only.** Read attributes. Run an operation only when it reads (the jvm pack's search for deadlocks), and keep the pack working, with less, for a JMX user that may only read: say in the log what it could not read, and print the rest.
- **The JVM belongs to the jvm pack.** A pack for Tomcat or ActiveMQ reports the application: its requests, sessions, queues and pools. Heap, garbage collection, threads, CPU and open files are the jvm pack's. Advise installing it in `needs` and in the README section, and never repeat its metrics.
- **CI checks the Java a change can break.** A pull request touching `tools/<pack>/` or `packs/<pack>/` checks that pack, and one touching `tools/probe/` checks every pack that carries the probe. `tools/release/client-check.sh` compiles each client against every library in its `client.lib` and builds each platform's jars. Run it yourself first: `tools/release/client-check.sh <pack>`.
- **Evidence on a JRE too.** Besides the evidence against the real service, show the jars built twice with the same digests, every job run from the jars on a JRE (no compiler), and a jar changed by one byte refused. `tests/integration/backends/scripts/run-jvm.sh` and `run-kafka.sh` do all of this, and are models for a new pack's own.

## What a pack script must be

A pack is a folder in `packs/` with a `pack.config` and a folder of scripts for each platform, `linux/`, `macos/` and `windows/` ([SPECIFICATION.md](SPECIFICATION.md), section 18.10). A job runs `<job>.sh` on Linux and macOS and `<job>.ps1` on Windows.

- **Only what ships with the operating system.** bash 3.2 (macOS's) on Linux and macOS, Windows PowerShell 5.1 on Windows. No Python, no extra modules, nothing to install. A command the system may lack is checked for, and its absence reported, not assumed.
- **Read, never change.** A script reports on the machine. It never writes outside its own temporary files, starts or stops anything, or changes a setting.
- **Every platform it claims.** A job with a script for one platform only is left out on the others, and that is fine; but a script must work on every version the specification supports for its platform.
- **No secrets in the script.** A pack that needs a credential, such as a database login, takes it through a `secret:` reference in the job, with a read-only account, never in the script or its arguments.
- **Quick and bounded.** It finishes well within the job's `max_runtime`, and it handles a slow or missing data source by reporting it, not by hanging.
- **Exit 0 when it worked.** A high reading is not a failure. Exit 1 when the data cannot be read, with the reason on standard error.
- **Plain ASCII output,** as metric lines: `metric <name> <value> [key=value ...]`.

### Naming metrics

A job's `metric_name` in `pack.config` is the base (`system.cpu`), and each line the script prints adds its own part (`used_pct`), giving `system.cpu.used_pct`.

- Lower case, with words joined by `_`, and parts joined by `.`.
- The unit at the end of the name: `_pct` (0 to 100), `_bytes`, `_seconds`, `_count`. A total that only grows, such as bytes since boot, is reported as it stands, and its header says so and to graph it as a rate (as `network` does).
- A dimension, such as a disk or an interface, is a tag (`mount=/`, `iface=eth0`), never part of the name.
- `metrics` in `pack.config` lists every name the job can print.
- Names stay stable: renaming one breaks every dashboard built on it, so it needs a new name and the old one kept for a release.

### The header

Each script starts with the same header as the others in `packs/base/`:

- what it does, and how
- its metrics, with an example of its output
- what healthy, watch and act look like
- what it needs, and its exit codes
- the copyright, licence and disclaimer lines

CI checks that every script carries the licence and disclaimer.

### Tests and evidence

- **The checks, in CI.** A pull request that changes packs only is checked by `tools/check-pack.sh --run` on Linux: the rules, every script parsing (the PowerShell ones too), and each Linux job that needs no service run through a throwaway Vigil. Besides it, CI checks the licence lines and the grid, builds the packs as a release does, and checks a pack's Java (above); that is all. Run `tools/check-pack.sh --run` on macOS and `tools/Check-Pack.ps1` on Windows yourself, for the scripts you wrote for them; a change to Vigil itself runs them all in CI. A pack gets no CI job of its own: there will be many packs, and a broken one fails only its own runs, never Vigil.
- **The evidence, from you.** A pack that reads a service shows, before it is merged, that it works against the real service: its jobs run against a real server (in Docker is fine), their output, and the readings set beside what the service itself says. Show its bad states too, made on purpose where you can: the service down, a lock held, a replica stopped. Keep it as the postgres and mysql packs' is:
  - the run's console output in `tests/integration/backends/reports/runs/<date>/<host>/pack-<name>-<what>/console.txt`, with a header saying when, where, which Vigil commit and which versions of the service and its client; `tests/integration/backends/scripts/run-replication.sh` writes one, and is a model for a pack's own;
  - a few lines of that output on the pack's page (`packs/<name>/README.md`), with a link to the file.

  The site's Real systems pages show every run kept there.
- The postgres, mysql, redis, nginx and mssql packs are also tested against real servers in CI (`tests/integration/service-packs.sh`). That stays, but it is not the model: a new pack brings evidence instead.

## Review checklist

The maintainer merging a script checks:

- [ ] It only reads, and uses only what ships with each platform.
- [ ] It works on bash 3.2 and PowerShell 5.1: the pack check passes in CI, and the evidence covers each platform it has scripts for.
- [ ] A pack that reads a service comes with evidence of it working against the real service, kept in `reports/runs/` and shown on the pack's page, `packs/<name>/README.md`.
- [ ] Its metrics are named as above, listed in `pack.config`, and documented in its header.
- [ ] Any credential comes through a `secret:` reference, for a read-only account.
- [ ] It is bounded in time, and reports, rather than hides, a source it cannot read.
- [ ] It has the header, the licence and the disclaimer.
- [ ] A pack in Java: its sources in `tools/<pack>/` and the pack its generator wrote are committed together, no jar is committed, `client-check.sh` passes, any new JMX code is in the probe's engine and not a copy, and a change to the probe raises the version of every pack that carries it.

## Vigil itself

Changes to Vigil are welcome too, and follow the same path. The core is kept small on purpose and changes rarely; Vigil grows through packs and backends. How long review takes depends on what a change touches. A pack is reviewed against the checklist above. A change to Vigil itself is held to more, because every machine running Vigil runs it. A change to Vigil's core takes longest of all, for the reasons below.

```text
+-----------------------------------------------------------------+
| Packs: scripts that read a service                              |
|   reviewed against the checklist, with evidence from the real   |
|   service                                                       |
|   +---------------------------------------------------------+   |
|   | Vigil itself: both engines and the specification, with  |   |
|   |   tests that both engines must pass                     |   |
|   |   +-------------------------------------------------+   |   |
|   |   | The core: seven decisions, modelled and         |   |   |
|   |   |   proven in Lean, and checked against the       |   |   |
|   |   |   model by hand                                 |   |   |
|   |   +-------------------------------------------------+   |   |
|   +---------------------------------------------------------+   |
+-----------------------------------------------------------------+
  Review takes longer, and is held to more, towards the middle.
```

Vigil is written twice, in bash (`app/lib/posix/`) and PowerShell (`app/lib/windows/`), and the two must behave the same. For any change to Vigil:

- A change is made in both twins, or says why it applies to one.
- `tests/run-conformance.sh` and `tests/Run-Conformance.ps1` run the same cases through both, and must pass.
- Behaviour follows [SPECIFICATION.md](SPECIFICATION.md); a change of behaviour changes the specification in the same pull request.
- Secrets never appear in configuration, logs, state, the spool, command lines, temporary files or URLs.

### The core: the decisions with proofs behind them

A few decisions carry Vigil's promise. A mistake in one of them means a run lost, a run started twice, or a run reported as something it was not. Those decisions are written again as a mathematical model, in [`verification/vigil-lean`](verification/vigil-lean), and what the specification promises about them is proven there. The [proof register](verification/vigil-lean/docs/proof-register.md) says what is proven, and what is not.

| The decision | Specification | bash | PowerShell | Model |
| --- | --- | --- | --- | --- |
| When a job is due | §7.9 | `schedule.sh` | `Schedule.ps1` | `Schedule.lean` |
| Cron, the calendar and the shift | §7.2, §7.10 | `schedule.sh`, `validate.sh` | `Schedule.ps1`, `Validate.ps1` | `Cron.lean` |
| What a run was, after a crash or a restart | §11.3 | `recovery.sh` | `Recovery.ps1` | `Recovery.lean` |
| Overlapping runs | §8, §9 | `supervisor.sh` | `Supervisor.ps1` | `Overlap.lean` |
| What the spool keeps | §4.5 | `sender.sh` | `Sender.ps1` | `Spool.lean` |
| Which configuration is in force | §16.1, §16.3, §16.5 | `supervisor.sh` | `Supervisor.ps1` | `Reload.lean` |
| Starting a run: the supervisor and `vigil run` | §8 | `supervisor.sh`, `worker.sh`, `app/vigil` | `Supervisor.ps1`, `Worker.ps1`, `app/vigil.ps1` | `Launch.lean` |

A change to one of these decisions takes longer to review, and is held to more:

- **Say which decision it touches**, in the pull request.
- **It is checked against its model by hand.** The proofs are about the model, not the code: a change that moves the code away from the model leaves every proof standing, and no check can tell. So a maintainer reads the change beside the model, as the model was first written beside the code. Only recovery is also held by a test: the model's 960 cases run on both engines.
- **A change to what a model promises changes the model in the same pull request:** its definitions, its proofs and the proof register, with the specification.
- **You don't need to know Lean.** If you do, update the model yourself. If not, a maintainer updates it before the change is merged.
- **The Lean checks run on every pull request that touches these files**, so the model and its proofs are checked alongside your change.

A change elsewhere in these files, one that touches none of the decisions, is reviewed as any change to Vigil is.

## Licence

Contributions are made under the [Apache License 2.0](LICENSE), the project's licence. By opening a pull request you agree that your contribution is licensed under it.
