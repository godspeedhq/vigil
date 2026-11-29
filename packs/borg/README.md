# The borg pack

BorgBackup repositories, from what Borg says about them, and from their files where they live. Whether a repository answers; its archives; how long since the last complete one; backups that were interrupted, which Borg keeps as checkpoints and its own `borg list` hides. The last archive's time, files and sizes, and how much it added; the repository's size. And on the machine that holds a repository: whether it is locked and for how long, how long since its last commit, its size against its quota, and the disk under it.

A backup that stops is quiet. A cron line that no longer runs, a laptop that is never on at two in the morning, a source that is unmounted (and backed up, empty, every night): Borg reports nothing, because nothing runs. A backup cut short by a reboot leaves a checkpoint that `borg list` does not show, and its data stays in the repository. A backup killed while it holds the lock, in a container or on a machine whose name has changed, leaves the lock behind, and every backup after it fails in a second ("Failed to create/acquire the lock"). A repository past its storage quota refuses every backup. The pack reads each of these: **since the last complete archive**, **the checkpoints**, **the lock and its age**, **the quota**.

**It only reads, and never gets in a backup's way.** `archives` and `stats` run `borg list` and `borg info` with `--bypass-lock`, from a folder of their own (`BORG_MONITOR_DIR`): a monitor that took the repository's lock, even a shared one, could make a backup fail, since `borg create` waits only one second for a lock by default. `repository` reads the repository's folder, and runs no `borg` at all.

1. **For `archives` and `stats`**, on any machine that can reach the repository: `borg` 1.2 or 1.4 (on macOS, BorgBackup's own binary from its releases, or MacPorts or Homebrew). Then `vigil pack enable borg`, give Vigil the repository's passphrase, and set `BORG_REPO` in the two jobs' `env` lines:

   ```console
   $ vigil secret set BORG_PASSPHRASE
   ```

   ```ini
   env         = BORG_REPO=ssh://backup@backup.example.com/./repos/web01
   env         = BORG_RSH=ssh -i /etc/vigil/borg_monitor_key
   ```

   For a repository with no encryption, take out the jobs' `secret` lines. `BORG_ARCHIVES_GLOB` (`web01-*`) reads one host's archives in a repository several share.

2. **Over SSH, give the monitor a key of its own**, which the server lets run Borg in **append-only** mode, in its `authorized_keys`:

   ```text
   command="borg serve --append-only --restrict-to-path /srv/borg",restrict ssh-ed25519 AAAA... vigil-monitor
   ```

   Borg has no read-only mode: append-only is the closest. The key can still add data, but not remove what is there for good.

3. **For `repository`**, on the machine that holds the repository (a backup server, or the one whose disk the backups write to): `vigil pack enable borg_repository`, and `BORG_REPO_PATH` in its `env` line. The account Vigil runs as needs to read the repository's folder. Borg makes it readable to its owner alone by default; give it a group Vigil's account is in, and have Borg keep it readable to that group:

   ```text
   command="borg serve --umask 027 --restrict-to-path /srv/borg",restrict ssh-ed25519 AAAA... backups
   ```

   `chgrp -R borg /srv/borg/web01 && chmod -R g+rX /srv/borg/web01` for one already there, and `usermod -aG borg vigil`. A repository it cannot read fails the run, and says so.

`BORG_MONITOR_DIR` (default `~/.cache/vigil-borg` of the account Vigil runs as) is where the monitor keeps Borg's records of the repositories it reads, and the cache `stats` needs. That cache is like the backups' own: **the first `stats` run builds it**, which on a large repository takes as long, and as much memory, as a first backup would; the runs after it add only what is new. Hence once an hour.

**A repository that does not answer is a reading**, `up 0`, with `reason=unreachable` (the host, the port, SSH) or `reason=missing` (no repository there), and the run succeeds: alert on it in your backend. A wrong passphrase, or another failure, fails the run, and says why. A read that fails while a backup writes is tried once more, ten seconds on (see below).

## What it needs

| | Linux | macOS |
| --- | --- | --- |
| `archives`, `stats` | `bash`, `awk`, `borg` 1.2 or 1.4, `ssh` for a repository on another machine | the same (`bash` 3.2 does) |
| `repository` | `bash`, `awk`, `du`, `df`, `stat`; read access to the repository's folder | the same |
| Borg | 1.2 and 1.4 (tested: 1.4.5); not Borg 2, still in beta | the same |

There are no Windows scripts: Borg has no Windows build of its own. A Linux or macOS machine reads a repository wherever it is.

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `borg_archives` | Up or not, and why not; the encryption, and this machine's Borg; the complete archives; the checkpoints; since the last complete archive; whether the newest archive is a checkpoint, the last backup unfinished | 15 minutes |
| `borg_stats` | The last complete archive: how long it took, its files, its size before and after compression, what it added after deduplication, how near Borg's limit on one archive; the repository: what it stores, what its archives hold, its chunks | hour |
| `borg_repository` | Where the repository lives: locked or not, and for how long; since its last commit; append-only or not; its size on disk, its quota and how much of it is used; the file system under it | 5 minutes |

**`last_archive_seconds` is the one to alert on.** Whatever stops your backups (a cron line, a timer, a machine that sleeps, a key that changed), the last archive gets older. Set the alert at a little more than your schedule's interval.

**`checkpoints` and `last_interrupted` are the backups that did not finish.** Borg writes a checkpoint every 30 minutes while a backup runs, and keeps it when the backup is cut short: `borg list` does not show them, and `borg info --last 1` takes one for the last archive. The pack counts them apart, and reads its statistics from the last complete archive. Their data stays in the repository until a later backup completes and `borg prune` and `borg compact` run.

**`lock_seconds` is a backup that has run too long, or a lock nobody holds.** Borg clears a lock left by a process of its own host that has gone, but not one from another host (a container, a machine sharing the disk): it stays, and every backup fails. Break it with `borg break-lock` once you are sure no Borg is running on that repository.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `borg.up`.

```text
+--------------------------------------------------------------------------------------------------+
| borg_archives   borg.<metric>   cron 7/15 * * * *                                                |
+----------------------+---------------------------------------------------------------------------+
| up                   | 1 when the repository answered, else 0, tagged reason=<unreachable or     |
|                      | missing>                                                                  |
| info                 | always 1 when it answered, tagged encryption=<its mode> and borg=<this    |
|                      | machine's borg version>                                                   |
| archives             | complete archives (matching BORG_ARCHIVES_GLOB)                           |
| checkpoints          | checkpoint archives: backups interrupted, kept as far as they got         |
| last_archive_seconds | since the last complete archive was started                               |
| last_interrupted     | 1 when the newest archive is a checkpoint: the last backup did not finish |
+----------------------+---------------------------------------------------------------------------+
| GOOD  up 1; last_archive_seconds under your schedule's interval (a daily backup: under 26        |
|       hours); last_interrupted 0.                                                                |
| WATCH checkpoints rising: backups are being cut short (a reboot, a timeout, a network drop) and  |
|       starting over; last_interrupted 1 once.                                                    |
| BAD   up 0; last_archive_seconds past twice your interval: backups are not being made; archives  |
|       0; last_interrupted 1 run after run.                                                       |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| borg_stats   borg.stats.<metric>   cron 23 * * * *                                               |
+---------------------------+----------------------------------------------------------------------+
| up                        | 1 when the repository answered, else 0, tagged reason=<unreachable   |
|                           | or missing>                                                          |
| last_duration_seconds     | how long the last complete archive took                              |
| last_files                | its files                                                            |
| last_original_bytes       | its size, before compression                                         |
| last_compressed_bytes     | after compression                                                    |
| last_deduplicated_bytes   | the data it added to the repository                                  |
| last_size_limit_pct       | how near it came to Borg's limit on one archive (its item list's     |
|                           | size)                                                                |
| repository_stored_bytes   | what the repository stores: compressed, each chunk once              |
| repository_original_bytes | what its archives hold, all together, before compression and         |
|                           | deduplication                                                        |
| repository_chunks         | its chunks, each counted once                                        |
+---------------------------+----------------------------------------------------------------------+
| GOOD  last_duration_seconds steady; last_deduplicated_bytes small beside last_original_bytes     |
|       (most data was there already).                                                             |
| WATCH last_deduplicated_bytes jumping: something new and large is being backed up (or something  |
|       that should be excluded); last_duration_seconds growing towards your schedule's interval;  |
|       repository_stored_bytes against the space it has.                                          |
| BAD   last_size_limit_pct past 80: this archive's file list nears Borg's limit (split the        |
|       backup); last_files falling to near 0: the backup reads an empty or unmounted source.      |
+--------------------------------------------------------------------------------------------------+

+--------------------------------------------------------------------------------------------------+
| borg_repository   borg.repository.<metric>   cron 2/5 * * * *                                    |
+-----------------------+--------------------------------------------------------------------------+
| up                    | 1 when BORG_REPO_PATH holds a Borg repository, else 0, tagged            |
|                       | reason=<missing, or unset: no BORG_REPO_PATH>                            |
| locked                | 1 when it is locked (a backup, prune, compact or check running, or one   |
|                       | that died)                                                               |
| lock_seconds          | since the lock was taken (0 when there is none)                          |
| last_commit_seconds   | since its last commit                                                    |
| append_only           | 1 when it is append-only                                                 |
| disk_bytes            | its size on disk (its data)                                              |
| quota_bytes           | its storage quota (0: none)                                              |
| quota_used_pct        | its size, of its quota (when it has one)                                 |
| filesystem_used_pct   | the file system under it, used                                           |
| filesystem_free_bytes | free on it                                                               |
+-----------------------+--------------------------------------------------------------------------+
| GOOD  locked 0 between backups, locked 1 while they run, for about as long as they take;         |
|       last_commit_seconds under your schedule's interval; filesystem_used_pct below 80.          |
| WATCH lock_seconds past your longest backup; quota_used_pct past 80; filesystem_used_pct past    |
|       80.                                                                                        |
| BAD   lock_seconds for hours with no backup running: a stale lock, and every backup fails until  |
|       it is broken (borg break-lock, once you are sure nothing runs); quota_used_pct near 100 or |
|       filesystem_free_bytes near 0: backups fail; last_commit_seconds past twice your interval.  |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the repositories in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `borg.up`, `borg.repository.up` | 1 |  | 0: `reason` says why | `reason=unreachable` for a host not there and a port where nothing listened; `reason=missing` for a repository not there (`reason=unset`: the repository job with no `BORG_REPO_PATH`) |
| `borg.last_archive_seconds` | Under your interval (daily: 26 hours) | Past it | Past twice it: backups are not being made | 172870 (2 days) for web02's archives; 259200 and more (3 days) for db; seconds for web01 |
| `borg.last_interrupted` | 0 | 1 once | 1 run after run: every backup is cut short | 1: web01's backup interrupted after a checkpoint |
| `borg.checkpoints` | 0 | Rising |  | 1 |
| `borg.archives` | Steady (your prune policy) |  | 0 | 4 in web (2 hosts), 2 for `web02-*` |
| `borg.stats.last_files`, `last_original_bytes` | Steady |  | Near 0: the source is empty or unmounted | 40 files, 2 MB |
| `borg.stats.last_deduplicated_bytes` | Small beside `last_original_bytes` | Jumping: something new and large, or not excluded |  | 0: web01-b had the same files as web01-a |
| `borg.stats.repository_stored_bytes` | Against the space it has | Above `repository_original_bytes`: data kept from interrupted backups |  | 302 MB stored for 6 MB in complete archives: the interrupted backup's 300 MB, kept for its checkpoint |
| `borg.stats.last_size_limit_pct` | Below 50 | Past 50 | Past 80: split the backup | 0 |
| `borg.repository.locked`, `lock_seconds` | 0 between backups; while one runs, about as long as it takes | Past your longest backup | Hours with no backup running: a stale lock, and every backup fails | 1, and seconds, for the backup killed in a container named "gone"; the next backup refused |
| `borg.repository.quota_used_pct` | Below 80 | Past 80 | Near 100: backups are refused | 129.23 for a 10 MB quota: Borg refused the backup at 10.98 MB, and the refused data stays on disk until `borg compact` |
| `borg.repository.filesystem_used_pct` | Below 80 | Past 80 | Past 95 | the test machine's disk |

## How it was tested

**Tested** on 2026-11-29 by `tests/integration/backends/scripts/run-borg.sh`, against `compose.borg.yaml`: **BorgBackup 1.4.5**, Fedora's package, on a backup server (`backup`, its repositories in `/repos`) and a client (`web01`) that backs up to it over SSH, with a key the server lets run `borg serve --umask 027` for the backups and an append-only one for the monitor, as this page says. In trouble on purpose: **web**, two hosts' archives, one of them backdated two days, the last backup of web01 cut short after a checkpoint, and a backup run while the pack reads; **db**, its last archive three days old; **stuck**, a backup killed (SIGKILL) while it held the lock, in a container of another host name; **quota**, a quota of 10 MB and a backup past it; **plain**, no encryption; **private**, made with Borg's default umask.

- **On Fedora** (Fedora 44, bash 5.3): `archives` and `stats` from the client as `vigil`, with the monitor's key: web's 4 archives and its checkpoint, the last backup interrupted, the stats of the last complete archive (not the checkpoint), deduplicated; web02's archives alone, 2 days old, and the same age read in New York time; db 3 days old; plain read with no passphrase; a backup that ran while both jobs read, and finished. `repository` on the server as `vigil`, in the group `borg`: web's commit and size; stuck locked, and the next backup refused for it; quota's quota and its use; private refused, and why; a folder with no repository. Then a wrong passphrase, a repository not there, a host not there, nothing listening, and the passphrases and keys in nothing the jobs printed: **24 passed, 0 failed**. Then `service-packs.sh` through Vigil, on the server, as `vigil`: **13 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/fedora/pack-borg/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, BSD `date`, `stat`, `du` and `df`), with BorgBackup's own macOS binary (1.4.5), against the same server through an SSH tunnel: web, web02's archives (dates read with BSD `date`), plain, a wrong passphrase, nothing listening; and `repository` against a repository on the Mac, a backup killed holding its lock: **9 passed, 0 failed**; through Vigil, **13 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-29/macos/pack-borg-macos/console.txt)).

**What the run taught the pack:**

- **`borg list` hides checkpoints**, and **`borg info --last 1` takes one** for the last archive: the pack lists with `--consider-checkpoints`, counts them apart, and asks `borg info` for the last complete archive by name.
- **A reader that shares the backups' cache waits on it**, `--bypass-lock` or not ("Failed to create/acquire the lock …/cache/…"): hence `BORG_MONITOR_DIR`. With a folder of its own and `--bypass-lock`, it read in half a second while a backup ran, and the backup finished undisturbed.
- **A read while a backup writes failed once** in six test runs, as the server replayed the backup's newest segments ("Replaying segments", exit 2). Read again, it worked; 75 more reads during backups, over SSH and on disk, all worked. The jobs try once more, ten seconds on, and say Borg's last word when that fails too.
- **A quota given to `borg init` over SSH is not kept**: the repository's config said 0, and a backup past it went through. Made on the server, the quota held. Over SSH, `borg serve --storage-quota` is the server's own, and the repository's config does not show it.
- **The data of a backup that failed stays**: 12.9 MB on disk for a 10 MB quota refused at 10.98 MB; 300 MB kept for the interrupted backup's checkpoint.
- **An unknown unencrypted repository asks a question**, and a job has nobody to answer it: the jobs answer yes for it (the monitor is new to the repository, not the backups), and no for a repository that has moved.
- **Borg prints times in the reader's time zone**: the same archive read in New York time and in UTC was the same age.
- **A backup killed in a container of another name leaves its lock**: Borg could not tell its process had gone, and refused the next backup.

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
