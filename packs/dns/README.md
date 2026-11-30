# The dns pack

DNS names, checked the way a client asks for them. For each name you list, the pack asks a DNS server: the one you give, or the one this machine uses. It reads the answer: whether the name resolved, and if not why: **nxdomain** (no such name), **no_answer** (the name exists, but has no record of that type), **servfail** (the server could not resolve it), **refused**, **timeout** (no answer at all), **unreachable** (nothing to ask at that address). And how many records came back, how long the server took, and, when you give a value, whether it is among them.

It is always DNS. A record deleted in a zone clean-up, a zone that stopped loading after a typo, a DNSSEC signature that expired, a resolver that stopped answering half the office, an MX that points at the old mail server, a load balancer's name that lost one of its two addresses. Every service on the far side is fine, and every client fails. The pack sees what the clients see.

**It asks the server directly.** On Linux and macOS with `dig`; on Windows with a DNS client of its own, over UDP or TCP. What this machine's cache or hosts file says is not read, so a name that has gone from the zone does not hide behind a cached answer.

1. `vigil pack enable dns`, then in `vigil.config` set the job's `DNS_TARGETS`: the names, separated by spaces, each `name[/type][@server[:port]][=value]`.

   ```ini
   env = DNS_TARGETS=www.example.com example.com/MX=mail.example.com www.example.com/AAAA@10.0.0.53 _ldap._tcp.corp.example.com/SRV@10.0.0.10
   ```

   - **type**: `A` when none is given, or `AAAA`, `CNAME`, `MX`, `NS`, `TXT`, `SOA`, `SRV`, `PTR`.
   - **server**: an address or a name, with a port if it is not 53 (`10.0.0.53:5353`; an IPv6 address in brackets, `[2001:db8::53]`). None: the server this machine uses (the first in `/etc/resolv.conf`; on Windows, the first of an interface that is up).
   - **value**: an address for `A` and `AAAA`; a name for `CNAME`, `MX`, `NS`, `SOA` (its primary server), `SRV` (its target) and `PTR`; a `TXT` string without spaces. `matches` says whether it is among the answers: the name still points where it should.

   Each name is tagged `target=<as you listed it>`.

2. Each name has `DNS_TIMEOUT` seconds (5 by default). `DNS_TCP=1` asks over TCP instead of UDP: for a server behind a firewall that lets only TCP through, or to check TCP itself, which large answers need.

**A name that does not resolve is a reading**, `up 0` with why, and the run succeeds: alert on it in your backend. A type the job does not ask for, or a name with spaces in it, reads `up 0 reason=bad_target`. A run fails only when `dig` is missing (Linux and macOS).

**Some networks answer every DNS query themselves.** Our test machines' network does: a query to port 53 at *any* address, even one where nothing exists, is answered by the router, and DNSSEC failures come back as answers. On such a network, a server you name on port 53 always looks up, because something else is answering for it. Check from a machine whose network does not intercept DNS, or ask on another port where you can. Our test uses port 15353 for its server and `10.255.255.1:5353` for one that never answers, for that reason.

## What it needs

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| On the Vigil machine | `bash`, `awk`, `dig`: `bind-utils` (Fedora, RHEL), `dnsutils` (Debian, Ubuntu) or `bind-tools` (Alpine) | the same: macOS has them all, with `dig` 9.10 | Nothing: PowerShell 5.1 or later |
| The servers | any DNS server, over UDP or TCP: BIND, Unbound, CoreDNS, dnsmasq, PowerDNS, Windows DNS, Active Directory, a public resolver | | |
| Access | network access to each server, as a client would have | | |

## Its jobs

| Job | Reports | Every |
| --- | --- | --- |
| `dns_names` | For each name: resolved or not, why not, how many records, the value expected or not, how long the server took. In all: the names, and those failing | minute |

**`nxdomain` and `no_answer` are different.** `nxdomain` is a name that does not exist at all: deleted, or never created, or a typo. `no_answer` is a name that exists without a record of that type: an `AAAA` asked of a name with only an `A`, or a name whose `A` was removed while its `MX` stayed. Both are `up 0`.

**`servfail` is the server failing, not the name.** The server tried and could not: a zone it cannot load, a forwarder that is down, a DNSSEC signature that does not check. Every client of that server fails for that name.

**`answers` counts the records of the type asked.** A name with two addresses that now has one has lost half its servers. `query_ms` is the server's own time on Linux and macOS (what `dig` measures); on Windows it is from the job's sending to its reading.

<!-- grid:start -->
## Every metric, at a glance

Every job, every metric it prints and what it measures, and what good, watch and bad look like. It is the header of each job's script, laid out (`tools/pack-grid.py` writes it), so it says what the scripts say. A metric's full name is its job's name, then its own: `dns.targets`.

```text
+--------------------------------------------------------------------------------------------------+
| dns_names   dns.<metric>   every 1m                                                              |
+----------------+---------------------------------------------------------------------------------+
| targets        | the names in DNS_TARGETS                                                        |
| targets_failed | of those, how many did not resolve, or not to the value given                   |
| up             | 1 when the server answered with records of that type, else 0; tagged target=<as |
|                | listed> and reason=<ok, nxdomain, no_answer, servfail, refused, timeout,        |
|                | unreachable, failed, bad_target>. nxdomain: no such name; no_answer: the name,  |
|                | but no record of that type; refused: the server refused to answer; timeout: no  |
|                | answer; unreachable: nothing to ask at that address; failed: any other error;   |
|                | bad_target: a type this job does not ask for, or not a name                     |
| query_ms       | the time the server took, when it answered                                      |
| answers        | the records of that type it answered with                                       |
| matches        | 1 when the value given is among them, else 0; only when a value is given        |
| ..._not_shown  | how many a list left out past its limit (targets; the limit is in the script's  |
|                | header)                                                                         |
+----------------+---------------------------------------------------------------------------------+
| GOOD  up 1 and matches 1 for every name; targets_failed 0.                                       |
| WATCH query_ms well above its usual (a server, or what it asks, under strain); answers lower     |
|       than usual (a record gone from a round robin).                                             |
| BAD   up 0 (reason says why: nxdomain or no_answer, a record gone; servfail, the server cannot   |
|       resolve it, a zone broken or DNSSEC failing; refused or timeout, the server is not         |
|       answering clients); matches 0 (the name points somewhere else now); targets_failed above   |
|       0.                                                                                         |
+--------------------------------------------------------------------------------------------------+
```
<!-- grid:end -->

## What to alert on

Starting points, from the same figures the script's header explains; "In our tests" is what the server made on purpose (below) showed. *Watch* is a warning: someone looks today. *Act* is critical: someone acts now.

| Metric | Healthy | Watch | Act | In our tests |
| --- | --- | --- | --- | --- |
| `dns.up` (by `target`) | 1 |  | 0: `reason` says why | `nxdomain` (a name not in the zone), `no_answer` (an `AAAA` asked of a name with only an `A`), `servfail` and `refused` (zones made to fail and refuse), `timeout` (`10.255.255.1:5353`), `unreachable` (a port with nothing on it, and a server name that does not resolve), `bad_target` (`CAA`) |
| `dns.matches` (by `target`) | 1 |  | 0: the name points somewhere else now | 0 for `www.test` against an address it does not have; 0 for `mail.test`'s old address once the zone moved it, and 1 for its new one |
| `dns.answers` (by `target`) | As many as it should have | Fewer than usual |  | 2 for `www.test`'s two addresses |
| `dns.targets_failed` | 0 |  | Above 0: one alert for any of the above | 9 of 18 |
| `dns.query_ms` (by `target`) | Its habit | Several times its habit |  | 0 ms on Fedora, next to the server; 19 to 475 ms on Windows and macOS, over TCP through an SSH tunnel |

## How it was tested

<!-- tested:start -->
**Tested** on 2026-11-28 by `tests/integration/backends/scripts/run-dns.sh`, against `compose.dns.yaml`: **CoreDNS 1.14.3** serving a zone of its own, `test.`, with every type the pack asks for (two `A` and an `AAAA` for `www`, `mail`, a `CNAME`, `MX`, `NS`, `TXT`, `SOA`, `SRV`), failing every query under `servfail.test` and refusing every query under `refused.test`. Eighteen names: each type with the value it should have; one with a value it does not have; a name not in the zone; a type a name does not have; the failing and refusing zones; a server that never answers (`10.255.255.1:5353`); a port with nothing on it; a server name that does not resolve; a type the job does not ask for (`CAA`); and `example.com` from the machine's own server. Nine of them failing on purpose.

- **On Fedora** (Fedora 44, bash 5.3, dig 9.18): the job against all eighteen over UDP, then over TCP, each reading checked both times: up, the reason, the answers and the match; each answer timed; the server that never answers within `DNS_TIMEOUT`. Then the zone changed, `mail.test` moving to a new address: the old value no longer matched, the new one did. No names, none counted. **46 passed, 0 failed**; then `service-packs.sh` through Vigil (enable, what it asks for, precheck, the job, every name counted, those failing counted, the metrics in the backend by name): **9 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/fedora/pack-dns/console.txt)).
- **On Windows**, on the HP test machine (Windows 11) as an account that is not an administrator, against the same server through an SSH tunnel, so over TCP: every name's reading under Windows PowerShell 5.1 and PowerShell 7, each the same as on Fedora: **42 passed, 0 failed**; through Vigil, **8 passed, 0 failed** under each ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/windows/pack-dns-windows/console.txt)).
- **On macOS**, on the Intel Mac test machine (macOS 12.7.6, bash 3.2, its own dig 9.10.6 and awk), the same eighteen over TCP: each as on Fedora: **21 passed, 0 failed**; through Vigil, **9 passed, 0 failed** ([the console output](../../tests/integration/backends/reports/runs/2026-11-28/macos/pack-dns-macos/console.txt)).

**What the run taught the pack:**

- **The test machines' network answers every query to port 53 itself**, at any address: from the development machine on the same network, an address where no server exists answered in 21 ms, and a name whose DNSSEC is broken on purpose resolved. We first blamed Windows' `Resolve-DnsName` for falling back to other servers; it was the network. The test's silent server is on port 5353, and the page says what such a network does to a check.
- **`Resolve-DnsName` takes neither a port nor a time limit**, so the Windows job asks with a DNS client of its own, over UDP or TCP, with the same reasons as `dig`.
- **Two names that differed only in the value expected shared a tag** at first, so their readings collided in the backend. Each name is tagged as listed now, value and all.
<!-- tested:end -->

---

[All packs](../README.md) · [Writing a pack](../../CONTRIBUTING.md#your-first-pack) · [The packs releases](https://github.com/godspeedhq/vigil/releases)

## Disclaimer

These scripts are provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or implied, including any warranty of title, non-infringement, merchantability or fitness for a particular purpose.

**Run them at your own risk.** Review them and test them on a non-production machine before you rely on them. You are responsible for deciding whether they are right for your systems.

In no event shall the authors, contributors or copyright holders be liable for any claim, damages or other liability, whether direct, indirect, incidental or consequential, including loss of data, downtime or business interruption, arising from the use of these scripts or the inability to use them.

The [Apache License 2.0](../../LICENSE) gives the full terms, and it takes precedence over this summary.
