# The ntp pack

This machine's clock, checked against the time servers you trust. For each NTP server you list, the pack asks for the time once, as any client does, and reports **how far this clock is from it**, ahead or behind, the round trip, and the server's **stratum**: its distance from a real source of time. A server that answers that it is not synchronised itself, or that tells this client to go away (a **kiss of death**), is not up: its time is not to be trusted.

A clock that is wrong breaks things that seem to have nothing to do with time. Logs from two machines that disagree about what happened first. A certificate refused as "not yet valid". A token expired the moment it was issued. A database that orders writes by timestamp and keeps the wrong one. And past five minutes, Kerberos and Active Directory refuse every login. Clocks drift when nothing keeps them right: a time service that stopped, a firewall that blocks UDP 123, a VM restored from a snapshot, a server whose only time source was decommissioned.

**It reads the clock; it never sets it.** The pack runs beside whatever keeps this machine's time (chrony, ntpd, systemd-timesyncd, Windows Time) and says whether that is working. It asks the servers itself, so it does not trust the time service's own idea of how it is doing.

**`offset_ms` is this clock minus the server's.** Above 0, this clock is ahead; below 0, behind. With several servers, `max_offset_ms` is the largest either way, the one figure to alert on.

1. `vigil pack enable ntp`, then in `vigil.config` set the job's `NTP_TARGETS`: the servers, separated by spaces.

   ```ini
   env = NTP_TARGETS=time.example.com 10.0.0.123 pool.ntp.org
   ```

   A server is `host` (port 123) or `host:port`; an IPv6 address goes in brackets, `[2001:db8::123]`. List the servers this machine should agree with: your own, your domain controllers, or a public pool. Each is tagged `target=<as you listed it>`.

2. Each server has `NTP_TIMEOUT` seconds (3 by default) to answer. The job runs every 5 minutes: a clock drifts in seconds per day, not per minute, and public servers ask clients not to ask often.

**A server that does not answer is a reading**, `up 0` with why, and the run succeeds: alert on it in your backend. The job never fails because of a server.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `bash`, `dd`, `od`, `awk` (every Linux has them; bash 5 tells the time to the microsecond itself) | the same, with `perl` to make the exchange: macOS has them | Nothing: PowerShell 5.1 or later |
| The servers | any NTP server: chrony, ntpd, NTPsec, Windows Time, a domain controller, a router, a public pool | | |
| Access | UDP to port 123 of each server, as any NTP client needs | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `ntp_clock` | For each server: up or not, why not, this clock's offset from it, the round trip, its stratum. In all: the servers, those down, and the largest offset | 5 minutes |

**Stratum is a server's distance from the source of time.** Stratum 1 has a clock of its own (GPS, an atomic clock, a radio signal); stratum 2 learns from a stratum 1; and so on. A server whose stratum grows has lost its better sources. Stratum 16 means "not synchronised"; the pack reads it as not up.

**A kiss of death is a server saying stop.** It answers with stratum 0 and a four-letter code instead of the time: `RATE` (ask less often), `DENY` and `RSTR` (you may not ask). The pack reads it as not up, tagged with the code.

**How exact it is.** The pack measures the round trip and takes half of it out, as NTP does: on Linux, with bash 5's own clock, to a millisecond or better (0.63 ms against chrony on the same machine in our test); on Windows, to a millisecond or so; on macOS, where `perl` makes the exchange, to a millisecond or better. Far finer than any alert worth setting on a clock.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `ntp.targets`.

```text
+--------------------------------------------------------------------------------------------------+
| ntp_clock   ntp.<metric>   every 5m                                                              |
+---------------+----------------------------------------------------------------------------------+
| targets       | the servers in NTP_TARGETS                                                       |
| targets_down  | of those, how many were not up                                                   |
| max_offset_ms | the largest offset (either way) from a server that is up; none when none is      |
| up            | 1 when the server answered with time it trusts, else 0; tagged target=<as        |
|               | listed> and reason=<ok, unsynchronised, kiss_of_death, timeout, unreachable,     |
|               | no_such_host, bad_answer, bad_target>. unsynchronised: the server says it is not |
|               | synchronised itself; kiss_of_death: it told this client to stop asking (tagged   |
|               | code=<its four letters>); bad_answer: not NTP                                    |
| offset_ms     | this clock minus the server's: above 0, this clock is ahead; below 0, behind; to |
|               | a millisecond or better                                                          |
| rtt_ms        | the round trip to the server and back, its own time inside left out              |
| stratum       | the server's distance from the source of time (when it answered)                 |
| ..._not_shown | how many a list left out past its limit (targets; the limit is in the script's   |
|               | header)                                                                          |
+---------------+----------------------------------------------------------------------------------+
| GOOD  max_offset_ms below 100 (most things: logs, schedules); below 10 where it matters          |
|       (databases that order by time, Kerberos within its 5 minutes with room to spare); every    |
|       server up.                                                                                 |
| WATCH max_offset_ms above 100, or growing run after run: what keeps the time is not working; a   |
|       server's stratum higher than it was.                                                       |
| BAD   max_offset_ms above 1000: logs and traces out of order, certificates and tokens refused as |
|       not yet valid; above 300000 (5 minutes), Kerberos and Active Directory refuse logins; up 0 |
|       for every server.                                                                          |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the servers made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `ntp.max_offset_ms` | Below 100; below 10 where order matters (databases, Kerberos with room to spare) | Above 100, or growing run after run | Above 1000; above 300000 (5 minutes), Kerberos and AD refuse logins | 120000.58: the server 120 s behind |
| `ntp.offset_ms` (by `target`) | Near 0 | Away from the others | | -0.63 against chrony on the same machine; -5000.03 against the server 5 s ahead; 120000.58 against the one 120 s behind; -80 to -89 for the HP against `time.cloudflare.com` |
| `ntp.up` (by `target`) | 1 | 0 for one server | 0 for every server: nothing to compare against | `unsynchronised`, `kiss_of_death` (`code=RATE`), `bad_answer` (not NTP), `timeout`, `unreachable` (a port with nothing), `no_such_host`, `bad_target` |
| `ntp.stratum` (by `target`) | What it usually is | Higher than it was: the server lost its better sources | | 8 for chrony serving its own clock; 2 and 3 for the servers wrong on purpose; 16 for the one not synchronised |
| `ntp.targets_down` | 0 | Above 0 | Equal to `ntp.targets` | 7 of 10 |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-28 by `tests/integration/backends/scripts/run-ntp.sh`: **chrony 4.8** (`compose.ntp.yaml`) serving the machine's own clock at stratum 8, and `fixtures/ntp-fixture.py`, servers wrong on purpose: one 5 seconds ahead, one 120 seconds behind, one not synchronised (stratum 16), one sending a kiss of death (`RATE`), one that answers with text, and one that never answers. Besides: a port with nothing on it, a host that does not exist, and `nope:x`. Ten servers, seven of them down on purpose. SSH tunnels carry no UDP, so the Windows and macOS machines ran the fixture themselves, with `time.cloudflare.com` as their real server.

- **On Fedora** (Fedora 44, bash 5.3): each server's reading checked: chrony within 10 ms of this clock (it read -0.63 ms), its stratum 8, the round trip timed; this clock 5000 ms *behind* the server 5 s ahead (-5000.03) and 120000 ms *ahead* of the one 120 s behind (120000.58), its stratum 3; the largest offset, that one; not synchronised with its stratum 16; the kiss of death with its code; the server that never answers within `NTP_TIMEOUT`; no servers, none counted: **19 passed, 0 failed**; then `service-packs.sh` through Vigil (enable, what it asks for, precheck, the job, every server counted, those down counted, the metrics in the backend by server): **9 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/fedora/pack-ntp/console.txt)).
- **On Windows**, on the HP test machine (Windows 11) as an account that is not an administrator, the same under Windows PowerShell 5.1 and PowerShell 7, with `time.cloudflare.com` up and this clock within a second of it (it read 80 to 89 ms behind): **36 passed, 0 failed**; through Vigil, **8 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/windows/pack-ntp-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own perl 5.30): the same: **18 passed, 0 failed**, the servers wrong on purpose read to a tenth of a millisecond (-4999.99, 119999.97), `time.cloudflare.com` at -11.47; through Vigil, **9 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/macos/pack-ntp-macos/console.txt)).

**What the run taught the pack:**

- **Starting a process to read the clock is part of what it measures.** On macOS, bash 3.2 cannot tell the time itself, and starting `perl` between sending and receiving read the servers 20 to 27 ms off. Where bash cannot tell the time, perl now makes the whole exchange, and the error went to a tenth of a millisecond. bash 5 has its own clock (`EPOCHREALTIME`) and starts nothing.
- **A name's first address was IPv6**, and on the test network IPv6 sends but nothing comes back: `time.cloudflare.com` and `time.apple.com` timed out from the Mac while their IPv4 addresses answered. The job asks a name's IPv4 address first now, as `sntp` and `w32tm` do.
- **A request is one datagram.** It is sent by bash's own `printf`, in one write, with no process started between the time taken and the sending.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
