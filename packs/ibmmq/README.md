# The ibmmq pack

An IBM MQ queue manager: whether it runs, its command server and channel initiator, its connections, its log and the file systems under it, and its dead-letter queue; each local queue's depth against its maximum, the applications reading it, its oldest message, and gets or puts disabled; and its channels, running, retrying or stopped, and the clients connected. It reads through IBM's own `runmqsc`, with `DISPLAY` commands only, as an account or user that may display and do nothing else. Linux, macOS and Windows.

It reads one of two ways:

- **On the queue manager's machine, in bindings**: `runmqsc` connects as the account Vigil runs as. Nothing goes over the network, and there is no password.
- **From anywhere, as a client**: give the jobs `MQSERVER` (`CHANNEL/TCP/host(port)`, or a channel table with `MQCHLLIB` or `MQCCDTURL`) and `MQ_USER`, and the user's password as a secret. `runmqsc` reads the password as its first line of input: never on a command line. This needs IBM's MQ client on the Vigil machine.

## Setting it up

1. Make an account (in bindings) or a user (as a client) for the monitor, `vigilmon` here, and grant it display authority, as an MQ administrator. In bindings:

   ```text
   SET AUTHREC PRINCIPAL('vigilmon') OBJTYPE(QMGR) AUTHADD(CONNECT,INQ,DSP)
   SET AUTHREC PROFILE('**') PRINCIPAL('vigilmon') OBJTYPE(QUEUE) AUTHADD(DSP,INQ)
   SET AUTHREC PROFILE('**') PRINCIPAL('vigilmon') OBJTYPE(CHANNEL) AUTHADD(DSP)
   ```

   As a client, `runmqsc` puts its commands to the command server's queue and gets the replies from a queue made from a model, so add:

   ```text
   SET AUTHREC PROFILE('SYSTEM.ADMIN.COMMAND.QUEUE') PRINCIPAL('vigilmon') OBJTYPE(QUEUE) AUTHADD(PUT,INQ,DSP)
   SET AUTHREC PROFILE('SYSTEM.MQSC.REPLY.QUEUE') PRINCIPAL('vigilmon') OBJTYPE(QUEUE) AUTHADD(GET,BROWSE,INQ,DSP)
   ```

   and let it connect through a channel of its own, checked by password (`CHLAUTH`, `CONNAUTH`), as your site does for its clients. The command server still checks each command's own authority, so the user may display and nothing more: putting to the command queue lets it ask, not change.

   **MQ does not add profiles up.** For each object, it takes the user's most specific profile alone. Give `vigilmon` a profile for `SYSTEM.ADMIN.COMMAND.QUEUE` without `DSP`, and `**`'s `DSP` no longer reaches that queue: every `DISPLAY QLOCAL(*)` is then refused ("AMQ8135E: Not authorized"), as our first test run found. The same holds for a user that already has profiles of its own, such as an application's: grant `DSP` on each of them, or give the monitor a user of its own.
2. As a client: `vigil secret set MQ_PASSWORD`, as the account Vigil runs as.
3. `vigil pack enable ibmmq`, then set each job's `MQ_QMGR` in `vigil.config`. As a client, add under it:

   ```text
   env         = MQSERVER=VIGIL.SVRCONN/TCP/mq1.example.com(1414)
   env         = MQ_USER=vigilmon
   secret      = MQ_PASSWORD=secret:MQ_PASSWORD
   ```

   Where `runmqsc` is not on the `PATH` (on Linux, IBM MQ installs it in `/opt/mqm/bin`; a client unzipped on Windows, in its `bin64`), give `env = MQ_INSTALLATION_PATH=<the installation>`.
4. **For the oldest message's age**, turn queue monitoring on, for the queue manager (`ALTER QMGR MONQ(MEDIUM)`) or the queues that matter (`ALTER QLOCAL(...) MONQ(MEDIUM)`). Without it, `oldest_message_seconds` is left out, and `ibmmq.queue_monitoring` reads 0. The pack never changes it.

`MQ_QUEUES` in the queues job's `env` line names the queues to read (`PAYROLL.*`); by default every local queue but `SYSTEM.*`, with the dead-letter queue and the transmission queues whatever their names.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `runmqsc`: the IBM MQ server (bindings), or IBM's MQ client (as a client: its redistributable client is a tar file, nothing to install) | `runmqsc` from IBM's MQ toolkit for macOS (as a client), which IBM builds for Apple silicon only | `runmqsc.exe`: the IBM MQ server, or IBM's redistributable client (a zip, nothing to install) |
| The queue manager | IBM MQ 9.4; tested with 9.4.5.0, read in bindings and as a client (the client: 9.4.5.0 and 10.0.1.0) | | |
| An account or user | `vigilmon`, with display authority only (step 1) | | |
| A secret | As a client: `MQ_PASSWORD` (step 2) | | |
| Where | Each job's `env` lines: `MQ_QMGR`; as a client `MQSERVER` (or `MQCHLLIB`, `MQCCDTURL`) and `MQ_USER`; `MQ_INSTALLATION_PATH`; for the queues job `MQ_QUEUES` | | |

## Its jobs

| Job | Reports | Linux | macOS | Windows |
| --- | --- | --- | --- | --- |
| `ibmmq_status` | Up, its version, how long it has run, its command server and channel initiator, connections, its log in use, the file systems under its data and log, whether queue monitoring is on, the messages on its dead-letter queue | Yes | Yes | Yes |
| `ibmmq_queues` | For each local queue: depth against its maximum, readers and writers, its oldest message's age, since the last get, its file's use, uncommitted messages, gets and puts allowed; the queues nearly full | Yes | Yes | Yes |
| `ibmmq_channels` | For each channel between queue managers: running, retrying or stopped, and messages moved; for each client channel, the clients connected; the totals | Yes | Yes | Yes |

Each script's header says what its metrics mean and how to read them. Worth knowing:

- **A queue with no reader and a rising depth is the classic outage**: the application that reads it has stopped, and its senders carry on until the queue is full (`depth_pct` 100), when their puts fail (MQRC 2053). `readers` 0, `depth` rising and `oldest_message_seconds` climbing say so before then.
- **A retrying sender is a queue filling elsewhere**: its messages wait on its transmission queue (`kind=xmit`). MQ itself disabled gets on the transmission queue of our retrying channel (`get_enabled 0`; we did not): on a transmission queue, that is not a fault in itself. Between its tries, a retrying channel reads `BINDING` (or `STARTING`, `INITIALIZING`, `REQUESTING`) for a moment, then `RETRYING` again: `retrying` counts those too, so that it does not flicker to 0 while the channel is as broken as before. A channel starting as it should passes through them in seconds.
- **The dead-letter queue is where MQ puts what it could not deliver**: `dead_letter_messages` above 0 is always worth a look (IBM's `amqsdlq` sample or `runmqdlq` says why each message is there).
- **`ibmmq_channels` reads the channels' status alone**: a channel that has not run since the queue manager started has none, and is not listed (inactive: not a fault). A client's `DISPLAY CHANNEL(*)` took 30 seconds to answer in our tests, where `DISPLAY CHSTATUS(*)` took one.

A queue manager that is not running (`reason=stopped`), not there (`reason=missing`), or that a client cannot reach (`reason=unreachable`: refused, no such host, or no answer in 20 seconds) reports `up` 0, and the run succeeds: that is a reading. With no `MQ_QMGR`, `up` 0 `reason=unset`. A login or an authority refused fails the run, and its log says why, in MQ's words ("AMQ8135E: Not authorized").


<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `ibmmq.up`.

```text
+--------------------------------------------------------------------------------------------------+
| ibmmq_status   ibmmq.<metric>   every 1m                                                         |
+-------------------------+------------------------------------------------------------------------+
| up                      | 1 when the queue manager runs, else 0, tagged reason=<stopped (or not  |
|                         | available to a client), missing (no queue manager of that name here),  |
|                         | unreachable, or unset: no MQ_QMGR>                                     |
| info                    | always 1, tagged version=<its version> and qmgr=<its name>             |
| uptime_seconds          | since it started                                                       |
| command_server          | 1 when its command server runs (clients' runmqsc and monitoring need   |
|                         | it)                                                                    |
| channel_initiator       | 1 when its channel initiator runs (channels need it)                   |
| connections             | connections to it now                                                  |
| log_in_use_pct          | its primary log in use, of its size: past 100, it uses secondary logs  |
| log_utilization_pct     | the log it needs, of its primary log: what a long transaction, or one  |
|                         | left open, makes grow                                                  |
| filesystem_used_pct     | the file system under its data, used (when it is its own: SHARED       |
|                         | otherwise, and left out)                                               |
| log_filesystem_used_pct | the file system under its log, used (likewise)                         |
| queue_monitoring        | 1 when queue monitoring (MONQ) is on, for the oldest message's age     |
| dead_letter_messages    | messages on its dead-letter queue, tagged queue=<it> (when it has one) |
| dead_letter_pct         | of the queue's maximum depth                                           |
+-------------------------+------------------------------------------------------------------------+
| GOOD  up 1; command_server 1 and channel_initiator 1; log_in_use_pct below 100;                  |
|       dead_letter_messages 0.                                                                    |
| WATCH log_in_use_pct past 100: secondary logs in use; log_utilization_pct climbing: a            |
|       transaction held open; filesystem_used_pct past 80; connections far above usual.           |
| BAD   up 0; command_server 0 or channel_initiator 0; dead_letter_messages rising: messages MQ    |
|       could not deliver (amqsdlq or runmqdlq says why); log_utilization_pct near 100: the log    |
|       fills, and transactions are backed out.                                                    |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the scripts' headers explain; "In our tests" is what the queue managers in trouble on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `ibmmq.up` | 1 |  | 0: `reason` says why | `reason=stopped` for QM3, made and not started; `reason=missing` for a name with no queue manager; `reason=unreachable` for nothing listening, a host not there, and packets dropped |
| `ibmmq.command_server`, `channel_initiator` | 1 |  | 0 | 1 and 1 |
| `ibmmq.log_in_use_pct` | Below 100 | Past 100: secondary logs in use |  |  |
| `ibmmq.dead_letter_messages` | 0 | Above 0 | Rising | 3, put there by the test |
| `ibmmq.queue.depth_pct` | Low, and falling back | Past 70 | Past 90: puts fail at 100 | 95.00 for APP.ORDERS, 95 of 100 |
| `ibmmq.queue.readers` | 1 or more where an application reads | 0 with depth rising | 0 for long with depth rising: the reader has stopped | 0 for APP.ORDERS; 1 for APP.LIVE, read as messages came |
| `ibmmq.queue.oldest_message_seconds` | Seconds | Climbing | Past what the application can bear |  |
| `ibmmq.queue.get_enabled`, `put_enabled` | 1 |  | 0 where it should be 1 | 0 for APP.HELD, its gets disabled, 5 messages waiting |
| `ibmmq.channel.retrying` | 0 | 1 for minutes | 1 for long: its transmission queue fills | 1 for QM1.TO.GONE, its message waiting on GONE |
| `ibmmq.channel.stopped` | 0 |  | 1 on a channel that should run | 1 for QM1.HALTED |
| `ibmmq.channel.running` | 1 for a sender with messages to send |  |  | 1 for QM1.TO.QM2, its message moved to QM2 |

## How it was tested

**Tested** on 2026-11-30 by `tests/integration/backends/scripts/run-ibmmq.sh`, against `compose.ibmmq.yaml`: **IBM MQ 9.4.5.0**, IBM's own image of MQ Advanced for Developers, as QM1 and QM2. On QM1, in trouble on purpose: **APP.ORDERS**, 95 messages of its maximum 100, and nobody reading; **APP.LIVE**, read as messages arrive; **APP.HELD**, gets disabled, 5 messages waiting; the dead-letter queue, 3 messages; **QM1.TO.QM2**, a sender to QM2, running; **QM1.TO.GONE**, a sender to an address that drops the packets, retrying, its message waiting; **QM1.HALTED**, a sender stopped; and **QM3**, made and not started. Queue monitoring on (`MONQ(MEDIUM)`). (MQ 10.0's image needs a CPU with AVX2, which our Fedora test machine lacks: the queue manager tested is 9.4.)

- **On Fedora** (Fedora 44, bash 5.3), in QM1's container: in bindings, as `vigilmon`, with step 1's display authority and no more: QM1 up, its command server and channel initiator, its 3 dead letters; APP.ORDERS 95.00% full, no reader, its oldest message seconds old; APP.LIVE read; APP.HELD's gets disabled; GONE's message waiting; the three senders running, retrying and stopped, and the messages moved to QM2. As a client, as the image's user `app` (given the client's records of step 1), its password on `runmqsc`'s standard input: the same. Then a queue manager not there, QM3 not started, an account with no authority, a wrong password, nothing listening, a host not there, an address that drops the packets (IBM's client gave up by itself, with AMQ9202E, before the jobs' 20 seconds), and no `MQ_QMGR`: **22 passed, 0 failed**. Then `service-packs.sh` through Vigil, in bindings, as `vigilmon`, and QM3 read as up 0: **10 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/fedora/pack-ibmmq/console.txt)).
- **On Windows**, on the HP test machine (Windows 11), under Windows PowerShell 5.1 and PowerShell 7, with IBM's redistributable MQ client (10.0.1.0, unzipped), as a client of QM1 held on Fedora, through an SSH tunnel: QM1's status, its queues, its three senders; a wrong password, nothing listening, a host not there, no `runmqsc.exe`, and no `MQ_QMGR`: **16 passed, 0 failed**; through Vigil, its lines added as step 3 says, **10 passed, 0 failed** under each, the password by an `env:` reference, as a logon over SSH has no secret store ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/windows/pack-ibmmq-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own `awk`): **not against a queue manager**. IBM's MQ toolkit for macOS, the only `runmqsc` for a Mac, is built for Apple silicon alone (10.0.0.0 and 10.0.1.0: `lipo` says arm64), and this Mac is Intel. The macOS scripts, the same as Linux's, were run against `runmqsc`'s output recorded from QM1 (as `vigilmon`, for the same commands) and played back by a stand-in: QM1's status, its queues and its channels read as on Fedora, QM3 stopped, a queue manager not there, no `MQ_QMGR`: **8 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-30/macos/pack-ibmmq-macos/console.txt)). That proves the parsing under bash 3.2 and macOS's `awk`, not a live connection.

**What the run taught the pack:**

- **MQ does not add profiles up**: our client user's own profile for the command queue (`PUT,INQ`) took `**`'s `DSP` away from that one queue, and the whole `DISPLAY QLOCAL(*)` was refused. Step 1's records give that queue `DSP` too.
- **A client that cannot connect says so in its own words** (`AMQ9202E: Remote host not available, retry later`), and `runmqsc` exits 20: the jobs read AMQ9202E, AMQ9204E and AMQ9205E as `up` 0, `reason=unreachable`.
- **A client's `DISPLAY CHANNEL(*)` took 30 seconds to answer**, every time, where `DISPLAY CHSTATUS(*)` and the queues' displays took one: `ibmmq_channels` reads the status alone.
- **In bindings, display authority is enough**: `runmqsc` on the queue manager's machine needs no authority on the command queue.
- **A retrying channel does not always read RETRYING**: on Windows, under PowerShell 7, our first run caught QM1.TO.GONE between two tries, and `retrying` read 0 for a channel that had not stopped failing. `retrying` now counts the states between tries too.

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
