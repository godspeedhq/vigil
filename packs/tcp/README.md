# The tcp pack

TCP ports, checked the way a client meets them. For each target you list, a `host:port` anywhere this machine can reach, the pack opens a connection and closes it. It reports whether the connection was taken, and if not why: **refused** (nothing listens there), **timeout** (nothing answers, or a firewall drops it), **no such host** (DNS), **unreachable** (no route to it). And how long connecting took.

It is the simplest check there is, and the one that answers the first question of every outage: *is it even there?* The database whose service is "running" but stopped listening. The cache on a host that rebooted into the wrong network. The firewall rule that changed on Friday. The SMTP relay, the LDAP server, the SFTP endpoint a partner gave you, the internal service that never got a pack of its own. If it has a port, this checks it.

**Nothing is sent.** The pack connects and closes, so the service sees a client come and go, and nothing else. A port that takes the connection is up, whatever answers there. To check what answers, the [http](../http/README.md) pack reads a URL's status and the [tls](../tls/README.md) pack a certificate. On Linux and macOS it needs only `bash`, using bash's own `/dev/tcp`; on Windows, only PowerShell.

1. `vigil pack enable tcp`, then in `vigil.config` set the job's `TCP_TARGETS`: the targets, `host:port`, separated by spaces.

   ```ini
   env = TCP_TARGETS=db.example.com:5432 10.0.0.7:6379 smtp.example.com:25 [2001:db8::5]:22
   ```

   An IPv6 address goes in brackets. Each target is tagged `target=<as you listed it>`.

2. Each target has `TCP_TIMEOUT` seconds (5 by default) to connect. The job runs every minute; `max_runtime = 5m` covers fifty targets that all time out.

**A target that does not answer is a reading**, `up 0` with why, and the run succeeds: alert on it in your backend. A target that is not `host:port` reads `up 0 reason=bad_target`, so a typo shows rather than hides.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `bash`, `awk` (every Linux has them; GNU `date` or `perl` for `connect_ms`) | the same: macOS has them, with `perl` | Nothing: PowerShell 5.1 or later |
| The targets | any TCP port | | |
| Access | network access to each target, as a client would have | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `tcp_ports` | For each target: whether it took the connection, why not, how long connecting took. In all: the targets, and those down | minute |

**Refused and timeout mean different things.** *Refused* is the host answering "nothing listens here": the host is up and the service is not. *Timeout* is silence: the host is down, or a firewall between drops the connection, or the address is wrong. The first is a service to restart; the second is a host or a network to look at.

**`connect_ms` includes looking up the name.** A connection that takes much longer than its habit is a host, a network or a DNS server under strain. On Linux and macOS it includes starting a subshell, a few milliseconds.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `tcp.targets`.

```text
+--------------------------------------------------------------------------------------------------+
| tcp_ports   tcp.<metric>   every 1m                                                              |
+---------------+----------------------------------------------------------------------------------+
| targets       | the targets in TCP_TARGETS                                                       |
| targets_down  | of those, how many did not take the connection                                   |
| up            | 1 when the connection was taken, else 0; tagged target=<as listed> and           |
|               | reason=<ok, refused, no_such_host, unreachable, timeout, bad_target, failed>.    |
|               | bad_target: not host:port; failed: any other error                               |
| connect_ms    | the time to look up the name and connect, when it did (with the start of a       |
|               | subshell, a few ms)                                                              |
| ..._not_shown | how many a list left out past its limit (targets; the limit is in the script's   |
|               | header)                                                                          |
+---------------+----------------------------------------------------------------------------------+
| GOOD  up 1 for every target; targets_down 0.                                                     |
| WATCH connect_ms well above its usual: a host, or the network to it, under strain.               |
| BAD   up 0 (reason says why: refused, nothing listens; timeout, nothing answers, or a firewall   |
|       drops it; no_such_host, DNS); targets_down above 0.                                        |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the targets made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `tcp.up` (by `target`) | 1 |  | 0: `reason` says why | `refused` (a port nothing listens on), `timeout` (an address that never answers), `no_such_host`, `unreachable` (an IPv6 address with no route), `bad_target` (`nope`, and a port past 65535) |
| `tcp.targets_down` | 0 |  | Above 0: one alert for any of the above | 6 of 8 |
| `tcp.connect_ms` (by `target`) | Its habit | Several times its habit |  | 3 to 5 ms on Fedora; 1 to 333 ms on Windows, through two SSH tunnels |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-28 by `tests/integration/backends/scripts/run-http.sh` (which tests the http pack too), against `compose.http.yaml`: **nginx 1.30.8** answering plain HTTP on one port (a 200, a health page, a 301, a 404, a 500, and a page that waits forever on an address that does not answer); HTTPS on another, with a certificate for `localhost` from a CA the run made; a port that answers, but not in HTTP (an SSH greeting); and a port that takes every connection and never answers. Besides: a port nothing listens on, a host that does not exist, an address that never answers, and an IPv6 address with no route to it. Eight targets: the plain HTTP port; the port that takes every connection and never answers (up: it takes the connection); the port nothing listens on; a host that does not exist; `10.255.255.1:9`, an address that never answers; `[2001:db8::1]:80`, an IPv6 address with no route; `nope`; and a port past 65535.

- **On Fedora** (Fedora 44, bash 5.3): each target's reading checked: up for both ports that take the connection, each timed; `refused`, `no_such_host`, `timeout` within `TCP_TIMEOUT`, `unreachable`, and `bad_target` for both that are not `host:port`; no targets, none counted. **35 passed, 0 failed**, with the http pack's; through Vigil (enable, precheck, the job, every target counted, those down counted, the metrics in the backend by target): **17 passed, 0 failed**, with the http pack's ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/fedora/pack-http-tcp/console.txt)).
- **On Windows**, on the HP test machine (Windows 11) as an account that is not an administrator, the same eight through SSH tunnels, under Windows PowerShell 5.1 and PowerShell 7: each the same as on Fedora: **58 passed, 0 failed**, with the http pack's; through Vigil, **15 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/windows/pack-http-tcp-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, awk and perl): each as on Fedora: **30 passed, 0 failed**, with the http pack's; through Vigil, **17 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/macos/pack-http-tcp-macos/console.txt)).

**What the run taught the pack:**

- **bash's `/dev/tcp` has no time limit for connecting**: an address that never answers held a connection for 75 seconds on the Mac. Each connection now has `TCP_TIMEOUT` seconds.
- **On macOS, bash 3.2 reports a connection it was stopped in as an error of its own** ("Interrupted system call"), so the first run on the Mac read that address as `failed`. The job now knows when it stopped one, and reads `timeout`.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
