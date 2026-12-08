# Vigil

**Vigil keeps watch over your scripts.**

**Documentation:** [godspeedhq.github.io/vigil](https://godspeedhq.github.io/vigil/): the specification, command reference, error codes and examples, generated from this repository.

Vigil runs your scripts on a schedule, like cron or Task Scheduler, on Windows, Linux and macOS alike. It sees every run through to the end, keeps an honest record of each, and sends what happened to the tools you already use. There is nothing to compile and no runtime to install: Windows PowerShell 5.1 on Windows, and bash 3.2 or later on Linux and macOS. The only binary in the project is NSSM, used on Windows to register a service.

```text
   your scripts            Vigil                         your observability stack
 +-------------+    +--------------------+          +------------------------------+
 | disk.sh     |    | schedules them     |  metrics | Prometheus / node_exporter   |
 | backup.sql  |--->| runs and supervises|--------->| Datadog, OTLP, Splunk, ...   |
 | check.ps1   |    | records every run  |   logs   | (dashboards, alerts, search) |
 | Report.jar  |    | forwards evidence  |--------->|                              |
 +-------------+    +--------------------+          +------------------------------+
```

Vigil runs the work, records the work, and forwards the evidence.

It isn't a monitoring system: it doesn't store metrics, draw graphs or decide what's wrong. But it can tell you what your scripts found, not just that they ran: its [packs](#packs) are tested checks for common services, and what they find goes to the monitoring you already have. Storage, dashboards and alerting stay with the tools built for them. ([Why so many packs, then?](WHY.md#why-so-many-monitoring-packs-then))

**When a job fails:** [a walkthrough](FAILURES.md) follows a job that fails at 3 AM, from the failure through the investigation to the rerun, then shows what Vigil does when a script hangs, crashes, is orphaned or never runs, all with real console output.

> **Status: 1.5 (1.5.19, released 2026-12-08).** Every v1 acceptance criterion ([§25](SPECIFICATION.md#25-v1-acceptance-criteria)) is met and tested. Scheduling, supervision, recovery, service registration, the installers and packages, self-update, the `file`, Datadog, OTLP and Splunk metrics backends, a webhook and an Atom feed (RSS readers open it too) that say when a job starts failing or recovers, fetching configuration and scripts from git, https, sftp and local sources, secret stores, and forwarding Vigil's own logs work end to end on Linux, macOS and Windows 11. Windows Server 2016 to 2025 are tested, with caveats ([Windows](#windows)), and other metrics backends are planned, not built. [Packs](#packs) are released on their own: 58 of them, from the base pack to databases, message brokers, web servers and backups, each tested against the real product. See [What works today](#what-works-today) for what each is tested against.

---

## Contents

- [Why Vigil](#why-vigil)
- [When a job fails](FAILURES.md): what Vigil records, and how to investigate and recover
- [Guiding principles](#guiding-principles)
- [What works today](#what-works-today)
- [Install](#install): [Linux](#linux), [macOS](#macos), [Windows](#windows)
- [Update](#update)
- [Try it from a clone](#try-it-from-a-clone)
- [How it works](#how-it-works)
  - [The big picture](#the-big-picture)
  - [One tick of the supervisor](#one-tick-of-the-supervisor)
  - [The life of a run](#the-life-of-a-run)
  - [Evidence: how Vigil knows a run is alive](#evidence-how-vigil-knows-a-run-is-alive)
  - [Recovery: what the supervisor concludes](#recovery-what-the-supervisor-concludes)
  - [Stopping a run that overruns](#stopping-a-run-that-overruns)
  - [Uncertain runs](#uncertain-runs)
  - [Scheduling: slots and cursors](#scheduling-slots-and-cursors)
  - [The spool and the sender](#the-spool-and-the-sender)
  - [Being told when a job fails](#being-told-when-a-job-fails)
- [Packs](#packs)
- [Writing jobs](#writing-jobs): [where your scripts go](#where-your-scripts-go)
- [Configuration](#configuration)
- [Commands](#commands)
- [Files on disk](#files-on-disk)
- [Repository layout](#repository-layout)
- [Testing](#testing)
- [Design rules](#design-rules)
- [Contributing](#contributing)
- [Licence](#licence)

---

## Why Vigil

The name Vigil comes from the idea of keeping watch. Just as a vigil is a period of watchfulness, Vigil watches over your scripts, tracking their execution, detecting failures and reporting what happened.

Vigil began with a practical problem: a reliable way to run and monitor operational scripts on Windows servers hosting a database, where PowerShell was already there and introducing another monitoring agent would have meant more approvals. Rather than add another dependency, I built on the tools already available, and wondered whether other people run into the same constraints.

It isn't here to replace the schedulers, collectors and observability tools you already use. If they meet your needs, keep using them. Vigil is simply another option, and it can sit alongside them: sending its telemetry through your OpenTelemetry Collector, or straight to Datadog, Splunk or a Prometheus-based stack.

The whole story, and where Vigil fits beside cron, Telegraf and OpenTelemetry: **[Why Vigil?](WHY.md)**

## Guiding principles

Most hosts already have a scheduler (cron, Task Scheduler, launchd). What they lack is supervision: knowing that a job ran, how long it took, how it ended, whether it is stuck, and having that reach a dashboard without a bespoke wrapper around every script.

Vigil's guiding rules:

- **Native and dependency-free.** Only the platform's own shell and tools. A host that can run a script can run Vigil.
- **Never run twice by accident.** A crash, a restart, a reboot or a damaged state file never produces a duplicate run. Every run leaves independent pieces of evidence, and Vigil acts only on what the evidence proves.
- **Never kill what it cannot prove is its own.** A run is stopped only when its process is proven to belong to it. A reused PID can never authorise a kill.
- **Workers outlive the supervisor.** Stopping, upgrading or crashing the supervisor never stops a running job.
- **Same behaviour everywhere.** The bash and PowerShell implementations are twins, held to byte-identical results by a shared test suite.
- **Local first.** Everything works without a network. Remote configuration, scripts, metrics and logs are optional layers on top.

---

## What works today

"Done" means built and tested. The last column says against what: **the suites** are the conformance and integration tests, run in CI for every pull request on Linux, macOS and Windows (PowerShell 5.1 and 7), against local mocks where a network service is involved. **Real** means a run against the genuine product, recorded in [the test reports](tests/integration/backends/reports/).

| Area | Status | Tested against |
| --- | --- | --- |
| Configuration parsing and validation, with errors by line and code | Done | The suites |
| Scheduling: `run_every`, `run_at`, `run_on_days`, `cron`, missed runs, `late_start_window` | Done | The suites |
| Every due run starts at its time, with no concurrency ceiling; overlap `skip` / `queue_one` | Done | The suites |
| Workers: runners, arguments, environment, stdout/stderr capture, job logs | Done | The suites |
| Outcomes: `standard`, `nagios`, explicit exit-code lists | Done | The suites |
| Metrics from job output: `metric` lines and Nagios performance data | Done | The suites |
| Supervisor: tick loop, hot reload, single-instance lock, `jobs.log` | Done | The suites |
| Recovery from crashes, restarts, reboots and damaged state | Done | The suites (crashes and restarts simulated) |
| `max_runtime` with ownership-checked process-tree termination | Done | The suites |
| Uncertain runs: recovery records, `on_uncertain`, `vigil resolve` | Done | The suites |
| Spool with write-ahead fan-out, size cap, per-backend backoff | Done | The suites; against real backends by hand on Fedora (`tests/integration/backends`) |
| Backend: `file` (Prometheus text format, for node_exporter / windows_exporter) | Done | The suites |
| Backend: `otel` (OTLP/HTTP JSON) | Done | The suites; real: Grafana LGTM, Prometheus, Mimir, the OpenTelemetry Collector, Alloy, Uptrace and others, on Linux; LGTM on macOS and Windows too |
| Backend: `splunk` (HTTP Event Collector) | Done | The suites; real: Splunk Enterprise 10.6, on Linux |
| Backend: `datadog` (Series API v2) | Done | The suites, against a mock only: never run against Datadog itself |
| Backend: `webhook` (a JSON post when a job's outcome changes, for chat tools and anything else) | Done | The suites, against a mock |
| Backend: `feed` (an Atom feed on disk when a job's outcome changes, for a feed reader) | Done | The suites; real: Thunderbird on Windows 11 ([report](tests/integration/backends/reports/runs/2026-12-02/feed/REPORT.md)) |
| Backends: the rest | Planned, not built | |
| `vigil precheck`: every configuration problem, pre-flight checks, effective settings | Done | The suites |
| `vigil doctor`: what Vigil's runs cost here, how fast a shell starts, who besides their owners can change what it runs, and on Windows .NET's native images, Defender and PowerShell's logging policies | Done | The suites; real machines: Fedora 44, Intel macOS 12, Windows 11 |
| `vigil config`: edit the configuration like `crontab -e`, saved only when valid | Done | The suites |
| Service registration: systemd, launchd, NSSM (system mode) and user mode; `start`, `stop`, `status` | Done | The suites; real machines: Fedora 44, Intel macOS 12, Windows 11, Windows Server 2016 |
| `vigil init` (a starting configuration) and `vigil uninstall` | Done | The suites |
| One-line installers (`install.sh`, `install.ps1`), release archives with SHA-256 checksums | Done | The suites; releases installed on the real machines above |
| `vigil self update`: verified, rolls back if the new version does not run, keeps your configuration, scripts and running jobs | Done | The suites; releases updated on the real machines above |
| `[vigil] version`: the configuration names the release, and a fleet follows it up or down | Done | The suites; a 10-host test fleet on 2026-11-05 (7 Debian containers on Fedora 44, Intel macOS 12, two installs on Windows 11, over git, https, sftp and local sources), on test builds: a canary, the fleet, a downgrade, a release not yet published, one that does not run, and `vigil self update` refused ([the record](tests/integration/fleet/reports/2026-11-05/console.txt)) |
| A copy of the releases: `release_url`, with or without a login, and `release_path` | Done | The suites; real: Artifactory OSS 7.77 over plain http on one Fedora machine. `release_path`: a local folder, and on Windows `\localhost`; never a real SMB or NFS server |
| Fetching configuration and scripts from git, https, sftp and local directories or shares: digests, atomic activation, last good configuration | Done | The suites; real: Gitea, nginx and OpenSSH, from Linux, macOS and Windows |
| Forwarding Vigil's own logs over OTLP, Splunk HEC or Datadog's logs intake, with checkpoints, backoff and reported gaps | Done | The suites; real: OTLP (Loki, LGTM and others) and Splunk. Datadog's logs intake against a mock only |
| Log retention: `retain_days`, `log_retain_days` | Done | The suites |
| Per-file log size cap: `max_file_mb` | Done | The suites |
| Secrets for jobs: `env:`, `secret:` (Vigil's store, `vigil secret`), `store:` with a `helper` | Done | The suites |
| Secret stores: HashiCorp Vault, Azure Key Vault, AWS Secrets Manager, GCP Secret Manager, over HTTPS with curl (and openssl) or .NET | Done | Real: HashiCorp Vault and OpenBao, from Linux, macOS and Windows. Azure, AWS and GCP against emulators only, which accept any credential: their sign-in has never met the real cloud |
| Packages: `.deb`, `.rpm`, Homebrew, Scoop | Done | The suites (`.deb` and `.rpm` installed, upgraded and removed in containers; the Homebrew formula on macOS); real machines: [Packages](packaging/README.md) |
| `vigil pack`: a signed index, `search`, `install`, `enable`, `update`, `verify`, `download` for a machine offline, `config` for a fetched configuration | Done | The suites |
| The packs: 58, each with jobs for the platforms its page names | Done | Every pack checked and its scripts run in CI; PostgreSQL, MySQL, MariaDB, Valkey, Redis, nginx and SQL Server for real in CI; every service pack against the real product (most in Docker on Fedora, read from Linux, macOS and Windows), recorded in [the test reports](tests/integration/backends/reports/runs/) |

---

## Install

One command per platform. The installer:

1. Checks the prerequisites.
2. Downloads the latest release and verifies its SHA-256 before using it.
3. Unpacks it and puts `vigil` on your `PATH`.
4. Writes a starting configuration (`vigil init`) and registers the service.

Run it again to upgrade: only Vigil's own code is replaced, and your configuration and scripts are never touched.

Each platform has two modes:

- **User mode**, as yourself, with no admin rights. Vigil runs while you are logged in. It's good for trying Vigil out.
- **System mode**, with `sudo` or an elevated prompt. Vigil runs at boot as a service. It's the mode for servers.

You get system mode when you run the installer as root or from an elevated prompt, and user mode otherwise.

### Linux

Any distribution with systemd. It needs `bash`, `curl`, `tar`, `gzip` and `systemd`, which most have already.

```sh
# System mode: /opt/vigil, the vigil.service unit, run by a "vigil" account
curl -fsSL https://github.com/godspeedhq/vigil/releases/latest/download/install.sh | sudo sh -s -- --system

# User mode: ~/.local/share/vigil, a systemd --user unit
curl -fsSL https://github.com/godspeedhq/vigil/releases/latest/download/install.sh | sh
# Keep it running after you log out (some distributions need admin for this, once)
loginctl enable-linger "$USER"
```

In user mode, the command goes in `~/.local/bin`; the installer says so if that folder isn't on your `PATH`.

### macOS

Nothing to install first: bash 3.2, curl and launchd come with macOS.

```sh
# System mode: /opt/vigil, a LaunchDaemon that runs at boot
curl -fsSL https://github.com/godspeedhq/vigil/releases/latest/download/install.sh | sudo sh -s -- --system

# User mode: ~/.local/share/vigil, a LaunchAgent that runs while you are logged in
curl -fsSL https://github.com/godspeedhq/vigil/releases/latest/download/install.sh | sh
```

### Windows

Windows PowerShell 5.1 is enough. It's built into Windows 10 and 11 and Windows Server 2016 and later. Server 2016 is the floor: Server 2012, 2012 R2 and 2008 R2 are not supported. Tested so far: Windows 11, GitHub's Server 2025 runner, and Server 2016, 2019, 2022 and 2025 on a physical machine (with the caveats in the record). Windows 10 is expected to work but not yet tested ([the record](tests/integration/backends/reports/windows-compatibility.md)). PowerShell 7 works too, but is never required.

```powershell
# System mode, from an elevated prompt: C:\ProgramData\Vigil, the "Vigil" service
# User mode, from an ordinary prompt: %LOCALAPPDATA%\Vigil, started at logon
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://github.com/godspeedhq/vigil/releases/latest/download/install.ps1 | iex

# With options, such as running the service on PowerShell 7:
& ([scriptblock]::Create((irm https://github.com/godspeedhq/vigil/releases/latest/download/install.ps1))) -System -ShellHost pwsh
```

In user mode nothing restarts Vigil if it stops, so use system mode on a server. Afterwards, close every terminal window, all of Windows Terminal included, and open a new one: Windows Terminal hands each new tab the `PATH` it started with, so `vigil` is not found until it restarts.

**If Vigil keeps the CPU busy on a Windows server,** check .NET's native images first. Every run starts Windows PowerShell, which normally takes about a third of a second. Without the native images each start compiles .NET itself first, which takes seconds of CPU, and a server running the base pack can sit at 100% for most of every minute. A fresh Windows Server install doesn't have them yet. A .NET update through Windows Update throws them away and queues new ones for when the machine is idle, which a machine kept busy may never be. `vigil doctor` checks for this. The supervisor logs a warning when it starts, and `vigil status` shows one:

```text
warning: Windows PowerShell starts without .NET's native images: every start compiles .NET itself; ...
```

To build them, run this once from an elevated prompt. It says what it will run and asks first, then takes a few minutes at full CPU, saying it's still going every 30 seconds:

```powershell
vigil doctor --fix
```

It measures a PowerShell start before and after. It runs Microsoft's own tool, the same two commands you can run yourself:

```powershell
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\ngen.exe" executeQueuedItems
& "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\ngen.exe" executeQueuedItems
```

Then `vigil doctor` should show `powershell.exe` starting in well under a second. On a Server 2025 test machine, building them with those two commands took about 12 minutes and brought a PowerShell start from 10.9 s to 0.3 s (6.3 CPU s to 0.5), and the 100% CPU each minute down to about 10 seconds of it.

### Check that it works

```sh
vigil status     # the service, and the jobs it runs
vigil precheck   # checks the configuration and everything it needs
vigil doctor     # what Vigil costs here, and whether the machine slows it down
vigil about      # the version, and where Vigil is installed
```

Then add what you need: `vigil pack search` shows the [packs](#packs) you can install, and [Writing jobs](#writing-jobs) adds your own scripts.

Run `vigil precheck` after every edit to the configuration. A running Vigil rejects a bad edit and keeps the last good configuration, but one that starts (after a reboot, say) with a bad file stops and says why, until the file is fixed.

### Installer options

| `install.sh` | `install.ps1` | |
| --- | --- | --- |
| `--user`, `--system` | `-User`, `-System` | The mode; by default system as root or elevated, user otherwise |
| `--prefix <dir>` | `-Prefix <dir>` | Another install root |
| `--version <v>` | `-Version <v>` | A release other than the latest |
| `--archive <file>` | `-Archive <file>` | Install a downloaded archive; `SHA256SUMS` must be beside it, and `SHA256SUMS.sig` when there is a key |
| `--key <file>` | `-Key <file>` | The release key to check `SHA256SUMS.sig` with; an upgrade uses the installed one |
| `--instance`, `--backend` | `-Instance`, `-Backend` | Passed to `vigil init` |
| `--account <name>` | `-ShellHost powershell \| pwsh` | The service account (Linux, macOS); the PowerShell the service runs on (Windows) |
| `--no-init`, `--no-service` | `-NoInit`, `-NoService` | Skip a step |
| `--update-by <who>` | `-UpdateBy <who>` | System mode: let this account update Vigil without admin rights |

With `sh`, options go after `sh -s --`, as in `curl ... | sudo sh -s -- --system --backend file,datadog`.

### Without piping a script into a shell

If your organisation doesn't allow piping scripts into a shell, or the machine has no internet access:

1. From the [releases page](https://github.com/godspeedhq/vigil/releases), download the archive (`vigil-<version>.tar.gz` for Linux and macOS, `vigil-<version>.zip` for Windows), `SHA256SUMS`, `SHA256SUMS.sig` and the installer (`install.sh` or `install.ps1`), all into one folder.
2. Get the release key, [`app/release-key.pem`](https://raw.githubusercontent.com/godspeedhq/vigil/main/app/release-key.pem), once, and keep your own copy.
3. Read the installer. It's the same one the one-line command runs.
4. Run it with the archive and the key. Before it changes anything, it checks that the release key signed `SHA256SUMS`, and that the archive matches `SHA256SUMS`:
   - Linux and macOS: `sudo sh install.sh --system --archive vigil-<version>.tar.gz --key release-key.pem`
   - Windows, from an elevated prompt: `powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -System -Archive .\vigil-<version>.zip -Key .\release-key.pem`

To upgrade this way, leave out `--key`: the installer checks the signature against the key of the Vigil already installed. `SHA256SUMS.sig` is still needed.

### Package managers

From Vigil 0.5.0, each release has a `.deb` and an `.rpm` for Linux, on the [releases page](https://github.com/godspeedhq/vigil/releases) and in `SHA256SUMS`:

```sh
# Debian, Ubuntu
sudo apt install ./vigil_<version>-1_all.deb

# Fedora, RHEL, Rocky, Alma
sudo dnf install ./vigil-<version>-1.noarch.rpm
sudo systemctl enable --now vigil    # Fedora and RHEL leave a new service off
```

The package puts the program in `/usr/lib/vigil` and keeps everything else in `/opt/vigil`, the same place as the install script, so the paths in this README hold either way. It creates the `vigil` account, writes a starting configuration (the host name, metrics to a file, the base pack) when there is none, and installs the `vigil` systemd service. Update by installing the newer package the same way; `vigil self update` says so. Removing the package (`sudo apt remove vigil`, `sudo dnf remove vigil`) stops the service and keeps `/opt/vigil`; `sudo apt purge vigil` removes that too.

If the install script put Vigil on the machine before, the package keeps its configuration, scripts and packs, and prints the three commands that switch the service over.

From Vigil 0.5.1, Homebrew (macOS and Linux; on Intel Macs see [Packages](packaging/README.md)) and Scoop (Windows) install it too, from Vigil's own tap and bucket:

```sh
# Homebrew
brew install godspeedhq/vigil/vigil
brew services start vigil            # runs it now and at every login
```

```powershell
# Scoop
scoop bucket add vigil https://github.com/godspeedhq/scoop-vigil
scoop install vigil
vigil service install --user         # starts it at every logon
```

Homebrew keeps everything else in `$(brew --prefix)/var/vigil`, and Scoop in `~\scoop\persist\vigil`; both write a starting configuration there when there is none, and keep it when Vigil is removed. Update with `brew upgrade vigil` or `scoop update vigil`: a running supervisor picks up the new version by itself. One difference: under `brew services`, stopping the service ends running jobs too, where every other install lets them finish.

[Packages](packaging/README.md) shows each one installing, updating and refusing what it leaves to the package manager, with console output from real machines. MacPorts is written and tested, and waits to go into the MacPorts ports tree ([backlog 30](backlog/fixed/30_package_managers.md)); an MSI and winget wait for code signing ([backlog 12](backlog/12_windows_code_signing.md)).

### Remove

`vigil uninstall` lists what it will remove and asks first. `--keep-config` keeps `config/`, `scripts/` and `packs/`. A `.deb`, `.rpm`, Homebrew or Scoop install is removed with its package manager instead.

## Update

```sh
vigil self update           # to the latest release
vigil self update --check   # only say whether there is one
vigil version               # what is installed
```

A user install needs no admin rights. For a system install, use `sudo` on Linux and macOS and an elevated prompt on Windows. You can grant that once: installing with `--update-by <user or %group>` (Linux, macOS) or `-UpdateBy <account or group>` (Windows) lets that account run `vigil self update` itself, to the latest release or to the version its configuration names, and nothing else with admin rights.

Only Vigil's own code is replaced: your configuration, scripts, packs, state, spool and logs are left alone. The service is not restarted: the supervisor sees the new version within seconds and replaces itself in place, keeping its process id, while running jobs finish under the code they started with. If the new version does not come up, the old one is put back. Re-running the one-line installer does the same job.

Updates happen when you run them, or when your configuration names a version (below). `vigil status`, `vigil version` and `vigil precheck` tell you at a terminal when one is available; `VIGIL_NO_UPDATE_CHECK=1` turns that off.

### A fleet: the version in the configuration

Put the release a machine should run in its configuration, and Vigil updates or downgrades itself to it. With a configuration fetched from a [source](#sources), the whole fleet follows one line:

```ini
[vigil]
instance = db-windows
# Change it to update or downgrade; remove it to go back to manual updates.
version  = 1.5.19
```

- Vigil compares it with what is installed and moves only when they differ. Jobs keep running across the update.
- A release that is not there yet, or can't be downloaded, is logged, and tried again every 5 minutes. Vigil keeps what it has.
- A release that does not run is rolled back and logged, and not tried again until you change the line. Going back past a data format change is refused the same way.
- While the line is set, `vigil self update` refuses and tells you to change the line. Remove the line to update by hand again.
- Vigil never writes to your configuration: `vigil version` and `vigil status` show what is running, and `vigil status` says when it is not yet the version you asked for.
- Roll out with canaries: point a few machines at their own `config_file` with the new version, then move one group's file at a time.

### A fleet that doesn't reach GitHub

Keep a copy of the releases on a server of your own (Artifactory, Nexus, a web server), and name it in the configuration:

```ini
[vigil]
release_url = https://artifacts.example.com/vigil
```

Self updates, the update notices, `vigil pack` and the version in the configuration then download from there and never ask GitHub. The copy has GitHub's layout:

```text
https://artifacts.example.com/vigil/releases/download/v1.1.0/vigil-1.1.0.tar.gz
                                                            /vigil-1.1.0.zip
                                                            /install.sh, install.ps1
                                                            /SHA256SUMS, SHA256SUMS.sig
https://artifacts.example.com/vigil/releases/latest/VERSION   one line: 1.1.0
https://artifacts.example.com/vigil/releases/download/packs-2026.11.20/packs.index, packs.index.sig
                                                                      /vigil-pack-postgres-1.2.0-linux.tar.gz, ...
https://artifacts.example.com/vigil/packs/latest/RELEASE      one line: packs-2026.11.20
```

The packs part is needed only for `vigil pack`. The index names the release each pack version's archive is in, so keep the archives of the versions you serve under their own releases.

Copy each release's files unchanged: Vigil checks that they're signed by the release key it already has, so a changed file is refused, wherever it comes from. Nor will a copy whose `VERSION` names an older release move a machine back. Only a version you ask for does that, with `--version` or `version =`. A fleet that sets `version =` doesn't need the `VERSION` file at all.

To install a new machine from the copy, download the files from it and use the [reviewed path](#without-piping-a-script-into-a-shell), with `--archive` and `--key`.

If the server needs a login, as most company servers do, give Vigil a header to send with each request, its value kept in Vigil's secret store:

```ini
[vigil]
release_url          = https://artifacts.example.com/artifactory/vigil
release_header_name  = Authorization
release_header_value = secret:VIGIL_RELEASES_AUTH
```

```sh
printf 'Bearer %s' "$TOKEN" | sudo -u vigil vigil secret set VIGIL_RELEASES_AUTH --stdin
```

Set it as the account the service runs as (`vigil` here; on macOS, root, so plain `sudo`; on Windows, from an elevated prompt), like any other secret: the service checks for updates as that account, and with `--update-by` root reads the same secret to install.

The secret is the header's whole value: `Bearer <token>` for an Artifactory or GitLab token, `Basic <base64 of user:password>` for Nexus or basic auth. Vigil sends it only to `release_url`, never puts it on a command line, and doesn't follow a redirect while it's set, so the header can't be passed on to another server. Without a header, the server has to allow anonymous read.

**Or a folder.** If every machine can reach a file share, skip the web server and name the folder instead, with the same layout inside:

```ini
[vigil]
release_path = /mnt/releases/vigil          # Linux, macOS: a folder, or a share mounted there
release_path = \\fileserver\releases\vigil  # Windows: a UNC path
```

Set one of `release_url` and `release_path`, not both. The files are checked the same way, so a share many people can write to still can't slip in a changed release. Vigil reads the folder as the account it runs as. A Windows service running as LocalSystem reaches a share as the computer's account (`DOMAIN\HOST$`) and has no mapped drive letters, so use a UNC path that account may read. On Linux and macOS, mount the share at boot.

## Try it from a clone

You can also run Vigil straight from a clone: every command takes `--root` (`-Root` on Windows), the folder holding `config/`, `state/`, `logs/` and so on.

The fastest start is `vigil init`, which writes a commented configuration with runners for the shells it finds, your backends and the base pack's jobs: `app/vigil --root ~/vigil-demo init` (add `--backend file,datadog` and `--instance <name>` to skip the questions). The steps below build the same thing by hand.

**1. Make a root and a job.**

```sh
mkdir -p ~/vigil-demo/config ~/vigil-demo/scripts
cat > ~/vigil-demo/scripts/disk.sh <<'EOF'
used=$(df -P / | awk 'NR==2 { sub("%", "", $5); print $5 }')
echo "metric root_used_pct $used"
EOF
```

**2. Write `config/vigil.config`.**

```ini
[vigil]
instance = demo

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.disk]
metric_name = os.disk
file        = scripts/disk.sh
run_every   = 1m
max_runtime = 30s
```

**3. Check it, run the job once, then start the supervisor.**

```sh
cd vigil                                   # the clone
app/vigil --root ~/vigil-demo precheck     # every problem, changing nothing
app/vigil --root ~/vigil-demo run disk     # one run, in the foreground
app/vigil --root ~/vigil-demo supervise    # tick until stopped (Ctrl+C)
```

On Windows the steps are the same, with a Windows job. For example, `scripts\disk.ps1` run through a `powershell.exe` runner mapped to `.ps1` (see [`tests/mocks/simple/windows.config`](tests/mocks/simple/windows.config)):

```powershell
.\app\vigil.ps1 -Root C:\vigil-demo precheck
.\app\vigil.ps1 -Root C:\vigil-demo run disk
.\app\vigil.ps1 -Root C:\vigil-demo supervise
```

**4. Look at the results.**

```text
~/vigil-demo/logs/supervisor/jobs.log      what every job is doing, rewritten every tick
~/vigil-demo/logs/jobs/disk/<date>.log     each run's start, output and end
~/vigil-demo/state/jobs/disk.state         the last run, as recorded
~/vigil-demo/metrics/vigil.prom            metrics, ready for node_exporter's textfile collector
```

```text
# TYPE os_disk_root_used_pct gauge
os_disk_root_used_pct{host="web01",instance="demo",job="disk",os="linux"} 41
# TYPE os_disk_runs_total counter
os_disk_runs_total{host="web01",instance="demo",job="disk",os="linux"} 12
# TYPE os_disk_succeeded_total counter
os_disk_succeeded_total{host="web01",instance="demo",job="disk",os="linux"} 12
```

**5. Run it as a service.**

`vigil service install` runs the pre-flight checks, registers nothing if one fails, then registers the supervisor and starts it. Stopping or removing the service stops only the supervisor; jobs that are running carry on.

```sh
app/vigil --root ~/vigil-demo service install             # user mode: systemd --user, or a LaunchAgent
sudo /opt/vigil/app/vigil service install --system        # system mode, root /opt/vigil
app/vigil --root ~/vigil-demo status                      # the service's state, then jobs.log
```

```powershell
.\app\vigil.ps1 -Root C:\ProgramData\Vigil service install --system              # NSSM service (elevated prompt)
.\app\vigil.ps1 -Root C:\ProgramData\Vigil service install --system --host pwsh  # the same, on PowerShell 7
```

| | User mode (no admin) | System mode (admin) |
| --- | --- | --- |
| Linux | `systemd --user` unit; runs while you are logged in, or always with `loginctl enable-linger` | `/etc/systemd/system/vigil.service`, running as a `vigil` account (created when missing; `--account` picks another) |
| macOS | LaunchAgent; runs while you are logged in | LaunchDaemon `/Library/LaunchDaemons/vigil.plist`, running as root (`--account` picks another) |
| Windows | Run entry starting the supervisor hidden at logon; **no restart if it stops**: for trying Vigil out | NSSM service `Vigil`, running as LocalSystem, restarted on failure; the root is made accessible to SYSTEM and Administrators only |

The default is system mode when run as root or from an elevated prompt, user mode otherwise. On Windows the host is your choice, never guessed: Windows PowerShell 5.1 (`--host powershell`, the default, built into every supported Windows) or PowerShell 7 (`--host pwsh`). The supervisor starts its jobs' workers with the same host. On Linux and macOS the root may hold only letters, digits and `. _ - + @ /`, so the unit file and plist need no quoting.

To give the service environment variables, use `systemctl edit vigil` (Linux), the plist's `EnvironmentVariables` (macOS) or the machine environment (Windows). Secrets in Vigil's own store are set as the account the service runs as: `sudo -u vigil app/vigil secret set NAME` on Linux (root can read them too, for `--update-by`, but `sudo vigil secret set` is refused and says so), `sudo` on macOS, where the service runs as root. On Windows, set them from an elevated prompt: a system install's secrets are encrypted for the machine (DPAPI), in a folder only SYSTEM and Administrators can open, so the LocalSystem service reads them. Windows refuses DPAPI to a logon without a password, such as SSH with a key: set and check secrets from the console or remote desktop.

Annotated example configurations covering every feature are in [`tests/mocks/`](tests/mocks/): `simple/` (everything local), `mixed/` (some scripts fetched) and `advanced/` (configuration fetched from a source).

---

## How it works

### The big picture

Vigil is a handful of cooperating processes that talk **only through files**. There are no sockets, pipes or shared memory between them, which is what lets each one crash, restart or be upgraded without taking the others down.

```text
                         +---------------------------------------------------------+
                         |                          host                           |
                         |                                                         |
  config/vigil.config -->|  SUPERVISOR  (long-running; the OS service runs it)     |
                         |   every tick:                                           |
                         | [P] reload config if changed                            |
                         | [P] account for every job's last run   <-- reads ---+   |
                         | [P] decide each job's schedule                      |   |
                         | [P] start every due run                             |   |
                         | [P] write launch record, start worker (detached)    |   |
                         |     stop runs past max_runtime (if proven theirs)   |   |
                         |     write jobs.log and its own metrics              |   |
                         |        |                                            |   |
                         |        | spawns, detached                           |   |
                         |        v                                            |   |
  vigil run (by hand) -->|  WORKER  (one process per run)                      |   |
                         | [P] claims the launch, holds the run token ---------+   |
                         |     runs the job through its runner                 |   |
                         |     captures stdout/stderr to the job log           |   |
                         |     parses metrics, classifies the outcome          |   |
                         |     writes events --> spool/incoming/               |   |
                         |     writes final state --> state/jobs/<job>.state --+   |
                         |                                                         |
                         |  SENDER  (vigil_sender, a worker like any other)        |
                         | [P] keeps the spool within max_mb and max_age           |
                         |     fans spool files out to one queue per backend       |
                         |     delivers each queue, backing off a failing backend --+--> backends
                         +---------------------------------------------------------+

  [P] a core decision: modelled and proven in Lean (see Testing, "Proofs")
  vigil run starts a run by hand: it writes its own launch record, and gives
  way to a run the supervisor is starting at that moment, as the supervisor
  gives way to it (SPECIFICATION.md 8)
```

| Component | Lives | Owns |
| --- | --- | --- |
| Supervisor | As long as the service | `state/supervisor.lock`, schedule cursors, recovery records, `jobs.log` |
| Worker | One run | That run's token and the job's state file while the run is alive |
| Sender | One delivery pass | `spool/fanout/`, `spool/backends/`, backend backoff state |

The supervisor never runs a job itself, and a worker never talks to a backend. A slow backend can therefore never delay a job, and a slow job can never delay the scheduler.

### One tick of the supervisor

The supervisor wakes once per `[scheduler] tick` (default `60s`) and does the same thing every time:

```text
 tick ---+
         v
 +----------------------------+   unchanged: keep the active configuration
 | config/vigil.config changed?|-- invalid:  reject it, keep the last valid one (state/config.valid)
 +----------------------------+   valid:     activate it
         |
         v
 for each job ------------------------------------------------------------------+
 |                                                                             |
 |  1. ACCOUNT    gather evidence about its latest run, conclude what it is    |
 |                (alive / launching / finished / crashed / abandon /          |
 |                 uncertain / idle)                                           |
 |                record finished or crashed runs; abandon stale launches;     |
 |                stop a run past max_runtime if it is proven to be the run's  |
 |                                                                             |
 |  2. SCHEDULE   decide: disabled / new / wait / missed / run / queue / skip  |
 |                move and save the job's cursor                               |
 +------------------------------------------------------------------------------+
         |
         v
 3. START      start every due run, oldest first: there is no ceiling, the
               configuration is the limit
         |
         v
 4. SENDER     start one if the spool holds anything and none is running
         |
         v
 5. REPORT     write logs/supervisor/jobs.log and spool/incoming/<epoch>-vigil_supervisor.events
         |
         v
       sleep until the next tick
```

One bad tick never stops the supervisor: it carries on at the next tick (on Windows the error is also logged).

### The life of a run

Evidence of a run must exist **before** its process does. Otherwise a supervisor that crashed halfway through starting a worker could not tell "never started" from "started and running", and might start it again.

```text
 SUPERVISOR                         FILESYSTEM (state/locks/)                 WORKER                      JOB
 ----------                         -------------------------                 ------                      ---
 generate run id
 write launch record  ------------> disk.<run>.launch
 start worker (detached,
   --run-id <run>)  ----------------------------------------------------------> starts
                                                                              open launch record
                                    disk.<run>.launch                         rename it (POSIX) or
                                          |  CLAIM: exactly one winner        hand over hand (Windows)
                                          v
                                    disk.<run>.token  <======== held open for the worker's whole life
                                                                              write state: running,
                                                                              deadline, identities
                                                                              start the job ----------->  runs
                                                                              (own process group on        (inherits
                                                                               Linux/macOS)                 VIGIL_RUN_ID, and
                                                                                                            on Linux/macOS
                                                                                                            the token)
                                                                              capture stdout/stderr  <---  prints, exits
                                                                              parse metrics, classify
                                                                              write events -> spool/incoming/
                                                                              write final state
                                    disk.<run>.token  deleted                 close and delete token, exit
```

The claim is a race with exactly one winner. If the supervisor decides a launch has been sitting unclaimed too long (past the 30-second grace), it abandons it with the same filesystem operation the worker uses to claim it, so one side always wins and the other knows it lost:

```text
                      disk.<run>.launch
                       /             \
   worker claims:     /               \     supervisor abandons:
   rename -> .token  /                 \    rename -> .abandoned  (Windows: delete)
   (Windows: open   /                   \
    exclusively)   v                     v
          winner runs the job      winner records "abandoned launch";
          loser exits, no run      loser treats the run as alive
```

Note the ordering at the end: events reach the spool **before** the final state is written. If the worker dies between the two, the spool file still proves how the run ended.

### Evidence: how Vigil knows a run is alive

State files can be stale, truncated or deleted, and PIDs get reused. So Vigil never trusts any single fact. Every run leaves several independent pieces of evidence:

```text
                                +--------------------------------------+
   launch record  ------------->|                                      |
   (a run was launched)         |                                      |
                                |                                      |
   run token  ----------------->|                                      |
   (held open = worker alive;   |                                      |
    the OS releases it however  |                                      |
    the worker dies)            |      RECOVERY CONCLUSION             |
                                |      (a pure function, tested        |
   run id on a command line --->|       from a shared table)           |---> alive
   (this process is the run's   |                                      |---> launching
    worker; a reused PID can    |                                      |---> finished
    never match)                |                                      |---> crashed
                                |                                      |---> abandon
   boot id  ------------------->|                                      |---> uncertain
   (an earlier boot means every |                                      |---> idle
    process of the run is gone) |                                      |
                                |                                      |
   state file  ---------------->|                                      |
   (what the worker recorded)   |                                      |
                                |                                      |
   spool file  ---------------->|                                      |
   (how the run ended, even if  |                                      |
    its final state was lost)   +--------------------------------------+
```

How each piece is read:

| Evidence | Linux | macOS | Windows |
| --- | --- | --- | --- |
| Token held | `/proc/<pid>/fd` links | `lsof -t <token>` | an exclusive open fails |
| Run id on a command line | `/proc/<pid>/cmdline` | `ps -o args=` | `Win32_Process.CommandLine`, or the kernel where WMI refuses |
| Boot id | `/proc/sys/kernel/random/boot_id` | `sysctl kern.boottime` | the kernel's last boot time |

WMI refuses a network logon that is not an administrator's, such as an SSH session or a scheduled task without a stored password. There Vigil asks the kernel directly for the same facts: a process's name, start time, parent and command line. `vigil start` in user mode launches the supervisor detached through WMI, and where WMI refuses, from the kernel too.

### Recovery: what the supervisor concludes

Each tick, for each job, the supervisor turns the evidence into exactly one conclusion. A launch record is always checked first, and nothing is concluded "over" while any evidence says the run may still be alive:

```text
 launch record present?
 |-- held by a worker ...................................... ALIVE (being claimed)
 |-- from an earlier boot .................................. ABANDON
 |-- younger than the 30 s grace ........................... LAUNCHING (hold, start nothing)
 '-- older than the grace
       |-- a process carries the run id .................... LAUNCHING (slow worker)
       |-- no such process ................................. ABANDON
       '-- the probe failed ................................ UNCERTAIN

 no launch record:
 |-- no token, and state final or missing .................. IDLE (nothing to account for)
 |-- run from an earlier boot
 |     |-- outcome in state or spool ....................... FINISHED
 |     '-- no outcome ...................................... CRASHED
 |-- token held, or a process carries the run id ........... ALIVE
 |-- the probe failed ...................................... UNCERTAIN
 |-- outcome in state or spool ............................. FINISHED (reconciled)
 '-- otherwise ............................................. CRASHED (worker vanished)
```

| Conclusion | What the supervisor does |
| --- | --- |
| alive / launching | Treats the job as running; never starts another run of it |
| finished | Records the outcome (from the spool file if the state was lost); cleans up |
| crashed | Records `crashed`, posts `<metric>.crashes`; the job runs again at its next slot |
| abandon | Abandons the launch; the job never ran; posts `<metric>.abandoned_launches` |
| uncertain | Holds the job, reports it every tick, kills nothing (see [Uncertain runs](#uncertain-runs)) |
| idle | Schedules normally |

The supervisor writes a job's state file only once it has proven the worker can no longer write it. While a run may be alive, the worker is the only writer.

### Stopping a run that overruns

`max_runtime` is optional. When set, the worker records a deadline, and the supervisor checks it every tick. Vigil terminates a process only after proving it belongs to the run:

```text
 run past its deadline
        |
        v
 prove the job process is the run's
 |-- Linux/macOS: the job process holds the run token (it inherited it)
 '-- Windows:     PID, process name and start time match the state file,
                  and its parent is the worker (while the worker lives)
        |
   proven? ---- no ---> UNCERTAIN: hold the job, report it, kill nothing
        |
       yes
        v
 write state/locks/<job>.<run>.timeout     <- tells the worker why its job ended
        |
        |-- Linux/macOS: TERM to the job's process group,
        |                KILL on a later tick once `grace` has passed
        '-- Windows:     taskkill /T /F (no TERM exists for console programs)
        |
        v
 the worker sees its job exit, finds the marker,
 records `timed_out` and posts <metric>.timeouts (not a failure)
```

The worker itself is never killed: it stays alive to record the outcome. If the worker has gone too, the supervisor records `timed_out` itself.

### Uncertain runs

Sometimes the evidence cannot settle the question: a probe fails, or a run overruns but its process cannot be proven to be its own. Vigil then treats the run as **uncertain**. It writes a recovery record (`state/recovery/<job>.recovery`) that survives restarts, lists the job under `UNCERTAIN` in `jobs.log` with the reason, posts `<metric>.uncertain` every tick, and **never kills anything**.

What happens next is the job's `on_uncertain` policy:

```text
                       evidence becomes conclusive
   +-----------+  -------------------------------------->  +-----------------------+
   | UNCERTAIN |                                           | concluded: finished / |
   +-----------+  <--- still unclear: reported every tick  | crashed / alive       |
        |                                                  +-----------------------+
        |                                                     |          |
        |  wait     (default) job held ---------------------->|          |  wait, replace:
        |  replace  new runs start anyway, each posting       |          |  record deleted,
        |           <metric>.possible_duplicates ------------>|          |  job released
        |  manual   job held -------------------------------->|          |
        |                                                     |          |  manual:
        |                                                     v          |  still held
        |                                         +------------------------+
        +---- vigil resolve <job> --------------->| run concluded, record  |
              (operator confirms it is over;      | deleted, job released  |
               nothing is killed)                 +------------------------+
```

- **`wait`** suits most jobs.
- **`replace`** suits cheap, idempotent checks such as pings, disk usage or HTTP probes. The job keeps its schedule beside the uncertain run, which stays listed until its process has gone or you resolve it. Never more than one run is started beside it: if that one becomes uncertain too, the job is held.
- **`manual`** suits jobs whose half-finished effects someone should inspect first: dumps, loads, transfers.

### Scheduling: slots and cursors

Every scheduled time is a **slot**. `run_every` slots are aligned to UTC (`5m` means :00, :05, :10, ...), each job shifted by a fixed number of seconds worked out from its id, under 5 minutes, so jobs that share an interval don't all start at the same second; `run_at` and `cron` slots are local wall-clock times, exactly as written. Each job has a **cursor**, the last slot it dealt with, saved in `state/schedule/<job>.cursor`.

```text
 run_every = 5m                       now
                                       |
   ---|-------|-------|-------|-------|-|-----|-------> time
     :00     :05     :10     :15     :20  ^  :25
                      ^               ^   |
                    cursor        due slot  next slot
                 (last dealt with) (after the cursor, at or before now)
```

Each tick a job reaches exactly one decision:

| Decision | When | Cursor afterwards |
| --- | --- | --- |
| `disabled` | `enabled = false` | deleted |
| `new` | no cursor yet: a new job never runs immediately | now |
| `wait` | no slot is due | unchanged |
| `missed` | the due slot is too old (Vigil was down past `late_start_window`) | the slot |
| `run` | on time, and no run of the job is active | the slot |
| `queue` | on time, a run is active, `overlap = queue_one`, none queued yet | the slot |
| `skip` | on time and a run is active | the slot |

When several slots are due, only the latest counts: a restart never triggers a backlog of old runs. `vigil status` shows each job's next run from `jobs.log` (under `WAITING`, `<job>: next <time>`), shift included, and `vigil precheck` warns when the jobs need more than half the machine's CPU, at what their runs took in the last hour. The decision is a pure function of its inputs, so it is tested as a table without waiting for real time to pass.

### The spool and the sender

Workers never talk to backends. They drop a file of events into `spool/incoming/` and exit. The sender (`vigil_sender`, started by the supervisor once something in the spool has waited 30 seconds or three ticks, whichever is less, so each run takes a batch; with no backend configured there's nothing to send, so no sender runs at all) moves each file through a **write-ahead fan-out**, so an interruption at any point can duplicate an event but never lose one:

```text
 spool/incoming/<epoch>-<job>-<run>.events            (written atomically by a worker)
        |
        |  1. CLAIM    rename into fanout/
        v
 spool/fanout/<f>
        |  2. TARGETS  write <f>.targets: the job's backends, fixed now, so a
        |              config reload in between cannot change where events go
        |  3. PLACE    for each target: copy to a temp name in its queue,
        |              rename into place, then create <f>.<backend>.done
        |  4. RETIRE   all targets done: delete <f>, its targets and markers
        v
 spool/backends/file/<f>      spool/backends/datadog/<f>      ...  (one queue per backend)
        |                             |
        v                             v
 DELIVER each queue on its own: up to 500 files as one request;
   success  -> delete the files
   failure  -> keep them, back off that backend only (5 s doubling to 5 min)
```

On every start the sender first resumes any unfinished fan-out, skipping targets already marked done. A dead backend delays only its own queue. The spool is capped by `[spool] max_mb`; when full, the oldest (or newest) queued files are dropped and counted in `vigil.spool.dropped`, never silently. Queued files older than `[spool] max_age` (default `6h`, `0s` for no limit) are dropped and counted too, with `reason=too_old`: most backends refuse samples that old, and after a long outage the sender would otherwise spend hours on them before current metrics.

The **`file` backend** merges each batch into one Prometheus text file: gauges keep their latest value and counts become running `_total` counters. The file always holds the current state, so it stays small however long Vigil runs.

The **`datadog` backend** sends each batch to Datadog's Series API v2 with the API key in a header; set `endpoint` for another Datadog site. The **`otel` backend** sends OTLP/HTTP with JSON encoding to an OpenTelemetry Collector (by default one on the same host, `http://localhost:4318/v1/metrics`), with an optional bearer token:

```ini
[backend.datadog]
endpoint = https://api.datadoghq.eu
api_key  = env:DATADOG_API_KEY

[backend.otel]
endpoint = https://collector.example.com:4318/v1/metrics
api_key  = secret:OTEL_TOKEN

[backend.splunk]
endpoint = https://splunk.example.com:8088
token    = secret:SPLUNK_HEC_TOKEN
```

For `splunk`, the token's default index must be a metrics index.

All are `https` only, except to a collector on the same host. Batches the backend rejects as malformed, and points too old for Datadog, are dropped and counted in `vigil.spool.dropped` (`reason=rejected`, `too_old`), never retried forever.

Delivery is at least once as far as the backend's answer goes. What a backend does after it has answered is its own affair, and one case matters after an outage: **Prometheus refuses samples more than about an hour older than the newest it holds**, unless `out_of_order_time_window` is set. When other hosts keep it current, the oldest part of a backlog is refused, and behind an OpenTelemetry Collector that has already answered 2xx, Vigil cannot know. To keep a backlog from outages of a few hours, set the window at least that long:

```yaml
# prometheus.yml
storage:
  tsdb:
    out_of_order_time_window: 6h
```

Today `file`, `datadog`, `otel`, `splunk`, `webhook` and `feed` deliver. Events for an enabled backend of any other type are not queued: they are counted in `vigil.spool.dropped` with `reason=not_implemented`, so the spool never fills with events that cannot yet be sent.

### Being told when a job fails

Vigil doesn't need a monitoring backend: with none configured it runs your scripts and sends nothing at all. If you'd still like to be told when one starts failing, add a **`webhook`** backend. It isn't a metrics backend. It posts once when a job's run ends differently from its last one: when a job that succeeded fails, and when it succeeds again. A job failing every minute tells you once, not every minute.

```ini
[backend.alerts]
type     = webhook
endpoint = env:ALERTS_WEBHOOK_URL
```

The body is JSON. `text` and `content` hold one sentence for a person, the fields Slack and Mattermost (`text`) and Discord (`content`) read, and `vigil` holds the details for anything else:

```json
{"text":"vigil: backup_check on fedora is now failed (exit code 2), was succeeded",
 "content":"vigil: backup_check on fedora is now failed (exit code 2), was succeeded",
 "vigil":{"instance":"fedora","host":"fedora","job":"backup_check","outcome":"failed",
          "previous":"succeeded","exit_code":"2","run_id":"20261201T120000Z-1234-5",
          "time":"2026-12-01T12:00:03Z"}}
```

The outcomes are a run's own: `succeeded`, `warning`, `failed`, `timed_out` and `crashed`. An `unknown` run counts as `failed`. A job's first run is posted only if it didn't succeed, so adding a webhook doesn't announce every healthy job. A chat tool's webhook URL holds its secret, so `endpoint` can be an `env:`, `secret:` or `store:` reference, and it is never shown. `header_name` and `header_value` add a header for a receiver that wants a token. A job's `backends` key chooses which jobs a webhook hears about. A webhook that's down is retried like any backend, and the change is posted once it's back. If it stays down for longer than `[spool] max_age` (`6h` by default), the changes it missed are dropped, counted with `reason=too_old`, and never posted. The next run that differs from what was last posted is still posted, so you learn the current state, late, without the changes in between. Set `max_age` longer, or `0s`, to keep them through a longer outage.

**Which receivers work.** What we have tested, and what we haven't yet:

| Receiver | Status |
| --- | --- |
| Any HTTP endpoint that accepts a JSON POST (your own service, an automation tool) | ✅ **Tested and supported.** On Linux, macOS and Windows (PowerShell 5.1 and 7), against a local listener: the body, the header, posting on a change only, retrying while it's down and posting once when it's back, and refusing a bad `endpoint`. Also tested beside a Datadog backend and a second webhook, with the first webhook and Datadog each taken down in turn ([report](tests/integration/backends/reports/runs/2026-12-02/webhook-beside-datadog/REPORT.md)). |
| Slack, Mattermost, Discord | 🟡 **Expected to work, not yet tested against the real services.** The body carries the field each one reads (`text`, or `content` for Discord). |
| Google Chat | ❌ **Not supported yet.** Not tested, and Google's APIs usually refuse a body with fields they don't know (`content`, `vigil`). A refused post (HTTP 400) is dropped and counted with `reason=rejected`, so nothing would arrive. |
| Microsoft Teams | ❌ **Not supported yet.** Teams' old Office 365 connectors are being retired, and its Workflows expect an Adaptive Card, which this body isn't. A Teams workflow with its own HTTP trigger can read `text` from the body, but we haven't tested that. And at work, check with your IT admin first: many organisations block workflows that accept requests from anyone. On the work account we tried, Teams' own "Send webhook alerts to a chat" was created but never ran: *"Suspended: Workflow cannot run because it's blocked by your organisation's data policy."* |

If you try one we haven't, we'd like to hear how it went.

**Or a feed you subscribe to.** Where nothing may post out, or webhooks are blocked, a **`feed`** backend writes the same changes to a file instead: an Atom feed that a feed reader subscribes to. Vigil sends nothing anywhere and runs no web server; you choose how the file is published (a web server, a file share, or a reader on the same machine).

```ini
[backend.changes]
; an Atom feed: RSS readers open it too
type = feed
```

It's written to `feed/changes.atom` (`feed/<backend name>.atom`; set `path` to change it), keeps the newest 50 entries (`entries`, from 1 to 1000), and follows the webhook's rules: an entry when a job's run ends differently from its last one, a healthy job's first run says nothing, and the same job's `backends` key chooses which jobs it hears about. Each entry's title is the same sentence, `backup_check on fedora is now failed (exit code 2), was succeeded`, with the outcome as its category and the details below it, a line each. Atom is the one format written: RSS readers open it too. Tested on Linux, macOS and Windows that the file is well-formed Atom with everything the standard requires, and that an entry is never written twice; and in a real reader, Thunderbird, which listed the entries newest first with the sentence as each one's subject and the details a line each, and picked up a new one when it fetched again. Other readers aren't tested yet.

---

## Packs

A pack is a signed set of scripts and jobs for one thing to watch: a database, a web server, the host itself. Packs work like an apt repository: search for one, install it, then turn on its jobs. A machine holds only the packs you install, and only its own platform's scripts.

Vigil comes with one, the base pack, and `vigil init` turns it on: CPU, memory, disk and disk I/O, network, load, services, the busiest programs, and the host itself (uptime, OS, CPU model). [packs/README.md](packs/README.md) lists every pack and metric. To run only your own scripts, use `vigil init empty`: no jobs, no backend, and `scripts/` ready for your own.

```sh
vigil pack search postgres     # the packs whose name or description has these words
vigil pack info postgres       # what it needs (programs, secrets, setup), and its versions
vigil pack install postgres    # puts it here; nothing runs yet
vigil pack enable postgres     # turns its jobs on, and says what they need
vigil pack list                # the packs here, and whether their jobs are on
vigil pack update              # the packs here, to their newest versions
vigil pack update postgres     # that pack only
vigil pack verify              # the packs here, file by file, against their release
vigil pack disable postgres    # takes its jobs out of the configuration
vigil pack remove postgres     # deletes its scripts, once its jobs are off
vigil pack remove --disable postgres  # turns its jobs off, then deletes its scripts
```

Vigil only runs what your configuration names, so installing or updating a pack changes scripts and never your configuration. A job that's on runs the new script at its next run, and the update lists what changed. A new script stays off until you enable it, and a script the pack dropped stays while a job uses it. Packs are released on their own, so a new pack doesn't wait for a Vigil release, and `vigil self update` leaves them alone.

Every pack is checked before it's installed: the index of packs is signed with the release key your Vigil already has, and each pack must match its SHA-256 in that index. `vigil pack install <name>@<version>` installs a particular version, an older one too; `vigil pack update` never goes back on its own.

And after it's installed: `vigil pack verify` fetches the release each pack here came from, checks it the same way, and compares every file, so a script changed, added or deleted since shows up. `vigil pack install <name>` of the version you have puts back what differs. `vigil doctor` says whether anyone but their owners can write to the folders Vigil runs from, since whoever can is one edit away from changing what Vigil runs.

**A machine that can't reach GitHub.** Download the packs on one that can, for the other's platform, and carry the folder over:

```sh
vigil pack download postgres mysql --os windows --to ./packs-offline
vigil pack install postgres --from D:\packs-offline     # on the machine offline
```

The folder holds the signed index too, so the offline machine checks the packs exactly as it would online. For a fleet that is always offline, keep a copy of the releases instead ([below](#a-fleet-that-doesnt-reach-github)).

**A fleet whose configuration comes from Git (or another source).** Vigil never edits a configuration it fetches, so `vigil pack enable` refuses there and says what to do instead. Install the pack on each host as you install anything else, then turn it on in the configuration the hosts fetch:

```sh
vigil pack install nginx                          # on each host (Ansible, Puppet, Chef...): off until configured
vigil pack config nginx --os linux > nginx.jobs   # anywhere: the jobs enable would write, ready to paste
```

Paste the block into the configuration, set what differs per host in the per-host files, and commit: each host picks it up at its next `check_every`. A host that doesn't have the pack yet fails just those jobs, and `vigil precheck` says why: `(pack nginx is not installed here: vigil pack install nginx)`. Secrets are yours to place, as for any job: Vigil only needs them to be there and right when the job runs, set with `vigil secret set --stdin` as the service account, in the environment, or in a secret store.

## Writing jobs

A job is any script or program. Vigil captures everything it prints.

### Where your scripts go

Anywhere you like. A job's `file` is any path: absolute, or relative to Vigil's root. Vigil only needs the file to be there when the job runs, and readable (and runnable, for a program) by the account Vigil runs as.

```ini
[job.backup_check]
file      = /srv/ops/checks/backup_check.sh
run_every = 1h
```

The root has a folder for them, though: `scripts/`, beside `config/`. `vigil init` creates it, so every install has it, empty. It's the natural place for scripts that belong to this Vigil: a relative path into it works the same on every machine, upgrades never touch it, and `vigil uninstall --keep-config` keeps it. `vigil about` prints the root as `Installed`.

A relative path always starts from the root, never from `scripts/`, so write the folder out: `file = scripts/backup_check.sh`. A bare `backup_check.sh` means a file in the root itself, which is rarely what you want; `vigil precheck` shows the full path it looked for.

| Platform | User mode | System mode |
| --- | --- | --- |
| Linux, macOS | `~/.local/share/vigil` | `/opt/vigil` |
| Windows | `%LOCALAPPDATA%\Vigil` | `C:\ProgramData\Vigil` |

So, using `scripts/`, on Linux in user mode:

1. Copy the script in: `cp backup_check.sh ~/.local/share/vigil/scripts/`
2. Add a job that names it, relative to the root, with `vigil config` (which opens `config/vigil.config` in your editor and saves it only when it is valid):

   ```ini
   [job.backup_check]
   file      = scripts/backup_check.sh
   run_every = 1h
   ```
3. Check it with `vigil precheck`, and try it once with `vigil run backup_check`.

In system mode, run `vigil precheck` as the account the service runs as, since that account has to read the script: `sudo -u vigil vigil precheck` on Linux, `sudo vigil precheck` on macOS, an elevated prompt on Windows. A script in your home folder can work for you and still fail for the service.

The supervisor picks the job up at its next tick, with no restart. Copy the script before you save the configuration: a job whose file is missing fails each run until it is there, and `vigil precheck` says which file it is looking for.

`.sh` files run with bash, and `.ps1` with PowerShell, through the `[runners]` that `vigil init` writes. A program that runs on its own (a compiled binary, or a script with `#!` and the executable bit) needs no runner. A script can also come from a git repository or a web server instead: see [Sources](#sources).

### What a script prints

Lines in this form become metrics:

```text
metric <name> <value> [key=value ...]
```

```sh
echo "metric rows_exported 1200 table=orders"
echo "metric lag_seconds 0.25"
```

These are posted as `<metric_name>.<name>`, with the job's tags plus the line's own. Everything else is simply logged. Numbers are handled as exact decimals on every platform, never floating point.

**Nagios plugins work unchanged.** With `exit_codes = nagios`, exit codes 0, 1, 2 and 3 map to succeeded, warning, failed and unknown, and the performance data after `|` is parsed, with units normalised (`11700MB` becomes `12268339200` bytes, `250ms` becomes `0.25` seconds):

```text
DISK OK - free space: / 7800 MB (40%) | /=11700MB;15600;17550;0;19500
```

Every run also posts its own metrics, whatever the job prints:

| Metric | Type | When |
| --- | --- | --- |
| `<m>.duration_seconds` | gauge | every completed run |
| `<m>.runs` | count | every run, crashed ones too |
| `<m>.succeeded` / `.warnings` / `.failures` | count | by outcome (`.failures` tagged `exit_code`) |
| `<m>.timeouts` | count | stopped for `max_runtime` |
| `<m>.crashes` | count | the worker vanished without an outcome |
| `<m>.skipped` / `.missed` | count | overlap skip, or missed while Vigil was down |
| `<m>.running` | gauge | elapsed seconds, every tick while running |
| `<m>.uncertain` | gauge | `1` every tick while a run is uncertain, or the job held |
| `<m>.file_missing` / `.invalid_config` | gauge | `1` every tick while the job's file is missing, or its section invalid |

Each of the last four goes to `0` once its condition ends, so the `file` backend never keeps a stale `1`.

Every metric carries `host`, `os` and `instance` tags plus your `[tags]`. A job's metrics also carry `job` and the job's own `tag` lines.

---

## Configuration

One instance has one configuration file, `config/vigil.config`, in a plain `key = value` format with `[sections]`. The same parser runs on every platform.

```ini
# instance names the deployment and becomes the "instance" tag.
[vigil]
instance = db01

# late_start_window: how late a missed run may still start.
[scheduler]
tick              = 60s
late_start_window = 15m

# Added to every metric.
[tags]
env = production

[backend.file]
path = metrics/vigil.prom

# {file} is replaced by the job's file.
[runner.psql]
command = /usr/bin/psql
arg     = -X
arg     = -f
arg     = {file}

# .sql files run through psql unless a job says otherwise.
[runners]
.sql = psql

# grace: time between TERM and KILL when max_runtime stops a run.
[defaults]
grace   = 30s
overlap = skip

# require_env: must be set in the service environment, or the run fails.
[job.backup]
metric_name  = db.backup
file         = sql/backup.sql
run_at       = 01:00, 13:00
run_on_days  = mon, tue, wed, thu, fri
max_runtime  = 2h
on_uncertain = manual
tag          = team=dba
env          = PGHOST=localhost
require_env  = PGPASSWORD
```

Comments are whole lines starting with `#` or `;`. There are no inline comments: a `#` or `;` inside a value is part of the value.

**Schedules.** Each job has one. Usually it's `run_every`, an interval, or `run_at`, times of day, and either can be narrowed to weekdays with `run_on_days`. For what those can't say, such as a day of the month or office hours, `cron` takes a standard five-field cron expression in local time, so a line from an existing crontab works as it is:

```ini
[job.invoice_archive]
file = scripts/archive-invoices.sh
# 02:00 on the 1st of every month.
cron = 0 2 1 * *
```

The plain keys stay the simpler choice whenever they fit. [SPECIFICATION.md §7.10](SPECIFICATION.md#710-cron) has what cron accepts, and what it rejects.

| Section | Purpose |
| --- | --- |
| `[vigil]` | Instance name, state directory, and optionally where to fetch the configuration from |
| `[scheduler]` | Tick and late-start window |
| `[log]`, `[spool]` | Log and spool locations, retention and size caps |
| `[tags]` | Tags added to every metric |
| `[backend.<name>]` | A metrics destination |
| `[runner.<name>]`, `[runners]` | Reusable command prefixes, and file extension to runner mapping |
| `[source.<name>]` | A place scripts (or the whole configuration) are fetched from |
| `[defaults]` | Defaults for any overridable job key |
| `[job.<id>]` | One scheduled job |
| `[log_forward]`, `[log_destination.<name>]` | Optional forwarding of Vigil's own logs |
| `[secret_store.<name>]` | An external secret store, for `store:` references |

### Forwarding Vigil's logs

Vigil can send its own logs to your logging pipeline over OTLP, or straight to Splunk (`type = splunk`, `token`) or Datadog (`type = datadog`, `api_key`). It is off until you ask for it:

```ini
[log_forward]
destination = ops_logs
include     = supervisor, run

[log_destination.ops_logs]
type         = otel
endpoint     = https://collector.example.com:4318/v1/logs
header_name  = Authorization
header_value = env:OTEL_LOGS_AUTH
```

`supervisor` and `run` are Vigil's own lines. A job's output is where secrets tend to leak, so it goes only if `include` also names `stdout` or `stderr`, and a job can keep it local with `forward_output = false`. A worker of Vigil's own, `vigil_logs`, reads the log files and moves a checkpoint only past what the destination accepted, so delivery is at least once. A destination that is down never affects jobs, scheduling or metrics; anything lost for good is reported in `vigil.logs.gaps`.

Over OTLP, each instance's records carry `service.instance.id` (`<host>/<instance>`), so Loki keeps each instance in a stream of its own rather than a whole fleet in one.

One case matters after an outage. **Loki refuses a line more than `max_chunk_age / 2` (an hour, by default) behind its stream's newest line.** Behind an OpenTelemetry Collector that has already answered 2xx, Vigil cannot know.

The forwarder sends each log file to its end before the next. So after an outage, the first file brings the stream up to date, and the others' lines from more than an hour back are refused. To keep the logs of outages longer than an hour, raise the window in Loki's configuration to twice the outages it should survive:

```yaml
ingester:
  max_chunk_age: 6h   # keeps lines up to 3 hours behind
```

### Sources

A job's script can come from a source instead of `scripts/`, and the whole configuration can too:

```ini
[source.ops]
type = git
url  = https://git.example.com/ops/monitoring.git
ref  = v2.3.1

[source.files]
type         = https
url          = https://files.example.com/vigil/
header_name  = Authorization
header_value = env:VIGIL_FILES_AUTH

[job.disk_usage]
source    = ops
file      = checks/disk_usage.sh
run_every = 5m

[job.cert_expiry]
source    = files
file      = cert_expiry.sh
sha256    = 9f2c4e...(64 hex digits)
run_at    = 06:00
```

A worker of Vigil's own, `vigil_fetch`, fetches what the configuration needs into `cache/`, checks each `sha256`, and only then activates it. Jobs always run a cached copy, never a file on a share or a server. If anything fails (a source down, a digest that does not match, a broken configuration), nothing changes: the last valid configuration keeps running, and `jobs.log` says why. With `config_source` and `config_file` in `[vigil]`, the local file only points at the real configuration, and every host following that source picks up a change at its next `check_every`. `jobs.log` shows the active revision; hosts with the same revision run the same configuration and the same scripts.

A git source's `ref` is a commit, a tag or a branch:

| `ref` | What runs |
| --- | --- |
| A commit, such as `3f9c2a1e7b04` (7 to 64 hex digits) | That commit, always. The only pin nobody can move. |
| A tag, such as `v2.3.1` | The commit the tag named when Vigil first fetched it. If someone moves the tag, Vigil keeps that commit and logs `W_TAG_MOVED` until you change `ref`. |
| A branch, such as `main` | Whatever the branch holds at each `check_every`. It's logged as unpinned (`W_SCRIPT_UNPINNED`). Add `sha256` to a job to pin its script. |

Vigil fetches only branches and tags, so a commit has to be on one of them.

A `git` source uses the `git` client as it is set up for the account Vigil runs as: its credential helper or SSH key for a private repository (Vigil never puts a token in a URL or on a command line), and its certificate settings for a server behind a private certificate authority. Until they are right, every fetch fails, `vigil_fetch`'s log gives git's reason, and the last valid configuration keeps running.

On Linux and macOS, git trusts the system's certificates, so add the CA there, or point git at it for that server alone, as the account Vigil runs as (`vigil` on Linux; root on macOS, so plain `sudo`):

```bash
sudo -u vigil git config --global http.https://git.example.com/.sslCAInfo /opt/vigil/config/git-ca.pem
```

On Windows, the service runs as LocalSystem, so set git up from an elevated prompt with `--system`, which every account reads. Adding the CA to the Windows certificate store is not enough:

- **Git for Windows** checks certificates against its own bundle, not the Windows store. Point it at the CA (a PEM file) for that server:

  ```powershell
  git config --system http.https://git.example.com/.sslCAInfo C:/ProgramData/Vigil/config/git-ca.pem
  ```

- **MinGit** uses the Windows store (`schannel`), which insists on checking each certificate for revocation, and a private CA often can't answer. Switch it to OpenSSL as well, then set `sslCAInfo` as above:

  ```powershell
  git config --system http.sslBackend openssl
  ```

Until then, the fetch fails with `unable to get local issuer certificate` (OpenSSL) or a revocation error (`schannel`).

### Secrets

Secrets are never written in the configuration file. Every credential is a **reference** that names where its value comes from:

```ini
# From the service's environment.
[backend.datadog]
api_key = env:DATADOG_API_KEY

# From Vigil's own secret store on the host.
[backend.splunk]
token = secret:SPLUNK_HEC_TOKEN

# From an external secret store.
[backend.datadog_eu]
type    = datadog
api_key = store:ops_kv/datadog-eu-key

[secret_store.ops_kv]
type  = azure_keyvault
vault = https://ops-kv.vault.azure.net/
auth  = managed_identity

# A secret put into one job's environment when it runs.
[job.backup]
file      = sql/backup.sql
run_every = 1h
secret    = PGPASSWORD=secret:PGPASSWORD
```

```text
                       where the value lives               a changed value is used
 env:NAME     -->  the service's environment          --> Windows: next run (read from the registry)
                                                           Linux/macOS: when Vigil is next started
 secret:NAME  -->  config/secrets/NAME, owner-only;   --> next run, every platform
                   DPAPI-encrypted on Windows;
                   set with `vigil secret set NAME`
 store:S/NAME -->  Azure Key Vault, HashiCorp Vault,  --> next run, every platform
                   AWS, GCP, or a helper command
```

- **The source is always explicit.** Vigil never searches several sources for a name, so anyone reading the configuration knows where each secret comes from.
- **Secrets are resolved when each run or delivery starts,** held in memory only, and never written to logs, state, the spool or a command line. That's why `secret:` and `store:` values can be rotated without restarting anything.
- **`env:` is the simplest.** On Linux and macOS, though, a running service can't see a changed environment variable (systemd and launchd read it once, at start), so use `secret:` or `store:` for anything you rotate.
- **A raw value is rejected at validation,** and the rejected value is never echoed.
- **A store's own credentials** must be `env:` or `secret:`, so one store never needs another to unlock it.

All three are resolved for jobs today. `store:` works with HashiCorp Vault (token or AppRole), Azure Key Vault (managed identity or service principal), AWS Secrets Manager (instance role or access keys), GCP Secret Manager (the instance's service account, or a service account key) and a `helper` command for anything else.

For Azure, AWS and GCP, the vendor's CLI (`az`, `aws`, `gcloud`) is preferred when it's installed, and Vigil's own HTTPS client is the fallback. The store's `client` key says which:

| `client` | Fetches with | Prerequisite on the server |
| --- | --- | --- |
| `auto` (default) | The vendor's CLI if it's on Vigil's `PATH` and can sign in that way, otherwise Vigil's own HTTPS | Nothing beyond `http`'s |
| `cli` | The vendor's CLI, always | **The vendor's CLI, installed and signed in as the service account** (for az: `az login --identity`) |
| `http` | Vigil's own HTTPS, always | Linux and macOS: `curl`, plus `openssl` for AWS and GCP. Windows: nothing |

The CLI is used only where it can sign in without keeping a credential on disk: Azure managed identity, AWS instance role or access keys (passed in its environment, never its arguments), GCP instance service account. `vigil precheck` shows which one each store uses and why. HashiCorp Vault always uses Vigil's own HTTPS.

Vigil's own HTTPS client needs no vendor CLI: it calls the APIs itself, with `curl` on Linux and macOS (tokens and keys reach curl and openssl through pipes, never a command line or a file) and .NET on Windows. For a Vault behind a private CA, point `ca_file` at the CA's certificate:

```ini
[secret_store.vault]
type      = hashicorp_vault
url       = https://vault.internal:8200
auth      = approle
role_id   = 0f6c2b7e-vigil
secret_id = secret:VAULT_SECRET_ID
ca_file   = config/vault-ca.pem

[job.backup]
file      = sql/backup.sql
run_every = 1h
secret    = PGPASSWORD=store:vault/db/backup
```

`vigil precheck` fetches every store secret a job uses, and shows only the references, so a wrong token or an unreachable vault shows up before the first run does.

On Windows, a user install's store is encrypted for the account that ran `vigil secret set`; a system install's, set from an elevated prompt, for the machine, which the service can read. Under WSL, install Vigil inside the Linux filesystem, not under `/mnt/c`, where every file looks readable by everyone and Vigil refuses to use secrets kept there.

**Changes apply without a restart.** The file is checked every tick. A valid change becomes active at once; an invalid one is rejected with every error listed, and the last valid configuration keeps running. A single invalid job is skipped and reported, while the others keep running.

The full reference is in [`SPECIFICATION.md`](SPECIFICATION.md) (§6), and [`tests/mocks/`](tests/mocks/) has annotated examples of every key.

---

## Commands

| Command | What it does |
| --- | --- |
| `vigil supervise [--once]` | The supervisor: what the service runs. `--once` runs a single tick. |
| `vigil run <job>` | Runs one job now, in the foreground, recorded exactly as a scheduled run would be. Exits 0 succeeded, 1 warning, 2 failed, 3 unknown, 4 not run. |
| `vigil resolve <job>` | Confirms that the uncertain run holding a job is over. Never kills anything. |
| `vigil precheck [<job>]` | Checks everything without starting or changing anything: every configuration problem with its line, then each job's file, runner, working folder, secrets and required variables, store credentials and writable folders. With a job, also its effective settings and where each came from. Exits 0 when nothing failed. |
| `vigil config` | Edits the configuration like `crontab -e`: a copy opens in `$VISUAL` or `$EDITOR` (`vi`, or Notepad on Windows), and is saved only when nothing in it is wrong. Otherwise it shows each problem with its line and offers to edit again. `sudo vigil config` for a system install. Exits 0 saved or unchanged, 1 not saved. |
| `vigil secret set <NAME>` / `list` / `delete <NAME>` | Manages Vigil's own secret store. `set` prompts without echoing, or reads `--stdin` for deployment tools; `list` never shows values. |
| `vigil service install [--user \| --system]` | Runs the pre-flight checks, then registers the supervisor with systemd, launchd or NSSM and starts it. `--account <name>` (Linux, macOS), `--host powershell \| pwsh` (Windows), `--no-start`. |
| `vigil service remove` | Unregisters it. Running jobs carry on. |
| `vigil start` / `stop` / `restart` | Service control. Stopping never stops running jobs. |
| `vigil status [--watch]` | The service's state, then `jobs.log`. `--watch` shows it again every 2 seconds until Ctrl+C: a live view, with each new `jobs.log` within 2 seconds of the tick that writes it. |
| `vigil init [empty] [--instance <name>] [--backend file,datadog,otel] [--no-pack]` | Writes a starting configuration: runners for the shells found here, the backends with `env:` placeholders, and the base pack's jobs (`--no-pack`: no jobs; `empty`: runners only). Asks for what is not given at a terminal. Never overwrites a configuration, never asks for a secret value. |
| `vigil uninstall [--yes] [--keep-config]` | Removes Vigil: the service, the running workers proven to be Vigil's (never anything else), the root (or all but `config/`, `scripts/` and `packs/`) and the command link or `PATH` entry. Lists what it will remove and asks first. |
| `vigil doctor` | How well Vigil runs here, changing nothing: what its runs cost, how fast a shell starts, who besides their owners can change what it runs, and on Windows .NET's native images, Defender and PowerShell's logging policies. Exits 1 on any warning. |
| `vigil doctor --fix [--yes]` | Fixes what doctor knows to be safe to fix. Today that's one thing, on Windows: building .NET's queued native images, from an elevated prompt, after asking (`--yes` doesn't ask). Elsewhere it says there's nothing to fix. |
| `vigil version [--supervisor]` / `about` | The installed version (`--supervisor`: the version the running supervisor is on); `about` adds where Vigil is installed. |
| `vigil self update [--check] [--version <v>]` | Updates this install to the latest release, or the one given, verified and rolled back if it does not run. `--check` only says whether there is one. See [Update](#update). |
| `vigil pack list \| search \| info \| install \| enable \| disable \| update \| verify \| remove \| download \| config` | The packs: see [Packs](#packs). |

On Linux and macOS the command is `app/vigil`; on Windows it is `app\vigil.ps1`. All take `--root <dir>` (`-Root <dir>` on Windows). Without it the root is `VIGIL_ROOT`, else the root a package names (`/opt/vigil` for the `.deb` and `.rpm`), else the folder that contains `app/`.

---

## Files on disk

Everything lives under one root, so uninstalling is a single delete:

```text
<root>/
  app/                          Vigil itself (replaced on upgrade)
    vigil, vigil.ps1              the command (Linux/macOS, Windows)
    bin/vigil.cmd                 "vigil" on Windows, through the PATH
    VERSION                       the installed release
    lib/posix/                    the bash implementation
    lib/windows/                  the PowerShell implementation
  vendor/nssm/                  NSSM, for the Windows service (Windows only)
  config/
    vigil.config                  your configuration (never overwritten)
    secrets/<NAME>                Vigil's secret store: owner-only; DPAPI-encrypted on Windows
  scripts/                      your job scripts (never overwritten)
  packs/
    <name>/                       an installed pack: its pack.config and this platform's scripts
    .index, .index.sig            the signed index of the packs release last read
  cache/                        fetched scripts, by source and commit or digest (safe to delete)
  state/
    supervisor.lock               held open by the live supervisor
    config.valid                  the last valid configuration (without sources)
    config.active                 with sources: the activation record, naming the configuration and every cached script
    configs/<sha256>.config       the configurations the activation records name
    sources/<name>.state          each source's last check
    jobs/<job>.state              each job's last run: status, times, identities, summary
    locks/<job>.<run>.launch      a run launched, not yet claimed
    locks/<job>.<run>.token       held open by the live worker
    locks/<job>.<run>.timeout     a run being stopped for max_runtime
    schedule/<job>.cursor         the last slot each job dealt with
    recovery/<job>.recovery       why a job is held (uncertain runs)
    backends/<name>.state         a failing backend's backoff
    logs/                         log forwarding: a checkpoint per file, and the forwarder's state
  logs/
    supervisor/<date>.log         what the supervisor did
    supervisor/jobs.log           the live status view, rewritten every tick
    jobs/<job>/<date>.log         each run: start, stdout, stderr, end
  spool/
    incoming/                     events waiting for the sender
    fanout/                       fan-outs in progress
    backends/<name>/              each backend's delivery queue
  metrics/vigil.prom            the file backend's output (configurable)
```

Every state, cursor and record file is written to a temporary name and renamed into place, so a reader never sees a half-written file. A job log line reads:

```text
2026-10-30T15:07:35Z 20261030T150733Z-16052 out metric rows 5 table=orders
<UTC time>           <run id>               <run|out|err> <text>
```

---

## Repository layout

```text
app/
  vigil                 the command, Linux/macOS (bash)
  vigil.ps1             the command, Windows (PowerShell)
  lib/posix/            bash implementation        config.sh, schedule.sh, worker.sh, ...
  lib/windows/          PowerShell implementation  Config.ps1, Schedule.ps1, Worker.ps1, ...
vendor/nssm/            NSSM 2.24-101 (public domain), registers the Windows service; NOTICE gives its source and hashes
packs/                  the packs, one folder each: pack.config, README.md, and linux/, macos/, windows/ scripts
packaging/              the .deb and .rpm, Homebrew, Scoop and MacPorts packages
tests/
  run-conformance.sh    shared conformance suite, bash runner
  Run-Conformance.ps1   shared conformance suite, PowerShell runner
  conformance/          the shared cases: inputs and expected outputs
  integration/          end-to-end tests that run real jobs and a real supervisor
  integration/backends/ real services in Docker for the backends, sources, stores and packs, and their reports
  mocks/                annotated example configurations, also tested
verification/vigil-lean/ Vigil-Lean: the core's decisions modelled in Lean, their proofs, and the proof register
tools/new-pack.sh       starts a pack; check-pack.sh and Check-Pack.ps1 check one against CONTRIBUTING.md
tools/<family>/         the generators (gen.py) that write some packs' scripts, and their Java clients
tools/docs/             the documentation site generator (build.sh) and publisher (publish.sh)
tools/release/          builds the release archives and SHA256SUMS (package.sh), the packages, and packs releases (packs.sh)
backlog/                what is planned, and in backlog/fixed/ what was done
install.sh, install.ps1 the one-line installers
SPECIFICATION.md        the full design: what Vigil does and why
VISION.md               the product vision
WHY.md                  why Vigil exists, and where it fits beside other tools
FAILURES.md             a failing job, from the alert to the rerun
CONTRIBUTING.md         how to contribute a script, a pack or a change to Vigil
```

Every file in `lib/posix/` has a twin of the same name in `lib/windows/` (`config.sh` and `Config.ps1`). Each follows its own platform's naming convention, and the two must behave identically.

**Documentation site.** <https://godspeedhq.github.io/vigil/> is generated from the repository: this README, the specification (a page per section), the commands from their own usage text, every validator error code with its meaning and the tests that cover it, the test inventory, the example configurations and the backlog. Nothing on it is edited by hand. To update it after merging to main:

```sh
bash tools/docs/build.sh            # optional: generate into .site/ to look at locally
bash tools/docs/publish.sh          # regenerate from main and publish (needs gh)
```

---

## Testing

Two layers keep the twins honest.

**Conformance.** The suite in `tests/conformance/` feeds the same inputs to both implementations and requires byte-identical output: configuration parsing and validation, effective settings, command lines, schedule decisions, outcomes, metric parsing, run events, recovery conclusions, the `file` backend merge, and every example configuration.

```sh
bash tests/run-conformance.sh              # Linux, macOS, Git Bash
pwsh tests/Run-Conformance.ps1             # PowerShell 7
powershell -File tests\Run-Conformance.ps1 # Windows PowerShell 5.1
```

**Integration.** The tests in `tests/integration/` run real jobs and a real supervisor, then check the results end to end:
- runs, outcomes, logs and events;
- overlap, and every due run starting;
- crashes and abandoned launches;
- `max_runtime` stopping a job that ignores TERM;
- uncertain runs under each policy, with an unrelated process that must never be killed;
- sources: git, https, local and sftp against local servers, digests, a remote configuration following a branch, and the last valid configuration surviving every kind of failure;
- log forwarding against a mock OTLP receiver: what stays local, checkpoints, every failure a destination can give, and every kind of gap;
- service registration in system and user mode, with a running job that must outlive `vigil stop` and `vigil service remove`.

CI runs both layers for every pull request on Ubuntu, on macOS with the system bash 3.2 (GitHub's Apple Silicon runner), and on Windows (GitHub's Server 2025 runner) with Windows PowerShell 5.1 and PowerShell 7. Every pack is checked against [CONTRIBUTING.md](CONTRIBUTING.md) and its scripts run, on each platform. Some service packs run against the real thing in CI: PostgreSQL, MySQL, MariaDB, Valkey, Redis, nginx and SQL Server on Ubuntu, and PostgreSQL on Windows. The `.deb` and `.rpm` are installed, upgraded and removed in containers, and the Homebrew formula on macOS. Real metrics backends, secret stores, sources and the services behind the other packs run outside CI, in Docker on a Fedora test machine, with Vigil on Linux, an Intel Mac (macOS 12) and Windows 11: [their reports](tests/integration/backends/reports/). The [Test evidence](https://godspeedhq.github.io/vigil/evidence/) page shows the console output of the newest passing run on `main`, for each platform.

**Proofs.** A few decisions carry Vigil's promise: when a job is due, cron, what a run was after a crash, overlapping runs, what the spool keeps, which configuration is in force, and how a run is started. Each is written again in [Lean](https://lean-lang.org), a language whose proofs a computer checks, beside the bash and PowerShell code it follows, and what the specification promises about it is proven: 51 theorems over seven models, resting on Lean's own axioms alone. The proofs are about the model, not the code; recovery is also held to both engines by test, through 960 cases the model computes. [`verification/vigil-lean`](verification/vigil-lean) has the model, and its [proof register](verification/vigil-lean/docs/proof-register.md) says what is proven, what is only checked, and what is left out for now. None of it is needed to build, install or run Vigil.

---

## Design rules

These hold everywhere in the code and are spelled out in [`SPECIFICATION.md`](SPECIFICATION.md):

- **bash 3.2 and PowerShell 5.1 are the floor.** No associative arrays, `mapfile` or `${var,,}` in bash; nothing beyond Windows PowerShell 5.1.
- **No floating point for numbers.** Values are exact decimal strings, so both platforms agree to the digit.
- **No secrets anywhere Vigil writes.** Not in logs, state, spool files or command lines.
- **Atomic writes.** A temporary file in the same directory, then a rename.
- **Evidence, not authority.** State is one piece of evidence among several; a run is concluded over only when nothing says it may be alive.
- **Ownership before termination.** Never kill by PID alone.
- **Nothing silent.** Dropped events, gaps, crashes and uncertainty are always counted and reported.

---

## Contributing

Vigil is built to make adding checks easy: a check is just a script that prints `metric` lines, or an existing Nagios plugin. [`CONTRIBUTING.md`](CONTRIBUTING.md) has the rules for a contributed script, how it is reviewed and tested, and how it reaches a signed release.

Review is closest at the middle:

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

**A pack** never touches Vigil itself: `tools/new-pack.sh <name>` starts one, `tools/check-pack.sh --run <name>` checks and runs it, and [Your first pack](CONTRIBUTING.md#your-first-pack) walks through the rest.

**Vigil itself:**

- Read the relevant section of [`SPECIFICATION.md`](SPECIFICATION.md) first. The spec leads, and code follows it.
- Change both implementations together, and add or update a conformance case that proves they agree.
- Run the conformance suite in bash and both PowerShells before opening a pull request.
- A change to the core, the few decisions with proofs behind them (when a job is due, cron, recovery after a crash, overlapping runs, the spool, reload, starting a run), takes longer to review: it is checked against its model by hand. [The core](CONTRIBUTING.md#the-core-the-decisions-with-proofs-behind-them) lists them, and says why. You don't need to know Lean.

---

## Licence

Vigil is released under the [Apache License 2.0](LICENSE). Created by Bankole Ogundero and the Vigil contributors.

Vigil and its packs are provided "as is", without warranties or conditions of any kind. Run them at your own risk: see [LICENSE](LICENSE) and the [pack disclaimer](packs/README.md#disclaimer).
