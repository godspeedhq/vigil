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
| On the Vigil machine | `bash`, `dd`, `od`, `awk` (every Linux has them; bash 5 tells the time to the microsecond itself) | the same, with `perl` to tell the time: macOS has them | Nothing: PowerShell 5.1 or later |
| The servers | any NTP server: chrony, ntpd, NTPsec, Windows Time, a domain controller, a router, a public pool | | |
| Access | UDP to port 123 of each server, as any NTP client needs | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `ntp_clock` | For each server: up or not, why not, this clock's offset from it, the round trip, its stratum. In all: the servers, those down, and the largest offset | 5 minutes |

**Stratum is a server's distance from the source of time.** Stratum 1 has a clock of its own (GPS, an atomic clock, a radio signal); stratum 2 learns from a stratum 1; and so on. A server whose stratum grows has lost its better sources. Stratum 16 means "not synchronised"; the pack reads it as not up.

**A kiss of death is a server saying stop.** It answers with stratum 0 and a four-letter code instead of the time: `RATE` (ask less often), `DENY` and `RSTR` (you may not ask). The pack reads it as not up, tagged with the code.

**How exact it is.** The pack measures the round trip and takes half of it out, as NTP does: on Linux, with bash 5's own clock, to a millisecond or better (0.49 ms against chrony on the same machine in our test); on Windows, to a millisecond or so; on macOS, where `perl` tells the time, to a few milliseconds. Far finer than any alert worth setting on a clock.

<!-- grid:start -->
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the servers made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `ntp.max_offset_ms` | Below 100; below 10 where order matters (databases, Kerberos with room to spare) | Above 100, or growing run after run | Above 1000; above 300000 (5 minutes), Kerberos and AD refuse logins | 120000.74: the server 120 s behind |
| `ntp.offset_ms` (by `target`) | Near 0 | Away from the others | | -0.49 against chrony on the same machine; -4999.25 against the server 5 s ahead; 120000.74 against the one 120 s behind |
| `ntp.up` (by `target`) | 1 | 0 for one server | 0 for every server: nothing to compare against | `unsynchronised`, `kiss_of_death` (`code=RATE`), `bad_answer` (not NTP), `timeout`, `unreachable` (a port with nothing), `no_such_host`, `bad_target` |
| `ntp.stratum` (by `target`) | What it usually is | Higher than it was: the server lost its better sources | | 8 for chrony serving its own clock; 2 and 3 for the servers wrong on purpose; 16 for the one not synchronised |
| `ntp.targets_down` | 0 | Above 0 | Equal to `ntp.targets` | 7 of 10 |

## How it was tested

<!-- tested:start -->
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
